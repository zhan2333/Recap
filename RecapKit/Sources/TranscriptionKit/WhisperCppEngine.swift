//
//  WhisperCppEngine.swift
//  TranscriptionKit
//
//  Created by Rio on 2026/8/19.
//

import Foundation
import whisper

// whisper.cpp (GGML, Metal) backend
public final class WhisperCppEngine: TranscriptionEngine {

    public enum EngineError: Error, LocalizedError {
        case modelLoadFailed(URL)
        case inferenceFailed(Int32)
        case audioTooLong

        public var errorDescription: String? {
            switch self {
            case .modelLoadFailed(let url): "Failed to load whisper model at \(url.path)"
            case .inferenceFailed(let code): "whisper_full failed with code \(code)"
            case .audioTooLong: "Audio exceeds the whisper sample limit"
            }
        }
    }

    private let ctx: OpaquePointer

    public init(modelPath: URL) throws {
        var cparams = whisper_context_default_params()
        cparams.use_gpu = true
        // Do NOT enable flash_attn: the v1.9.2 prebuilt returns zero segments with it on (bisected)
        guard let ctx = whisper_init_from_file_with_params(modelPath.path, cparams) else {
            throw EngineError.modelLoadFailed(modelPath)
        }
        self.ctx = ctx
    }

    deinit {
        whisper_free(ctx)
    }

    public func transcribe(
        samples: [Float],
        language: String = "auto",
        onEvent: (@Sendable (TranscriptionEvent) -> Void)? = nil
    ) throws -> Transcript {
        try transcribe(samples: samples, language: language, offsetMilliseconds: 0, onEvent: onEvent)
    }

    // Pass the full PCM so language detection and all segment timestamps stay on the original timeline.
    public func transcribe(
        samples: [Float],
        language: String,
        offsetMilliseconds: Int32,
        onEvent: (@Sendable (TranscriptionEvent) -> Void)? = nil
    ) throws -> Transcript {
        guard !samples.isEmpty else { return Transcript(segments: []) }
        guard let sampleCount = Int32(exactly: samples.count) else { throw EngineError.audioTooLong }
        var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        params.offset_ms = max(0, offsetMilliseconds)
        params.no_context = true      // never condition on previous text (repetition-loop guard)
        params.n_max_text_ctx = 0
        params.print_progress = false
        params.print_realtime = false
        params.print_special = false
        params.n_threads = Int32(min(8, ProcessInfo.processInfo.activeProcessorCount))

        let box = CallbackBox(onEvent: onEvent, startFrame: params.offset_ms / 10)
        if onEvent != nil {
            let boxPtr = Unmanaged.passUnretained(box).toOpaque()
            params.new_segment_callback = newSegmentCallback
            params.new_segment_callback_user_data = boxPtr
            params.progress_callback = progressCallback
            params.progress_callback_user_data = boxPtr
        }

        let status = language.withCString { lang -> Int32 in
            params.language = lang
            return samples.withUnsafeBufferPointer { buf in
                whisper_full(ctx, params, buf.baseAddress, sampleCount)
            }
        }
        withExtendedLifetime(box) {}
        guard status == 0 else { throw EngineError.inferenceFailed(status) }

        let count = whisper_full_n_segments(ctx)
        let segments = (0..<count).map { makeSegment(ctx, $0) }
        return Transcript(segments: segments)
    }
}

// Bridges Swift closures through whisper's C function-pointer callbacks.
private final class CallbackBox {
    let onEvent: (@Sendable (TranscriptionEvent) -> Void)?
    let startFrame: Int32
    var awaitingFirstSegment = false

    init(onEvent: (@Sendable (TranscriptionEvent) -> Void)?, startFrame: Int32) {
        self.onEvent = onEvent
        self.startFrame = startFrame
    }
}

private func makeSegment(_ ctx: OpaquePointer, _ i: Int32) -> TranscriptSegment {
    let text = whisper_full_get_segment_text(ctx, i).map { String(cString: $0) } ?? ""
    // whisper timestamps are in centiseconds
    let t0 = Double(whisper_full_get_segment_t0(ctx, i)) / 100.0
    let t1 = Double(whisper_full_get_segment_t1(ctx, i)) / 100.0
    return TranscriptSegment(start: t0, end: t1, text: text)
}

private func newSegmentCallback(
    ctx: OpaquePointer?,
    state: OpaquePointer?,
    nNew: Int32,
    userData: UnsafeMutableRawPointer?
) {
    guard let ctx, let userData else { return }
    let box = Unmanaged<CallbackBox>.fromOpaque(userData).takeUnretainedValue()
    let total = whisper_full_n_segments(ctx)
    for i in (total - nNew)..<total {
        if box.awaitingFirstSegment {
            box.awaitingFirstSegment = false
            // A pair of timestamp tokens can leave a gap between the last word of one
            // window and the start of the next. Recover the actual seek position from
            // the first segment's absolute end and its window-relative 20 ms token.
            // See whisper.cpp v1.9.2, whisper_full_with_state (token_timestamps off).
            let count = whisper_full_n_tokens(ctx, i)
            if count > 0 {
                let token = whisper_full_get_token_id(ctx, i, count - 1)
                let relative = token - whisper_token_beg(ctx)
                if relative > 0 {
                    let frame = whisper_full_get_segment_t1(ctx, i) - 2 * Int64(relative)
                    if frame > box.startFrame, let offset = Int32(exactly: frame * 10) {
                        box.onEvent?(.checkpoint(offsetMilliseconds: offset))
                    }
                }
            }
        }
        box.onEvent?(.segment(makeSegment(ctx, i)))
    }
}

private func progressCallback(
    ctx: OpaquePointer?,
    state: OpaquePointer?,
    progress: Int32,
    userData: UnsafeMutableRawPointer?
) {
    guard let userData else { return }
    let box = Unmanaged<CallbackBox>.fromOpaque(userData).takeUnretainedValue()
    // whisper reports the remaining range in whole percentages, once per window.
    let total = state.map { whisper_n_len_from_state($0) } ?? 0
    if box.awaitingFirstSegment, progress > 0, progress < 100, total > box.startFrame {
        // A complete silent window produced no timestamp tokens. The percentage is
        // rounded down, so this lower bound never skips undecoded audio.
        let frame = Int64(box.startFrame) + Int64(total - box.startFrame) * Int64(progress) / 100
        if let offset = Int32(exactly: frame * 10) {
            box.onEvent?(.checkpoint(offsetMilliseconds: offset))
        }
    }
    box.awaitingFirstSegment = true
    let start = total > 0 ? min(1, Double(box.startFrame) / Double(total)) : 0
    let fraction = min(1, max(0, Double(progress) / 100))
    box.onEvent?(.progress(start + (1 - start) * fraction))
}

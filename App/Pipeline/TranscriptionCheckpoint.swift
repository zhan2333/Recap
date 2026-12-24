//
//  TranscriptionCheckpoint.swift
//  Recap
//
//  Created by Rio on 12/24/26.
//

import Foundation
import TranscriptionKit

// A checkpoint is a prefix of one media file, always in that file's own time coordinates.
// It is never read as a finished part by the player, the merger or the analysis pipeline.
struct TranscriptionCheckpoint: Sendable {
    struct FileStamp: Codable, Equatable, Sendable {
        let fileNumber: UInt64
        let size: UInt64
        let modified: Date

        init(_ url: URL) throws {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let number = attributes[.systemFileNumber] as? NSNumber,
                  let size = attributes[.size] as? NSNumber,
                  let date = attributes[.modificationDate] as? Date else {
                throw CocoaError(.fileReadUnknown)
            }
            self.fileNumber = number.uint64Value
            self.size = size.uint64Value
            self.modified = date
        }
    }

    struct Input: Codable, Equatable, Sendable {
        let media: FileStamp
        let model: FileStamp
        let language: String
    }

    private struct Snapshot: Codable, Sendable {
        let input: Input
        let sampleCount: Int
        var offsetMilliseconds: Int32 = 0
        var segments: [TranscriptSegment] = []

        var progress: Double { Double(offsetMilliseconds) * 16 / Double(sampleCount) }

        var isValid: Bool {
            guard sampleCount > 0, offsetMilliseconds > 0, offsetMilliseconds % 10 == 0,
                  progress < 1 else { return false }
            let end = Double(offsetMilliseconds) / 1000
            return segments.allSatisfy { $0.start >= 0 && $0.start <= $0.end && $0.end <= end }
        }
    }

    private let url: URL
    private let input: Input
    private let saved: Snapshot?
    var progress: Double { saved?.progress ?? 0 }

    init(url: URL, input: Input) {
        self.url = url
        self.input = input
        if let data = try? Data(contentsOf: url),
           let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
           snapshot.input == input, snapshot.isValid {
            saved = snapshot
        } else {
            saved = nil
        }
    }

    // The inference function receives the full audio and returns only the suffix, already
    // timestamped relative to the beginning of the file. Never add the seek offset twice.
    func transcribe(
        sampleCount: Int,
        onProgress: @escaping @Sendable (Double) -> Void,
        infer: (Int32, @escaping @Sendable (TranscriptionEvent) -> Void) throws -> Transcript
    ) throws -> Transcript {
        let prefix = saved.flatMap { $0.sampleCount == sampleCount ? $0 : nil }
            ?? Snapshot(input: input, sampleCount: sampleCount)
        let writer = Writer(url: url, snapshot: prefix)
        let suffix = try infer(prefix.offsetMilliseconds) { event in
            switch event {
            case .checkpoint(let offset):
                writer.save(at: offset)
            case .segment(let segment):
                writer.append(segment)
            case .progress(let value):
                onProgress(value)
            }
        }
        return Transcript(segments: prefix.segments + suffix.segments)
    }

    // whisper_full invokes both callbacks synchronously on the same inference thread.
    private final class Writer: @unchecked Sendable {
        let url: URL
        var snapshot: Snapshot

        init(url: URL, snapshot: Snapshot) {
            self.url = url
            self.snapshot = snapshot
        }

        func append(_ segment: TranscriptSegment) { snapshot.segments.append(segment) }

        func save(at milliseconds: Int32) {
            guard milliseconds > snapshot.offsetMilliseconds,
                  Int(milliseconds) * 16 < snapshot.sampleCount,
                  (snapshot.segments.last?.end ?? 0) <= Double(milliseconds) / 1000 else { return }
            snapshot.offsetMilliseconds = milliseconds
            do {
                try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
            } catch {
                // The prior atomic save is still usable. Do not abort a live transcription.
                NSLog("Recap could not save transcription progress: %@", error.localizedDescription)
            }
        }
    }
}

//
//  TranscriptionCheckpointTests.swift
//  RecapLibraryTests
//
//  Created by Rio on 12/24/26.
//

import Foundation
import TranscriptionKit
import XCTest

final class TranscriptionCheckpointTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var partial: URL { root.appendingPathComponent("lecture.part.partial.json") }
    private var media: URL { root.appendingPathComponent("media.mp4") }
    private var model: URL { root.appendingPathComponent("model.bin") }
    private let count = 120 * 16_000
    private let first = TranscriptSegment(start: 0, end: 12.53, text: "第一段")
    private let second = TranscriptSegment(start: 12.53, end: 28.76, text: "第二段")
    private let third = TranscriptSegment(start: 28.76, end: 50, text: "第三段")
    private let fourth = TranscriptSegment(start: 50, end: 81, text: "第四段")

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("media".utf8).write(to: media)
        try Data("model".utf8).write(to: model)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func checkpoint(language: String = "zh") throws -> TranscriptionCheckpoint {
        try TranscriptionCheckpoint(url: partial, input: .init(
            media: .init(media), model: .init(model), language: language))
    }

    private func interruptAfterFirstWindow() throws {
        let start = try checkpoint()
        XCTAssertThrowsError(try start.transcribe(sampleCount: count, onProgress: { _ in }) { offset, event in
            XCTAssertEqual(offset, 0)
            event(.progress(0))
            event(.segment(first))
            event(.segment(second))
            XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
            event(.progress(0.23))
            event(.checkpoint(offsetMilliseconds: 28_760))
            event(.segment(third))
            throw CancellationError()
        })
    }

    func testRepeatedInterruptionPreservesOnlyCompletedWindowsAndAbsoluteTimestamps() throws {
        try interruptAfterFirstWindow()
        let resumed = try checkpoint()
        XCTAssertEqual(resumed.progress, 28.76 / 120, accuracy: 0.00001)
        XCTAssertThrowsError(try resumed.transcribe(sampleCount: count, onProgress: { _ in }) { offset, event in
            XCTAssertEqual(offset, 28_760)
            event(.progress(0.24))
            event(.segment(third))
            event(.progress(0.41))
            event(.checkpoint(offsetMilliseconds: 50_000))
            throw CancellationError()
        })
        let complete = try checkpoint().transcribe(sampleCount: count, onProgress: { _ in }) { offset, _ in
            XCTAssertEqual(offset, 50_000)
            return Transcript(segments: [fourth])
        }
        XCTAssertEqual(complete.segments, [first, second, third, fourth])
        XCTAssertTrue(complete.srt.contains("00:00:50,000 --> 00:01:21,000"))
    }

    func testSameProgressDoesNotSuppressCompletedWindows() throws {
        let start = try checkpoint()
        _ = try start.transcribe(sampleCount: 3_600 * 16_000, onProgress: { _ in }) { _, event in
            event(.progress(0))
            event(.segment(first))
            event(.progress(0))
            event(.checkpoint(offsetMilliseconds: 12_530))
            event(.segment(second))
            event(.progress(0))
            event(.checkpoint(offsetMilliseconds: 28_760))
            return Transcript(segments: [first, second])
        }
        XCTAssertEqual(try checkpoint().progress, 28.76 / 3_600, accuracy: 0.000001)
    }

    func testSilenceAndGapsUseTheNextWindowStartWithoutInventingText() throws {
        let start = try checkpoint()
        _ = try start.transcribe(sampleCount: count, onProgress: { _ in }) { _, event in
            event(.segment(first))
            event(.progress(0.15))
            event(.checkpoint(offsetMilliseconds: 18_800))
            event(.progress(0.40))
            event(.checkpoint(offsetMilliseconds: 48_000))
            return Transcript(segments: [first])
        }
        let result = try checkpoint().transcribe(sampleCount: count, onProgress: { _ in }) { offset, _ in
            XCTAssertEqual(offset, 48_000)
            return Transcript(segments: [fourth])
        }
        XCTAssertEqual(result.segments, [first, fourth])
    }

    func testChangedInputsAndUnreadableCheckpointsRestartWithoutMixingText() throws {
        try interruptAfterFirstWindow()
        XCTAssertEqual(try checkpoint(language: "en").progress, 0)
        let newDecode = try checkpoint().transcribe(sampleCount: count - 1, onProgress: { _ in }) { offset, _ in
            XCTAssertEqual(offset, 0)
            return Transcript(segments: [fourth])
        }
        XCTAssertEqual(newDecode.segments, [fourth])
        try Data("changed media".utf8).write(to: media)
        XCTAssertEqual(try checkpoint().progress, 0)
        try FileManager.default.removeItem(at: partial)
        try interruptAfterFirstWindow()
        try Data("changed model".utf8).write(to: model)
        XCTAssertEqual(try checkpoint().progress, 0)
        try Data("{".utf8).write(to: partial)
        XCTAssertEqual(try checkpoint().progress, 0)
    }
}

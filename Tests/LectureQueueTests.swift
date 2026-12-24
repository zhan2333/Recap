//
//  LectureQueueTests.swift
//  RecapLibraryTests
//
//  Created by Rio on 12/24/26.
//

import Foundation
import TranscriptionKit
import XCTest

@MainActor
final class LectureQueueTests: XCTestCase {
    private let files = FileManager.default

    func testRestoresOnlyQueuedLecturesInOrderBeforeAndDuringTranscription() async throws {
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let store = LibraryStore(root: root.appendingPathComponent("original"))
        let course = store.addCourse(named: "课程")
        let second = try cachedLecture("第二讲", in: course, store: store)
        let idle = try cachedLecture("未入队", in: course, store: store)
        let first = try cachedLecture("第一讲", in: course, store: store)
        let original = LectureQueue(store: store)
        original.retranscribe(first, in: course)
        original.enqueue(second, in: course)
        original.retranscribe(first, in: course)

        // Capture the durable state before any queued Task can run.
        let queued = root.appendingPathComponent("queued")
        let running = root.appendingPathComponent("running")
        try files.copyItem(at: store.root, to: queued)
        try await waitUntilIdle(original, store: store)

        // Simulate a second quit while the first lecture is active.
        let restored = LibraryStore(root: queued)
        let queue = LectureQueue(store: restored)
        var finished: [UUID] = []
        queue.onActivity = { [weak queue] id in
            guard let queue else { return }
            switch queue.activity(for: id) {
            case .transcribing where id == first.id && !self.files.fileExists(atPath: running.path):
                do { try self.files.copyItem(at: queued, to: running) }
                catch { XCTFail("Could not capture active queue: \(error)") }
            case nil: finished.append(id)
            default: break
            }
        }
        queue.restorePendingJobs()
        queue.restorePendingJobs()
        try await waitUntilIdle(queue, store: restored)
        XCTAssertEqual(finished, [first.id, second.id])
        XCTAssertTrue(files.fileExists(atPath: running.path))

        let resumed = LibraryStore(root: running)
        let resumedQueue = LectureQueue(store: resumed)
        var completedAfterQuit: [UUID] = []
        resumedQueue.onActivity = { [weak resumedQueue] id in
            if resumedQueue?.activity(for: id) == nil { completedAfterQuit.append(id) }
        }
        resumedQueue.restorePendingJobs()
        try await waitUntilIdle(resumedQueue, store: resumed)
        XCTAssertEqual(completedAfterQuit, [first.id, second.id])
        for lecture in [first, second] {
            XCTAssertEqual(resumed.lecture(id: lecture.id, in: course)?.phase, .transcribed)
            let url = resumed.productURL(lecture, in: course, ext: "txt")
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), lecture.name)
        }
        XCTAssertEqual(resumed.lecture(id: idle.id, in: course)?.phase, .downloaded)
        try await assertNoPendingJobs(at: running)
    }

    func testDeletedLectureAndMissingMediaDoNotBlockLaterJobs() async throws {
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let store = LibraryStore(root: root.appendingPathComponent("original"))
        let course = store.addCourse(named: "课程")
        let deleted = try cachedLecture("已删除", in: course, store: store)
        let missing = try cachedLecture("缺少媒体", in: course, store: store)
        let valid = try cachedLecture("保留", in: course, store: store)
        let original = LectureQueue(store: store)
        for lecture in [deleted, missing, valid] {
            original.retranscribe(lecture, in: course)
        }
        let snapshot = root.appendingPathComponent("snapshot")
        try files.copyItem(at: store.root, to: snapshot)
        try await waitUntilIdle(original, store: store)

        let restored = LibraryStore(root: snapshot) { try FileManager.default.removeItem(at: $0) }
        try restored.deleteLecture(deleted, in: course)
        try files.removeItem(at: restored.mediaURL(missing, in: course))
        let queue = LectureQueue(store: restored)
        queue.restorePendingJobs()
        try await waitUntilIdle(queue, store: restored)
        XCTAssertNil(restored.lecture(id: deleted.id, in: course))
        XCTAssertNotEqual(restored.lecture(id: missing.id, in: course)?.phase, .transcribed)
        XCTAssertFalse(files.fileExists(atPath: restored.productURL(missing, in: course, ext: "txt").path))
        XCTAssertEqual(restored.lecture(id: valid.id, in: course)?.phase, .transcribed)
        try await assertNoPendingJobs(at: snapshot)
    }

    func testFreshPassResetsOnlyOnceAndKeepsNewWorkAcrossRestarts() async throws {
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let store = LibraryStore(root: root.appendingPathComponent("original"))
        let course = store.addCourse(named: "课程")
        var lecture = try cachedLecture("旧内容", in: course, store: store)
        lecture.phase = .transcribed
        try store.updateLecture(lecture, in: course).get()
        let part = try XCTUnwrap(lecture.mediaParts.first)
        let cache = store.partTranscriptURL(part, in: course)
        let checkpoint = store.partCheckpointURL(part, in: course)
        try Data("old progress".utf8).write(to: checkpoint)
        let queue = LectureQueue(store: store)
        queue.retranscribe(lecture, in: course, freshPass: true)
        XCTAssertFalse(files.fileExists(atPath: checkpoint.path))
        XCTAssertFalse(files.fileExists(atPath: cache.path))
        XCTAssertEqual(store.lecture(id: lecture.id, in: course)?.phase, .downloaded)

        // Quit after the new pass published its part cache, just before dropping its checkpoint.
        let segments = [TranscriptSegment(start: 0, end: 2, text: "新内容")]
        try JSONEncoder().encode(segments).write(to: cache)
        try Data("new progress".utf8).write(to: checkpoint)
        let snapshot = root.appendingPathComponent("snapshot")
        try files.copyItem(at: store.root, to: snapshot)
        try await waitUntilIdle(queue, store: store)

        let restored = LibraryStore(root: snapshot)
        let resumed = LectureQueue(store: restored)
        resumed.restorePendingJobs()
        try await waitUntilIdle(resumed, store: restored)
        XCTAssertFalse(files.fileExists(atPath: restored.partCheckpointURL(part, in: course).path))
        let result = restored.productURL(lecture, in: course, ext: "txt")
        XCTAssertEqual(try String(contentsOf: result, encoding: .utf8), "新内容")
        try await assertNoPendingJobs(at: snapshot)
    }

    func testUnavailableModelKeepsTheRequestAndAllowsOtherLecturesToFinish() async throws {
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let store = LibraryStore(root: root)
        let course = store.addCourse(named: "课程")
        let first = try cachedLecture("等待模型", in: course, store: store)
        let second = try cachedLecture("缓存可用", in: course, store: store)
        let cache = store.partTranscriptURL(try XCTUnwrap(first.mediaParts.first), in: course)
        let completed = try Data(contentsOf: cache)
        try files.removeItem(at: cache)
        var journal = TranscriptionJournal(root: root)
        for lecture in [first, second] {
            try journal.append(.init(courseID: course.id, lectureID: lecture.id, partIDs: [lecture.id],
                                     modelURL: root.appendingPathComponent("missing.bin"),
                                     language: "en", stage: .ready))
        }
        let queue = LectureQueue(store: store)
        queue.restorePendingJobs()
        try await waitUntilIdle(queue, store: store)
        try journal.load()
        XCTAssertEqual(journal.jobs.map(\.lectureID), [first.id])
        XCTAssertEqual(store.lecture(id: second.id, in: course)?.phase, .transcribed)
        try completed.write(to: cache)
        let resumed = LectureQueue(store: store)
        resumed.restorePendingJobs()
        try await waitUntilIdle(resumed, store: store)
        XCTAssertEqual(store.lecture(id: first.id, in: course)?.phase, .transcribed)
        try await assertNoPendingJobs(at: root)
    }

    func testDownloadsRetainTheOrderTheyJoinedTheSerialQueue() throws {
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        var journal = TranscriptionJournal(root: root)
        let ids = [UUID(), UUID(), UUID()]
        let jobs = ids.map { TranscriptionJournal.Job(courseID: UUID(), lectureID: $0, partIDs: [$0],
            modelURL: root.appendingPathComponent("model.bin"), language: "zh", stage: .download) }
        for job in jobs { try journal.append(job) }
        try journal.markReady(jobs[1])
        try journal.markReady(jobs[0])
        var restored = TranscriptionJournal(root: root)
        try restored.load()
        XCTAssertEqual(restored.jobs.filter { $0.stage == .ready }.map(\.lectureID), [ids[1], ids[0]])
        XCTAssertEqual(restored.jobs.filter { $0.stage == .download }.map(\.lectureID), [ids[2]])
    }

    // A complete part cache avoids loading Whisper or requiring a model on the test machine.
    private func cachedLecture(_ name: String, in course: Course, store: LibraryStore) throws -> Lecture {
        var lecture = store.addLecture(named: name, url: nil, to: course)
        lecture.phase = .downloaded
        try store.updateLecture(lecture, in: course).get()
        let entry = try XCTUnwrap(store.mediaParts(of: lecture, in: course).first)
        try Data("media".utf8).write(to: entry.url)
        let segments = [TranscriptSegment(start: 0, end: 1, text: name)]
        try JSONEncoder().encode(segments).write(to: store.partTranscriptURL(entry.part, in: course))
        return lecture
    }

    private func waitUntilIdle(_ queue: LectureQueue, store: LibraryStore) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !queue.activities.isEmpty || store.hasActiveStorageUsers {
            guard ContinuousClock.now < deadline else {
                XCTFail("Queue did not drain: \(queue.activities)")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func assertNoPendingJobs(at root: URL) async throws {
        let store = LibraryStore(root: root)
        let queue = LectureQueue(store: store)
        queue.onActivity = { id in XCTFail("Unexpectedly restored \(id)") }
        queue.restorePendingJobs()
        try await waitUntilIdle(queue, store: store)
    }
}

//
//  LectureQueue.swift
//  Recap
//
//  Created by Rio on 2026/8/19.
//

#if canImport(UIKit)
import UIKit
#endif
import AVFoundation
import UserNotifications
import PipelineKit
import TranscriptionKit
import AnalysisKit

// Drives lectures through download → transcribe
@MainActor
final class LectureQueue {

    static let shared = LectureQueue(store: .shared, handlesCompletion: true)

    // Posted after every activity change; userInfo carries "lectureID"
    static let activityDidChange = Notification.Name("LectureQueueActivityDidChange")

    // Transient per-lecture state
    enum Activity {
        case downloading(Double)
        case waitingToTranscribe
        case transcribing(Double)
        case analyzing
    }

    private(set) var activities: [UUID: Activity] = [:]
    var onActivity: ((UUID) -> Void)?

    private var transcribeTail: Task<Void, Never>?
    private let worker = WhisperWorker()
    private let store: LibraryStore
    private let handlesCompletion: Bool
    private var journal: TranscriptionJournal
    private var restored = false

    init(store: LibraryStore, handlesCompletion: Bool = false) {
        self.store = store
        self.handlesCompletion = handlesCompletion
        journal = TranscriptionJournal(root: store.root)
    }

    // Release Metal resources before process-wide whisper destructors run during quit.
    @discardableResult
    func releaseIdleEngine() -> Bool {
        guard activities.isEmpty else { return false }
        transcribeTail = nil
        worker.releaseEngine()
        return true
    }

    func activity(for lectureID: UUID) -> Activity? {
        activities[lectureID]
    }

    func restorePendingJobs() {
        guard !restored, store.canRestoreQueue else { return }
        do {
            try journal.load()
        } catch {
            NSLog("Recap could not read the transcription queue: %@", error.localizedDescription)
            return
        }
        restored = true
        for job in journal.jobs {
            guard let course = store.course(id: job.courseID) else {
                removeJob(job.lectureID)
                continue
            }
            // Do not discard work for a library with temporarily unreadable metadata.
            guard store.canWriteFiles(in: course) else { continue }
            guard let lecture = store.lecture(id: job.lectureID, in: course),
                  job.stage != .ready || lecture.phase != .transcribed else {
                // The app may have quit between saving the final phase and removing the job.
                removeJob(job.lectureID)
                continue
            }
            schedule(job, lecture: lecture, in: course)
        }
    }

    func enqueue(_ lecture: Lecture, in course: Course) {
        submit(lecture, in: course, stage: .download)
    }

    func retranscribe(_ lecture: Lecture, in course: Course, freshPass: Bool = false) {
        submit(lecture, in: course, stage: freshPass ? .freshPass : .useLocalMedia)
    }

    private func submit(_ lecture: Lecture, in course: Course, stage: TranscriptionJournal.Job.Stage) {
        restorePendingJobs()
        guard let course = store.course(id: course.id), store.canWriteFiles(in: course),
              let lecture = store.lecture(id: lecture.id, in: course),
              activities[lecture.id] == nil else { return }
        let parts = store.mediaParts(of: lecture, in: course)
        let selected = parts.filter {
            (stage == .download && $0.part.sourceURL != nil) || FileManager.default.fileExists(atPath: $0.url.path)
        }
        guard !selected.isEmpty else { return }
        let needsDownload = selected.contains { !FileManager.default.fileExists(atPath: $0.url.path) }
        let job = TranscriptionJournal.Job(
            courseID: course.id, lectureID: lecture.id, partIDs: selected.map(\.part.id),
            modelURL: Settings.modelPath, language: Settings.transcriptionLanguage,
            stage: stage == .download && !needsDownload ? .useLocalMedia : stage)
        do {
            guard restored else { throw LibraryStore.StorageError.unreadableMetadata }
            try journal.append(job)
            schedule(job, lecture: lecture, in: course)
        } catch {
            fail(lecture, in: course, error: error)
        }
    }

    private func schedule(_ job: TranscriptionJournal.Job, lecture: Lecture, in course: Course) {
        let token = store.beginUsingStorage(in: course)
        if job.stage == .download {
            setActivity(.downloading(0), for: lecture.id)
            Task {
                do {
                    try await downloadMissingParts(of: lecture, in: course)
                    try queueForTranscription(job, lecture: lecture, in: course, token: token)
                } catch {
                    finishFailed(lecture, in: course, token: token, error: error)
                }
            }
        } else {
            do {
                try queueForTranscription(job, lecture: lecture, in: course, token: token)
            } catch {
                finishFailed(lecture, in: course, token: token, error: error)
            }
        }
    }

    private func downloadMissingParts(of lecture: Lecture, in course: Course) async throws {
        let pending = store.mediaParts(of: lecture, in: course).filter {
            $0.part.sourceURL != nil && !FileManager.default.fileExists(atPath: $0.url.path)
        }
        // Invalidate before publishing new media, including if the process exits mid-download.
        for entry in pending { try clearCaches(for: entry.part, in: course) }
        var partProgress = [Int: Double]()
        let lectureID = lecture.id
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, entry) in pending.enumerated() {
                guard let sourceURL = entry.part.sourceURL else { continue }
                let destination = entry.url
                let total = pending.count
                group.addTask {
                    await DownloadGate.shared.acquire()
                    defer { Task { await DownloadGate.shared.release() } }
                    try Task.checkCancellation()
                    try await Downloader().download(
                        .init(url: sourceURL, referer: "https://look.tongji.edu.cn/"),
                        to: destination
                    ) { progress in
                        Task { @MainActor in
                            guard case .downloading = self.activities[lectureID] else { return }
                            partProgress[index] = progress
                            let aggregate = partProgress.values.reduce(0, +) / Double(total)
                            self.setActivity(.downloading(aggregate), for: lectureID)
                        }
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    private func clearCaches(for part: MediaPart, in course: Course) throws {
        for url in [store.partTranscriptURL(part, in: course), store.partCheckpointURL(part, in: course)] {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
    }

    private func queueForTranscription(_ job: TranscriptionJournal.Job, lecture: Lecture,
                                       in course: Course, token: UUID) throws {
        if job.stage != .ready {
            if job.stage == .freshPass {
                for part in lecture.mediaParts { try clearCaches(for: part, in: course) }
            } else if job.stage == .useLocalMedia {
                store.backfillPartCaches(of: lecture, in: course)
            }
            if lecture.phase != .downloaded {
                try mark(lecture, in: course) {
                    $0.phase = .downloaded
                    $0.errorMessage = nil
                }
            }
            // A restored fresh pass must keep checkpoints created since the initial reset.
            try journal.markReady(job)
        }
        setActivity(.waitingToTranscribe, for: lecture.id)
        let previous = transcribeTail
        transcribeTail = Task {
            await previous?.value
            var retryOnLaunch = false
            defer {
                if !retryOnLaunch { self.removeJob(lecture.id) }
                self.store.endUsingStorage(token)
                self.setActivity(nil, for: lecture.id)
            }
            do {
                try await self.runTranscription(job)
                if self.handlesCompletion {
                    self.notifyIfBackgrounded(lecture)
                    Task { await self.autoExtract(of: lecture, in: course) }
                }
            } catch {
                // A model on an external drive can still be unavailable just after login.
                if case WhisperCppEngine.EngineError.modelLoadFailed = error { retryOnLaunch = true }
                self.fail(lecture, in: course, error: error)
            }
        }
    }

    private func finishFailed(_ lecture: Lecture, in course: Course, token: UUID, error: Error) {
        fail(lecture, in: course, error: error)
        removeJob(lecture.id)
        store.endUsingStorage(token)
        setActivity(nil, for: lecture.id)
    }

    private func removeJob(_ id: UUID) {
        do { try journal.remove(id) }
        catch { NSLog("Recap could not remove a transcription job: %@", error.localizedDescription) }
    }

    // Transcribes every part in order and concatenates onto one global timeline
    private func runTranscription(_ job: TranscriptionJournal.Job) async throws {
        guard let course = store.course(id: job.courseID),
              let lecture = store.lecture(id: job.lectureID, in: course) else { throw LibraryStore.StorageError.missingRecord }
        let token = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled,
                      .automaticTerminationDisabled, .suddenTerminationDisabled],
            reason: "Transcribing lecture"
        )
        defer { ProcessInfo.processInfo.endActivity(token) }

        let parts = store.mediaParts(of: lecture, in: course).filter { job.partIDs.contains($0.part.id) }
        guard !parts.isEmpty, parts.map(\.part.id) == job.partIDs,
              parts.allSatisfy({ FileManager.default.fileExists(atPath: $0.url.path) }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let lectureID = lecture.id
        let partCount = parts.count
        var allSegments: [TranscriptSegment] = []
        var updatedParts: [MediaPart] = []
        var spans: [UUID: ClosedRange<TimeInterval>] = [:]
        var offset: TimeInterval = 0

        for (index, entry) in parts.enumerated() {
            let cacheURL = store.partTranscriptURL(entry.part, in: course)
            let partialURL = store.partCheckpointURL(entry.part, in: course)
            let transcript: Transcript
            if let cached = Self.cachedTranscript(at: cacheURL, for: entry.url) {
                transcript = cached
            } else {
                guard let model = try? TranscriptionCheckpoint.FileStamp(job.modelURL) else {
                    throw WhisperCppEngine.EngineError.modelLoadFailed(job.modelURL)
                }
                let input = try TranscriptionCheckpoint.Input(
                    media: .init(entry.url), model: model, language: job.language)
                let checkpoint = TranscriptionCheckpoint(url: partialURL, input: input)
                setActivity(.transcribing((Double(index) + checkpoint.progress) / Double(partCount)), for: lectureID)
                let samples = try await AudioExtractor.pcm16kMono(from: entry.url)
                transcript = try await worker.transcribe(samples: samples, modelURL: job.modelURL,
                    input: input, checkpoint: checkpoint) { [weak self] progress in
                    Task { @MainActor in
                        guard let self, case .transcribing(let previous) = self.activities[lectureID] else { return }
                        let fraction = (Double(index) + progress) / Double(partCount)
                        if fraction > previous { self.setActivity(.transcribing(fraction), for: lectureID) }
                    }
                }
                try JSONEncoder().encode(transcript.segments).write(to: cacheURL, options: .atomic)
            }
            // Publish the complete cache first, so quitting at any instruction is recoverable.
            try? FileManager.default.removeItem(at: partialURL)
            setActivity(.transcribing(Double(index + 1) / Double(partCount)), for: lectureID)
            let assetDuration = try? await AVURLAsset(url: entry.url).load(.duration).seconds
            let currentOffset = offset
            allSegments += transcript.segments.map {
                TranscriptSegment(start: $0.start + currentOffset, end: $0.end + currentOffset, text: $0.text)
            }
            let partDuration: TimeInterval
            if let assetDuration, assetDuration.isFinite, assetDuration > 0 {
                partDuration = assetDuration
            } else {
                partDuration = transcript.segments.last?.end ?? 0
            }
            var updated = entry.part
            updated.duration = partDuration
            updatedParts.append(updated)
            spans[entry.part.id] = currentOffset...(currentOffset + partDuration)
            offset += partDuration
        }
        store.stampPriorSpans(spans, of: lecture, in: course)

        let merged = Transcript(segments: allSegments)
        try merged.srt.write(to: store.productURL(lecture, in: course, ext: "srt"), atomically: true, encoding: .utf8)
        try merged.text.write(to: store.productURL(lecture, in: course, ext: "txt"), atomically: true, encoding: .utf8)
        try JSONEncoder().encode(merged.segments)
            .write(to: store.productURL(lecture, in: course, ext: "segments.json"), options: .atomic)

        try mark(lecture, in: course) {
            // Merge by id so parts whose media was missing are not dropped
            if var existing = $0.parts {
                for updated in updatedParts {
                    if let i = existing.firstIndex(where: { $0.id == updated.id }) { existing[i] = updated }
                }
                $0.parts = existing
            }
            $0.phase = .transcribed
            $0.errorMessage = nil
        }
    }

    // Runs key-point extraction right after a transcription lands
    private func autoExtract(of lecture: Lecture, in course: Course) async {
        guard let config = Settings.chatConfig else { return }
        guard let course = store.course(id: course.id),
              let lecture = store.lecture(id: lecture.id, in: course) else { return }
        let storageToken = store.beginUsingStorage(in: course)
        defer { store.endUsingStorage(storageToken) }
        let analysisURL = store.productURL(lecture, in: course, ext: "analysis.json")
        let segmentsURL = store.productURL(lecture, in: course, ext: "segments.json")
        // Re-extract when the transcript is newer than the analysis (e.g. after appending a part)
        func modified(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        let analysisFresh = FileManager.default.fileExists(atPath: analysisURL.path)
            && modified(analysisURL) >= modified(segmentsURL)
        guard !analysisFresh,
              let transcript = try? String(contentsOf: store.productURL(lecture, in: course, ext: "txt"), encoding: .utf8),
              !transcript.isEmpty else { return }
        // A transcript past the budget is a job worth choosing a channel for, not one to start silently
        guard TranscriptChunker.estimatedTokens(transcript) <= 12_000 else { return }

        setActivity(.analyzing, for: lecture.id)
        do {
            let references = store.priorAnalyses(of: lecture, in: course).references
            let result = try await LectureAnalyzer().extract(
                transcript: transcript, client: ChatClient(config: config), references: references
            )
            try JSONEncoder().encode(result).write(to: analysisURL, options: .atomic)
            try mark(lecture, in: course) { $0.errorMessage = nil }
        } catch {
            if let analyzeError = error as? LectureAnalyzer.AnalyzeError {
                let rawURL = store.productURL(lecture, in: course, ext: "analysis-raw.txt")
                try? analyzeError.rawResponse.write(to: rawURL, atomically: true, encoding: .utf8)
            }
            NSLog("Recap auto-extract failed for %@: %@", lecture.name, error.localizedDescription)
        }
        setActivity(nil, for: lecture.id)
    }

    private static func cachedTranscript(at url: URL, for media: URL) -> Transcript? {
        guard let cacheDate = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              let mediaDate = try? media.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              cacheDate >= mediaDate,
              let data = try? Data(contentsOf: url),
              let segments = try? JSONDecoder().decode([TranscriptSegment].self, from: data),
              !segments.isEmpty else { return nil }
        return Transcript(segments: segments)
    }

    // Banner only when the app is in the background — foreground users see the list update live
    private func notifyIfBackgrounded(_ lecture: Lecture) {
        #if canImport(UIKit)
        guard UIApplication.shared.applicationState != .active else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = lecture.name
            content.body = String(localized: "转写完成，可以提取重点了")
            content.userInfo = ["lectureID": lecture.id.uuidString]
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: lecture.id.uuidString, content: content, trigger: nil))
        }
        #endif
    }

    // MARK: - State plumbing

    private func setActivity(_ activity: Activity?, for lectureID: UUID) {
        activities[lectureID] = activity
        onActivity?(lectureID)
        NotificationCenter.default.post(
            name: Self.activityDidChange, object: nil, userInfo: ["lectureID": lectureID]
        )
    }

    private func mark(_ lecture: Lecture, in course: Course, _ mutate: (inout Lecture) -> Void) throws {
        guard var current = store.lecture(id: lecture.id, in: course) else { throw LibraryStore.StorageError.missingRecord }
        mutate(&current)
        try store.updateLecture(current, in: course).get()
    }

    private func fail(_ lecture: Lecture, in course: Course, error: Error) {
        do {
            try mark(lecture, in: course) {
                $0.phase = .failed
                $0.errorMessage = error.localizedDescription
            }
        } catch {
            NSLog("Recap could not save transcription failure: %@", error.localizedDescription)
        }
    }
}

// Model loading, blocking whisper_full and checkpoint writes all run on this serial queue.
// Its private Whisper context is never shared across threads concurrently.
private final class WhisperWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.rio.Recap.whisper", qos: .userInitiated)
    private var cachedEngine: (model: TranscriptionCheckpoint.FileStamp, engine: WhisperCppEngine)?

    func releaseEngine() {
        queue.sync { cachedEngine = nil }
    }

    func transcribe(
        samples: [Float],
        modelURL: URL,
        input: TranscriptionCheckpoint.Input,
        checkpoint: TranscriptionCheckpoint,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Transcript {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result {
                    let engine = try self.engine(for: input.model, at: modelURL)
                    return try checkpoint.transcribe(sampleCount: samples.count, onProgress: onProgress) { offset, events in
                        try engine.transcribe(samples: samples, language: input.language,
                                              offsetMilliseconds: offset, onEvent: events)
                    }
                })
            }
        }
    }

    private func engine(for model: TranscriptionCheckpoint.FileStamp, at url: URL) throws -> WhisperCppEngine {
        if let cachedEngine, cachedEngine.model == model { return cachedEngine.engine }
        cachedEngine = nil
        let engine = try WhisperCppEngine(modelPath: url)
        cachedEngine = (model, engine)
        return engine
    }
}

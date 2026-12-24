//
//  TranscriptionJournal.swift
//  Recap
//
//  Created by Rio on 12/24/26.
//

import Foundation

// Only explicit requests belong here. A downloaded lecture may have been left idle deliberately.
struct TranscriptionJournal {
    struct Job: Codable {
        enum Stage: String, Codable {
            case download, useLocalMedia, freshPass, ready
        }

        let courseID: UUID
        let lectureID: UUID
        let partIDs: [UUID]
        let modelURL: URL
        let language: String
        var stage: Stage
    }

    private let url: URL
    private(set) var jobs: [Job] = []

    init(root: URL) {
        url = root.appendingPathComponent(".recap-transcription-queue.json")
    }

    mutating func load() throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let data = try Data(contentsOf: url)
        do {
            var seen = Set<UUID>()
            jobs = try JSONDecoder().decode([Job].self, from: data)
                .filter { seen.insert($0.lectureID).inserted }
        } catch {
            // Keep the original available for recovery without blocking new requests.
            try FileManager.default.moveItem(at: url, to: url.appendingPathExtension(UUID().uuidString))
            NSLog("Recap preserved an unreadable transcription queue: %@", error.localizedDescription)
        }
    }

    mutating func append(_ job: Job) throws {
        // A manual retry replaces a request deferred because its model was unavailable.
        try save(jobs.filter { $0.lectureID != job.lectureID } + [job])
    }

    // Downloads run concurrently. Persist the order in which they enter the serial task chain.
    mutating func markReady(_ job: Job) throws {
        var updated = jobs
        guard let index = updated.firstIndex(where: { $0.lectureID == job.lectureID }) else { return }
        updated[index].stage = .ready
        if job.stage == .download {
            let ready = updated.remove(at: index)
            updated.append(ready)
        }
        try save(updated)
    }

    mutating func remove(_ lectureID: UUID) throws {
        try save(jobs.filter { $0.lectureID != lectureID })
    }

    private mutating func save(_ updated: [Job]) throws {
        try JSONEncoder().encode(updated).write(to: url, options: .atomic)
        jobs = updated
    }
}

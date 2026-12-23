import Foundation

/// The ledger's writes for the retry reconcile: fill in what the worker's records
/// say about one reservation, whether or not it is settled yet.
extension WiltedCloudSpendLedger {
    /// Fills the blanks of one entry from `note`. Nothing already recorded is
    /// overwritten, except that `saved` and `succeeded` only ever turn on. With
    /// `markStarted`, an entry that never saw a job start records it now, so a
    /// relaunch knows the job reached the cloud.
    func annotate(
        id: String, note: WiltedCloudJobNote, markStarted: Bool = false, now: Date = Date()
    ) async throws {
        try await file.perform { _ in
            try file.withLock {
                var entries = Self.prune(try readEntries(), now: now)
                guard let index = entries.firstIndex(where: { $0.id == id && $0.isTranscribe }) else { return }
                var entry = entries[index]
                if markStarted, entry.jobStartedAt == nil { entry.jobStartedAt = now }
                if entry.executionName == nil, let name = note.executionName { entry.executionName = name }
                if entry.requestID == nil, let requestID = note.requestID { entry.requestID = requestID }
                if entry.sourceHash == nil, let hash = note.sourceHash { entry.sourceHash = hash }
                if entry.imageDigest == nil, let digest = note.imageDigest { entry.imageDigest = digest }
                if note.saved { entry.saved = true }
                if note.succeeded { entry.succeeded = true }
                guard entry != entries[index] else { return }
                entries[index] = entry
                try write(entries)
            }
        }
    }

    /// Records that an entry's result is saved, or can never be saved, so no retry looks for it again.
    func markSaved(id: String, now: Date = Date()) async throws {
        try await annotate(id: id, note: WiltedCloudJobNote(executionName: nil, requestID: nil, saved: true), now: now)
    }

    /// Records the execution a lost submit turned out to have created.
    func adopt(id: String, executionName: String, now: Date = Date()) async throws {
        try await annotate(
            id: id, note: WiltedCloudJobNote(executionName: executionName, requestID: nil), now: now)
    }
}

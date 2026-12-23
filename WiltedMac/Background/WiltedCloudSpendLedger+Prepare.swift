import Foundation

extension WiltedCloudSpendEntry {
    /// Open until it is settled and its result is saved, discarded or failed,
    /// with no restart or discard still to finish.
    var isOpenPrepare: Bool {
        guard isPrepare else { return false }
        let closed = isSettled && restartPending == nil && discardUnfinished != true && failing == nil
            && (saved == true || discard == true || failure != nil)
        return !closed
    }

    var prepareExecutionNames: [String] {
        var names = executionNames ?? []
        if let executionName, !names.contains(executionName) { names.append(executionName) }
        return names
    }

    var prepareReservedSeconds: Double {
        reservedAudioSeconds ?? WiltedCloudPreparePricing.maximumReservedAudioSeconds
    }

    /// The full task timeout of the request this entry reserved for.
    var prepareTimeoutSeconds: Int {
        WiltedCloudPreparePricing.taskTimeoutSeconds(audioSeconds: reservedAudioSeconds)
    }
}

/// The spend ledger's prepare-job operations. Prepare entries match only by
/// request ID, so they never touch the transcription-only writers.
extension WiltedCloudSpendLedger {
    /// Reserves one prepare run under the shared 30-day limit. Stated audio
    /// over four hours is refused before any reservation. A request ID that
    /// already has an entry gets that entry back and reserves nothing. For a
    /// restart, the same write clears the old entry's pending mark.
    func reservePrepare(
        episodeID: String, requestID: String, statedAudioSeconds: TimeInterval?,
        reservedAudioSeconds: Double? = nil, modelRequests: Int,
        restartOf: String? = nil, restartReason: String? = nil,
        caps: WiltedCloudSpendCaps, now: Date = Date(), id: String = UUID().uuidString
    ) async throws -> WiltedCloudSpendReservation {
        if let stated = statedAudioSeconds, stated.isFinite,
           stated > WiltedCloudPreparePricing.maximumStatedAudioSeconds {
            throw WiltedCloudSpendRefusal.overFourHours
        }
        let reserved = reservedAudioSeconds
            ?? WiltedCloudPreparePricing.reservedAudioSeconds(statedAudioSeconds: statedAudioSeconds)
        let worstCase = WiltedCloudPreparePricing.worstCaseUSD(
            reservedAudioSeconds: reserved, modelRequests: modelRequests)
        let entry = WiltedCloudSpendEntry(
            id: id, episodeID: episodeID, windowOpening: nil, reservedAt: now, worstCaseUSD: worstCase,
            requestID: requestID, kind: "prepare", reservedAudioSeconds: reserved,
            modelRequests: modelRequests, startState: "reserved", startAttempts: 0, downloads: 0,
            restartOf: restartOf, restartReason: restartReason)
        return try await file.perform { _ in
            try file.withLock {
                var entries = Self.prune(try readEntries(), now: now)
                var admitted = entry
                if let existing = entries.first(where: { $0.isPrepare && $0.requestID == requestID }) {
                    admitted = existing
                } else {
                    try admitWorstCase(worstCase, caps: caps, entries: &entries, now: now)
                    entries.append(entry)
                }
                if let restartOf, let old = entries.firstIndex(where: { $0.isPrepare && $0.requestID == restartOf }) {
                    entries[old].restartPending = nil
                }
                try write(entries)
                return WiltedCloudSpendReservation(
                    id: admitted.id, episodeID: admitted.episodeID, worstCaseUSD: admitted.worstCaseUSD)
            }
        }
    }

    func prepareEntry(requestID: String, now: Date = Date()) async throws -> WiltedCloudSpendEntry? {
        try await entries(now: now).first { $0.isPrepare && $0.requestID == requestID }
    }

    /// One locked read-modify-write of the prepare entry with this request ID.
    private func changePrepare<T: Sendable>(
        _ requestID: String, now: Date,
        _ body: @escaping @Sendable (inout [WiltedCloudSpendEntry], Int) throws -> T
    ) async throws -> T? {
        try await file.perform { _ in
            try file.withLock {
                var entries = Self.prune(try readEntries(), now: now)
                guard let index = entries.firstIndex(where: { $0.isPrepare && $0.requestID == requestID })
                else { return nil }
                let before = entries
                let value = try body(&entries, index)
                if entries != before { try write(entries) }
                return value
            }
        }
    }

    @discardableResult
    func updatePrepare(
        requestID: String, now: Date = Date(),
        _ mutate: @escaping @Sendable (inout WiltedCloudSpendEntry) -> Void
    ) async throws -> WiltedCloudSpendEntry? {
        try await changePrepare(requestID, now: now) { entries, index in
            mutate(&entries[index])
            return entries[index]
        }
    }

    /// Marks the entry `starting` before anything is launched. Only a reserved
    /// or uncertain run that nobody discarded or closed may start, so two
    /// callers cannot launch it twice. `repeated` is true when an earlier
    /// launch may have submitted it.
    func beginPrepareStart(
        requestID: String, imageDigest: String?, now: Date = Date()
    ) async throws -> (entry: WiltedCloudSpendEntry, repeated: Bool)? {
        let result: (WiltedCloudSpendEntry, Bool)?? = try await changePrepare(requestID, now: now) { entries, index in
            var entry = entries[index]
            guard !entry.isSettled, entry.discard != true, entry.failure == nil, entry.failing == nil,
                  entry.restartPending == nil,
                  entry.startState == "reserved" || entry.startState == "uncertain" else { return nil }
            let repeated = (entry.startAttempts ?? 0) > 0
            entry.startState = "starting"
            entry.startAttempts = (entry.startAttempts ?? 0) + 1
            entry.lastStartAttemptAt = now
            if entry.imageDigest == nil { entry.imageDigest = imageDigest }
            entries[index] = entry
            return (entry, repeated)
        }
        guard let value = result ?? nil else { return nil }
        return (value.0, value.1)
    }

    /// Admits more model requests than were first reserved for, under the limit.
    /// False, changing nothing, for a discarded or closed entry.
    func raisePrepareModelRequests(
        requestID: String, to count: Int, caps: WiltedCloudSpendCaps, now: Date = Date()
    ) async throws -> Bool {
        let admitted: Bool? = try await changePrepare(requestID, now: now) { entries, index in
            let entry = entries[index]
            guard !entry.isSettled, entry.discard != true, entry.failure == nil, entry.failing == nil
            else { return false }
            let extra = count - (entry.modelRequests ?? 0)
            guard extra > 0 else { return true }
            let cost = Double(extra) * WiltedCloudPreparePricing.modelRequestWorstCaseUSD(
                reservedAudioSeconds: entries[index].prepareReservedSeconds)
            try admitWorstCase(cost, caps: caps, entries: &entries, now: now)
            entries[index].worstCaseUSD += cost
            entries[index].modelRequests = count
            return true
        }
        return admitted == true
    }

    /// Admits and counts one download before `cloud-collect`. From the third
    /// download on, one more largest-file transfer is reserved first under the
    /// same limit check. The bytes are provisionally the largest file. All of it
    /// is one write, so a crash cannot leave count and reservation out of step.
    @discardableResult
    func claimDownload(
        requestID: String, caps: WiltedCloudSpendCaps, now: Date = Date()
    ) async throws -> WiltedCloudSpendEntry? {
        let result: WiltedCloudSpendEntry?? = try await changePrepare(requestID, now: now) { entries, index in
            var entry = entries[index]
            guard !entry.isSettled, entry.discard != true, entry.saved != true else { return nil }
            let current = entry.downloads ?? 0
            let reserved = entry.prepareReservedSeconds
            if current >= 2 {
                let extra = WiltedCloudPreparePricing.largestTransferUSD(reservedAudioSeconds: reserved)
                try admitWorstCase(extra, caps: caps, entries: &entries, now: now)
                entry.worstCaseUSD += extra
            }
            entry.downloads = current + 1
            entry.bytesTransferred = (entry.bytesTransferred ?? 0)
                + WiltedCloudPreparePricing.largestFileBytes(reservedAudioSeconds: reserved)
            entries[index] = entry
            return entry
        }
        return result ?? nil
    }

    /// Replaces a claimed download's provisional bytes with what really moved.
    /// A download that moved nothing is uncounted, so an offline Mac cannot pile
    /// up transfer reservations.
    func recordDownload(requestID: String, bytes: Int, now: Date = Date()) async throws {
        try await updatePrepare(requestID: requestID, now: now) { entry in
            guard !entry.isSettled, let downloads = entry.downloads, downloads > 0 else { return }
            let reserved = entry.prepareReservedSeconds
            let largest = WiltedCloudPreparePricing.largestFileBytes(reservedAudioSeconds: reserved)
            entry.bytesTransferred = max(0, (entry.bytesTransferred ?? largest) - largest + max(0, bytes))
            guard bytes <= 0 else { return }
            entry.downloads = downloads - 1
            if downloads > 2 {
                entry.worstCaseUSD -= WiltedCloudPreparePricing.largestTransferUSD(reservedAudioSeconds: reserved)
            }
        }
    }

    /// Settles a prepare entry from every execution carrying its request ID,
    /// billed tokens and bytes downloaded. Missing counts keep their worst case.
    /// An already settled entry is left as it is.
    @discardableResult
    func settlePrepare(
        requestID: String, executions: [WiltedCloudPrepareExecution]?,
        usage: [WiltedCloudPrepareUsage]?, unansweredRequests: Int?,
        succeeded: Bool? = nil, now: Date = Date()
    ) async throws -> WiltedCloudSpendEntry? {
        let changed: WiltedCloudSpendEntry? = try await changePrepare(requestID, now: now) { entries, index in
            var entry = entries[index]
            guard !entry.isSettled else { return entry }
            let settled = WiltedCloudPreparePricing.settlement(
                entry: entry, executions: executions, usage: usage, unansweredRequests: unansweredRequests)
            entry.settledUSD = settled.usd
            entry.seconds = settled.seconds
            entry.settledAt = now
            if succeeded == true { entry.succeeded = true }
            var names = entry.executionNames ?? []
            for name in (executions ?? []).compactMap(\.name) where !names.contains(name) { names.append(name) }
            if !names.isEmpty { entry.executionNames = names }
            entries[index] = entry
            return entry
        }
        if changed != nil { postSettled() }
        return changed
    }

    /// Drops a reservation for a start the worker refused without submitting.
    func releasePrepare(requestID: String, now: Date = Date()) async throws {
        let changed: Bool? = try await changePrepare(requestID, now: now) { entries, index in
            entries.remove(at: index)
            return true
        }
        if changed == true { postSettled() }
    }

    /// Drops a reservation that was never launched. False once a launch began.
    func releaseUnstartedPrepare(requestID: String, now: Date = Date()) async throws -> Bool {
        let changed: Bool? = try await changePrepare(requestID, now: now) { entries, index in
            guard entries[index].startState == "reserved", !entries[index].isSettled else { return false }
            entries.remove(at: index)
            return true
        }
        if changed == true { postSettled() }
        return changed == true
    }
}

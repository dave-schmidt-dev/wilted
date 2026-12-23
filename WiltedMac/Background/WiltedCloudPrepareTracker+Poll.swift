import Foundation

extension WiltedCloudPrepareTracker {
    static let startUnknownExpiry: TimeInterval = 24 * 60 * 60
    static let checkUnreachableExpiry: TimeInterval = 24 * 60 * 60
    static let checkBatchSize = 50

    /// Runs at launch, on wake and on the 30 s timer. Overlapping calls join
    /// the one already running.
    func poll() async {
        if let task = pollTask {
            await task.value
            return
        }
        // The task clears itself, so a caller that only joined never clears a later one.
        let task = Task {
            await self.performPoll()
            self.pollTask = nil
        }
        pollTask = task
        await task.value
    }

    private func performPoll() async {
        startObservingSettlements()
        if !didPrepareLaunch {
            guard await prepareForLaunch() else { return }
            didPrepareLaunch = true
        }
        await retryWaitingStarts()
        for entry in await openEntries() ?? [] where entry.discard == true && entry.restartPending == nil {
            guard let id = entry.requestID, !launching.contains(id) else { continue }
            if await releaseIfUnstarted(entry) { continue }
            await discardEntry(entry)
        }
        for entry in await openEntries() ?? [] where entry.failing != nil && entry.discard != true {
            guard !launching.contains(entry.requestID ?? "") else { continue }
            await finishFailing(entry, run: lastRunInfo[entry.requestID ?? ""])
        }
        // `starting` with no launch in flight means an earlier process stopped there.
        for entry in await openEntries() ?? [] where entry.startState == "starting" {
            guard let id = entry.requestID, !launching.contains(id) else { continue }
            await markUncertain(id)
        }
        let checkable = (await openEntries() ?? []).filter {
            $0.discard != true && $0.failing == nil && $0.restartPending == nil && $0.startState != "reserved"
                && !launching.contains($0.requestID ?? "")
        }
        var first = 0
        while first < checkable.count {
            let end = min(first + Self.checkBatchSize, checkable.count)
            await check(Array(checkable[first..<end]))
            first = end
        }
        // After the check, so a run that did start is collected rather than started again.
        for entry in await openEntries() ?? [] { await startAgainIfDue(entry) }
    }

    /// False when the ledger could not be read, so the next poll does it.
    private func prepareForLaunch() async -> Bool {
        removeCollectLeftovers()
        guard let open = await openEntries() else { return false }
        let openIDs = Set(open.compactMap(\.requestID))
        for url in launcher.resultFiles() {
            guard let data = launcher.readResult(at: url) else { continue }
            // A refusal names no request, so the file's name is the fallback.
            let id = WiltedCloudPrepareJSON.requestID(in: data)
                ?? String(url.lastPathComponent.prefix(36))
            // Read again each time: an earlier file may have changed the entry.
            guard openIDs.contains(id), !launching.contains(id), let entry = await prepareEntry(id)
            else { continue }
            guard entry.startState == "starting" || entry.startState == "uncertain", !entry.isSettled else {
                launcher.removeResult(at: url)
                continue
            }
            var answer = WiltedCloudPrepareStartAnswer.parse(data)
            // After a repeat, a refusal may be an earlier attempt's: it says
            // nothing about the run the later one may have started.
            let repeated = (entry.startAttempts ?? 1) > 1
            if repeated, case .failed = answer { answer = .unknown }
            await handleStartAnswer(
                episodeID: entry.episodeID, requestID: id, answer: answer,
                repeated: repeated, resultPath: url)
        }
        guard let remaining = await openEntries() else { return false }
        let active = Set(remaining.compactMap(\.requestID))
        launcher.cleanupLeftovers(activeRequestIDs: active.union(launching), now: now())
        return true
    }

    /// A stopped collect leaves its output or its staging folder behind.
    private func removeCollectLeftovers() {
        let manager = FileManager.default
        guard let urls = try? manager.contentsOfDirectory(
            at: collectDirectory, includingPropertiesForKeys: nil, options: []) else { return }
        for url in urls { try? manager.removeItem(at: url) }
    }

    // MARK: Repeating a start

    private func startAgainIfDue(_ stale: WiltedCloudSpendEntry) async {
        guard let id = stale.requestID, !launching.contains(id) else { return }
        launching.insert(id)
        defer { launching.remove(id) }
        // The list was read before other steps ran, so decide on a fresh copy.
        guard let entry = await prepareEntry(id), !entry.isSettled, entry.discard != true,
              entry.failure == nil, entry.failing == nil, entry.restartPending == nil,
              entry.startState == "reserved" || entry.startState == "uncertain" else { return }
        if entry.startState == "uncertain" {
            let since = entry.uncertainSince ?? entry.reservedAt
            if now().timeIntervalSince(since) >= Self.startUnknownExpiry {
                await fail(entry, code: "start-unknown", run: nil)
                return
            }
            guard uncertainAttemptIsDue(entry) else { return }
        }
        // Nothing was ever launched for a reserved entry, so it may be released.
        let unstarted = entry.startState == "reserved"
        let start: WiltedCloudPrepareStart
        do {
            start = try await host.makeStart(entry.episodeID, id, entry.prepareReservedSeconds)
        } catch {
            if unstarted, (try? await ledger.releaseUnstartedPrepare(requestID: id, now: now())) == true {
                await host.report(entry.episodeID, id, .failed(code: "start-failed"))
            }
            return
        }
        if start.modelRequests > (entry.modelRequests ?? 0) {
            do {
                guard try await ledger.raisePrepareModelRequests(
                    requestID: id, to: start.modelRequests, caps: caps, now: now()) else { return }
            } catch let refusal as WiltedCloudSpendRefusal where unstarted && refusal.kind == .limitReached {
                if (try? await ledger.releaseUnstartedPrepare(requestID: id, now: now())) == true {
                    await host.handOver(entry.episodeID, id, .limitTakeover)
                }
                return
            } catch {
                await host.report(entry.episodeID, id, .waitingForLimit)
                return
            }
        }
        await launch(episodeID: entry.episodeID, requestID: id, start: start)
    }

    private func uncertainAttemptIsDue(_ entry: WiltedCloudSpendEntry) -> Bool {
        let delays: [TimeInterval] = [30, 60, 120, 300, 900]
        let attempts = max(1, entry.startAttempts ?? 1)
        var delay = delays[min(attempts, delays.count) - 1]
        let last: Date
        if let remembered = lastAttemptAt[entry.requestID ?? ""] {
            last = remembered
        } else if let saved = entry.lastStartAttemptAt {
            // The earlier process's start may still be running: its deadline is 90 s.
            last = saved
            delay = max(delay, 120)
        } else {
            return true
        }
        return now().timeIntervalSince(last) >= delay
    }

    // MARK: Cloud check

    private func check(_ batch: [WiltedCloudSpendEntry]) async {
        guard let transcript = await cloudConfig(for: batch),
              let request = WiltedCloudPrepareJSON.data([
                  "operation": "cloud-check", "protocolVersion": 2,
                  "cloudTranscript": transcript, "requestIDs": batch.compactMap(\.requestID),
              ]),
              let response = try? await host.askWorker(request),
              case let .runs(runs) = WiltedCloudPrepareCheckAnswer.parse(response) else {
            for entry in batch { await markCheckUnreadable(entry) }
            return
        }
        for entry in batch {
            guard let requestID = entry.requestID else { continue }
            guard let run = runs[requestID] else {
                await markCheckUnreadable(entry)
                continue
            }
            lastRunInfo[requestID] = run
            guard let fresh = await prepareEntry(requestID), fresh.isOpenPrepare, fresh.failing == nil
            else { continue }
            await handleCheckRun(fresh, run)
        }
    }

    /// Unreadable changes nothing until it has lasted a day.
    private func markCheckUnreadable(_ stale: WiltedCloudSpendEntry) async {
        guard let requestID = stale.requestID, let entry = await prepareEntry(requestID),
              entry.isOpenPrepare, entry.saved != true, entry.discard != true, entry.failing == nil,
              entry.startState == "started" else { return }
        let moment = now()
        guard let since = entry.unreadableSince else {
            await mutateEntry(requestID) { $0.unreadableSince = moment }
            return
        }
        if moment.timeIntervalSince(since) >= Self.checkUnreachableExpiry {
            await fail(entry, code: "cloud-unreachable", run: nil)
        }
    }

    private func handleCheckRun(_ entry: WiltedCloudSpendEntry, _ run: WiltedCloudPrepareCheckRun) async {
        guard let requestID = entry.requestID else { return }
        // Saved already: only the discard and the settlement are left.
        if entry.saved == true { return await discardEntry(entry) }
        if entry.discard == true { return await discardEntry(entry) }
        switch run.state {
        case "running":
            guard await recordStarted(entry, run) != nil else { return }
            await host.report(entry.episodeID, requestID, .running(stage: run.stage))
        case "finished":
            guard let updated = await recordStarted(entry, run) else { return }
            await collectAndSave(updated)
        case "failed":
            guard let updated = await recordStarted(entry, run) else { return }
            await handleJobFailure(updated, code: run.failure ?? "prepare_failed", run: run)
        case "gone":
            guard let updated = await recordStarted(entry, run) else { return }
            if run.discarded {
                if let marked = await markDiscard(requestID) { await discardEntry(marked) }
            } else {
                await handleJobFailure(updated, code: "gone", run: run)
            }
        case "not-started":
            // An accepted run that nothing can see is as good as unreadable.
            if entry.startState == "started" { await markCheckUnreadable(entry) }
        default:
            await markCheckUnreadable(entry)
        }
    }

    private func recordStarted(
        _ entry: WiltedCloudSpendEntry, _ run: WiltedCloudPrepareCheckRun
    ) async -> WiltedCloudSpendEntry? {
        guard let requestID = entry.requestID else { return nil }
        let moment = now()
        return await mutateEntry(requestID) { current in
            current.startState = "started"
            current.uncertainSince = nil
            current.unreadableSince = nil
            current.lastCheckedAt = moment
            current.executionName = current.executionName ?? run.claimedExecution
            var names = current.executionNames ?? []
            var observed = run.executions.compactMap(\.name)
            if let claimed = run.claimedExecution { observed.append(claimed) }
            for name in observed where !names.contains(name) { names.append(name) }
            if !names.isEmpty { current.executionNames = names }
        }
    }

    // MARK: Polling loop

    /// Checks at launch, then every 30 s while any prepare run is open or
    /// waiting. Wake calls `poll()` directly.
    func beginPolling() {
        keepPolling = true
        ensurePollingLoop()
    }

    func ensurePollingLoop() {
        guard keepPolling else { return }
        pollingWanted = true
        guard pollingLoopTask == nil else { return }
        pollingLoopTask = Task { [weak self] in await self?.runPollingLoop() }
    }

    private func runPollingLoop() async {
        while !Task.isCancelled {
            pollingWanted = false
            await poll()
            // An unreadable ledger is not an empty one: keep trying.
            let none = await openEntries()?.isEmpty == true
            // A start admitted during the awaits above set the flag again.
            if none && waitingStarts.isEmpty && !pollingWanted { break }
            do { try await sleep(pollInterval) } catch { break }
        }
        if !Task.isCancelled { pollingLoopTask = nil }
    }
}

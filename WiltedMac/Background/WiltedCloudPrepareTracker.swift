import Foundation

/// Tracks every open Cloud prepare run: starts it, checks it, collects, saves
/// and settles it. It never cancels a run except for an explicit discard.
///
/// Every step is written to the spend ledger before the next one begins, so a
/// quit anywhere resumes at the next launch. Call `beginPolling()` at launch,
/// `poll()` on wake, `start` for a new Keep and `discard` for Cancel, Skip and
/// Remove.
actor WiltedCloudPrepareTracker {
    /// A start that has no reservation yet.
    struct PendingStart: Sendable {
        let episodeID: String
        let requestID: String
        let reservedSeconds: Double
        var restartOf: String?
        var restartReason: String?
    }

    static let configFileName = "cloud-prepare-config.json"
    static let collectDirectoryName = "cloud-prepare-collected"

    let directory: URL
    let host: WiltedCloudPrepareHost
    var caps: WiltedCloudSpendCaps
    let launcher: any WiltedCloudStartLaunching
    let now: @Sendable () -> Date
    let sleep: @Sendable (TimeInterval) async throws -> Void
    let pollInterval: TimeInterval
    let resultTimeout: TimeInterval
    let resultPollInterval: TimeInterval

    /// Request IDs with a start in flight. Taken before the first suspension,
    /// because the actor lets another call in at every `await`.
    var launching: Set<String> = []
    var discarding: Set<String> = []
    var pendingDiscards: Set<String> = []
    var waitingStarts: [String: PendingStart] = [:]
    var lastAttemptAt: [String: Date] = [:]
    var lastRunInfo: [String: WiltedCloudPrepareCheckRun] = [:]
    var collectFailures: [String: (count: Int, at: Date)] = [:]
    var didPrepareLaunch = false
    var pollTask: Task<Void, Never>?
    var retryTask: Task<Void, Never>?
    var settlementObserver: Task<Void, Never>?
    var pollingLoopTask: Task<Void, Never>?
    var pollingWanted = false
    var keepPolling = false

    var ledger: WiltedCloudSpendLedger { WiltedCloudSpendLedger(directory: directory) }
    var collectDirectory: URL {
        directory.appendingPathComponent(Self.collectDirectoryName, isDirectory: true)
    }

    init(
        directory: URL,
        host: WiltedCloudPrepareHost,
        caps: WiltedCloudSpendCaps = .defaults,
        launcher: (any WiltedCloudStartLaunching)? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = {
            try await Task.sleep(for: .seconds($0))
        },
        pollInterval: TimeInterval = 30,
        resultTimeout: TimeInterval = 100,
        resultPollInterval: TimeInterval = 0.25
    ) {
        self.directory = directory
        self.host = host
        self.caps = caps
        self.launcher = launcher ?? WiltedCloudStartLauncher(stateDirectory: directory, now: now)
        self.now = now
        self.sleep = sleep
        self.pollInterval = pollInterval
        self.resultTimeout = resultTimeout
        self.resultPollInterval = resultPollInterval
    }

    func updateCaps(_ caps: WiltedCloudSpendCaps) {
        self.caps = caps
    }

    func stop() {
        keepPolling = false
        settlementObserver?.cancel()
        settlementObserver = nil
        pollingLoopTask?.cancel()
        pollingLoopTask = nil
    }

    // MARK: Starting

    /// Builds the start document, reserves, marks `starting` and launches.
    /// A request ID that already has an entry, or another start in flight for
    /// the same ID, does nothing.
    func start(episodeID: String, requestID: String, statedSeconds: TimeInterval?) async {
        guard !launching.contains(requestID), waitingStarts[requestID] == nil else { return }
        launching.insert(requestID)
        defer { launching.remove(requestID) }
        startObservingSettlements()
        guard let entries = try? await ledger.entries(now: now()) else {
            await host.report(episodeID, requestID, .failed(code: "ledgerUnavailable"))
            return
        }
        if entries.contains(where: {
            $0.isPrepare && ($0.requestID == requestID || $0.restartPending == requestID)
        }) { return }
        if pendingDiscards.remove(requestID) != nil {
            await host.report(episodeID, requestID, .discarded)
            return
        }
        if let statedSeconds, statedSeconds.isFinite,
           statedSeconds > WiltedCloudPreparePricing.maximumStatedAudioSeconds {
            await host.handOver(episodeID, requestID, .thisMac)
            return
        }
        await admit(PendingStart(
            episodeID: episodeID, requestID: requestID,
            reservedSeconds: WiltedCloudPreparePricing.reservedAudioSeconds(statedAudioSeconds: statedSeconds)))
    }

    /// Builds, reserves and launches. The caller holds `launching` for the ID.
    func admit(_ pending: PendingStart) async {
        let id = pending.requestID
        let start: WiltedCloudPrepareStart
        do {
            start = try await host.makeStart(pending.episodeID, id, pending.reservedSeconds)
        } catch {
            await clearRestart(pending.restartOf)
            await host.report(pending.episodeID, id, .failed(code: "start-failed"))
            return
        }
        if pendingDiscards.remove(id) != nil {
            await clearRestart(pending.restartOf)
            await host.report(pending.episodeID, id, .discarded)
            return
        }
        do {
            _ = try await ledger.reservePrepare(
                episodeID: pending.episodeID, requestID: id, statedAudioSeconds: nil,
                reservedAudioSeconds: pending.reservedSeconds, modelRequests: start.modelRequests,
                restartOf: pending.restartOf, restartReason: pending.restartReason, caps: caps, now: now())
        } catch let refusal as WiltedCloudSpendRefusal where refusal.kind == .limitReached {
            await host.handOver(pending.episodeID, id, .limitTakeover)
            await clearRestart(pending.restartOf)
            return
        } catch let refusal as WiltedCloudSpendRefusal where refusal.kind == .limitBusy {
            // A restart already waits in the ledger, so it survives a quit.
            if pending.restartOf == nil { waitingStarts[id] = pending }
            await host.report(pending.episodeID, id, .waitingForLimit)
            return
        } catch {
            await host.report(pending.episodeID, id, .failed(code: "ledgerUnavailable"))
            return
        }
        if pendingDiscards.remove(id) != nil {
            _ = try? await ledger.releaseUnstartedPrepare(requestID: id, now: now())
            await host.report(pending.episodeID, id, .discarded)
            return
        }
        if keepPolling { ensurePollingLoop() }
        await launch(episodeID: pending.episodeID, requestID: id, start: start)
    }

    /// Tries every start and restart that waits for room under the limit, on a
    /// settlement and on each poll. Calls run one after another.
    func retryWaitingStarts() async {
        let previous = retryTask
        let task = Task {
            await previous?.value
            await self.performRetry()
        }
        retryTask = task
        await task.value
    }

    /// Hands back every start still waiting for the limit. None of them reached Google.
    func takeWaitingStarts() -> [PendingStart] {
        let items = waitingStarts.values.sorted { $0.requestID < $1.requestID }
        waitingStarts.removeAll()
        return items
    }

    private func performRetry() async {
        for item in waitingStarts.values.sorted(by: { $0.requestID < $1.requestID }) {
            let id = item.requestID
            guard waitingStarts[id] != nil, !launching.contains(id) else { continue }
            launching.insert(id)
            waitingStarts.removeValue(forKey: id)
            await admit(item)
            launching.remove(id)
        }
        for entry in await openEntries() ?? [] where entry.restartPending != nil {
            await resumeRestart(entry)
        }
    }

    func startObservingSettlements() {
        guard settlementObserver == nil else { return }
        let path = directory.standardizedFileURL.path
        settlementObserver = Task { [weak self] in
            for await note in NotificationCenter.default.notifications(
                named: WiltedCloudSpendLedger.didSettleNotification) {
                if let directory = note.userInfo?["directory"] as? String, directory != path { continue }
                guard let self else { return }
                await self.retryWaitingStarts()
            }
        }
    }

    // MARK: Launching

    /// The caller holds `launching` for the ID. The entry is marked `starting`
    /// on disk before the process exists; if that fails nothing is launched.
    func launch(episodeID: String, requestID id: String, start: WiltedCloudPrepareStart) async {
        let digest = start.cloudTranscript["imageDigest"] as? String
        guard let begun = try? await ledger.beginPrepareStart(
            requestID: id, imageDigest: digest, now: now()) else { return }
        let repeated = begun.repeated
        lastAttemptAt[id] = now()
        saveConfig(start.cloudTranscript)
        if !repeated { await host.report(episodeID, id, .starting) }
        let launched: WiltedCloudStartLaunch
        do {
            let resultPath = try launcher.newResultPath(requestID: id)
            guard let prepare = WiltedCloudPrepareJSON.object(start.prepareRequest) else {
                throw WiltedCloudStartLaunchError.unavailable
            }
            var object: [String: Any] = [
                "operation": "cloud-start", "protocolVersion": 2,
                "cloudTranscript": start.cloudTranscript, "requestID": id,
                "resultPath": resultPath.path, "prepareRequest": prepare,
            ]
            if repeated { object["uncertain"] = true }
            guard let request = WiltedCloudPrepareJSON.data(object) else {
                throw WiltedCloudStartLaunchError.unavailable
            }
            launched = try launcher.launch(request: request, resultPath: resultPath, requestID: id)
        } catch {
            // No process exists for this attempt, but an earlier one may have submitted.
            if repeated {
                await markUncertain(id)
            } else {
                try? await ledger.releasePrepare(requestID: id, now: now())
                await host.report(episodeID, id, .failed(code: "start-failed"))
            }
            return
        }
        let result = await waitForResult(launched)
        await handleStartAnswer(
            episodeID: episodeID, requestID: id, answer: WiltedCloudPrepareStartAnswer.parse(result),
            repeated: repeated, resultPath: launched.resultPath)
    }

    private func waitForResult(_ launch: WiltedCloudStartLaunch) async -> Data? {
        let deadline = now().addingTimeInterval(resultTimeout)
        while true {
            if let data = launcher.readResult(at: launch.resultPath) { return data }
            if !launcher.isProcessAlive(launch.processID) {
                return launcher.readResult(at: launch.resultPath)
            }
            if now() >= deadline { return nil }
            do { try await sleep(resultPollInterval) } catch { return nil }
        }
    }

    func handleStartAnswer(
        episodeID: String, requestID: String, answer: WiltedCloudPrepareStartAnswer,
        repeated: Bool, resultPath: URL
    ) async {
        let moment = now()
        switch answer {
        case let .started(name, digest, _, _):
            let entry = await mutateEntry(requestID) { entry in
                entry.startState = "started"
                entry.executionName = entry.executionName ?? name
                var names = entry.executionNames ?? []
                if !names.contains(name) { names.append(name) }
                entry.executionNames = names
                if let digest { entry.imageDigest = digest }
                entry.uncertainSince = nil
                entry.unreadableSince = nil
            }
            guard let entry else { return }
            launcher.removeResult(at: resultPath)
            if entry.discard == true {
                await discardEntry(entry)
            } else {
                await host.report(episodeID, requestID, .running(stage: nil))
            }
        case .discarded:
            guard let entry = await markDiscard(requestID) else { return }
            launcher.removeResult(at: resultPath)
            await discardEntry(entry)
        case let .failed(code, _):
            // These two are answered before the worker looks for an earlier run.
            if repeated && (code == "invalid-request" || code == "cloud-too-long") {
                await handleStartAnswer(
                    episodeID: episodeID, requestID: requestID, answer: .unknown,
                    repeated: repeated, resultPath: resultPath)
                return
            }
            let discarded = await prepareEntry(requestID)?.discard == true
            try? await ledger.releasePrepare(requestID: requestID, now: moment)
            launcher.removeResult(at: resultPath)
            forget(requestID)
            if discarded {
                await host.report(episodeID, requestID, .discarded)
            } else if code == "cloud-too-long" {
                await host.handOver(episodeID, requestID, .thisMac)
            } else {
                await host.report(episodeID, requestID, .failed(code: code))
            }
        case .unknown, .unreadable:
            let entry = await markUncertain(requestID)
            launcher.removeResult(at: resultPath)
            if let entry, entry.discard == true { await discardEntry(entry) }
        }
    }

    @discardableResult
    func markUncertain(_ requestID: String) async -> WiltedCloudSpendEntry? {
        let moment = now()
        return await mutateEntry(requestID) { entry in
            entry.startState = "uncertain"
            if entry.uncertainSince == nil { entry.uncertainSince = moment }
        }
    }

    // MARK: Discard

    /// Marks the entry before anything else, so the mark survives a quit, then
    /// runs `cloud-discard`. Never waits for a start in flight.
    func discard(requestID id: String) async {
        startObservingSettlements()
        let waiting = waitingStarts.removeValue(forKey: id)
        let found = ((try? await ledger.entries(now: now())) ?? []).first {
            $0.isPrepare && ($0.requestID == id || $0.restartPending == id)
        }
        guard let requestID = found?.requestID, let marked = await markDiscard(requestID) else {
            if let waiting, !launching.contains(id) {
                await host.report(waiting.episodeID, id, .discarded)
            } else {
                pendingDiscards.insert(id)
            }
            return
        }
        if let newID = marked.restartPending {
            if launching.contains(newID) {
                pendingDiscards.insert(newID)
            } else {
                await resumeRestart(marked)
            }
            return
        }
        if await releaseIfUnstarted(marked) { return }
        if launching.contains(requestID) {
            // The claim stops a late start; the launch settles when it answers.
            _ = await askDiscard(marked)
            return
        }
        await discardEntry(marked)
    }

    func markDiscard(_ requestID: String) async -> WiltedCloudSpendEntry? {
        await mutateEntry(requestID) { entry in
            entry.discard = true
            entry.discardUnfinished = true
            // The discard wins over a failure that was still being closed.
            entry.failing = nil
            entry.failingRoute = nil
        }
    }

    /// A reservation that was never launched has nothing in the cloud.
    func releaseIfUnstarted(_ entry: WiltedCloudSpendEntry) async -> Bool {
        guard entry.startState == "reserved", let id = entry.requestID,
              (try? await ledger.releaseUnstartedPrepare(requestID: id, now: now())) == true else { return false }
        forget(id)
        await host.report(entry.episodeID, id, .discarded)
        return true
    }

    private func askDiscard(_ entry: WiltedCloudSpendEntry) async -> WiltedCloudPrepareDiscardAnswer? {
        guard let requestID = entry.requestID, let transcript = await cloudConfig(for: [entry]),
              let request = WiltedCloudPrepareJSON.data([
                  "operation": "cloud-discard", "protocolVersion": 2,
                  "cloudTranscript": transcript, "requestID": requestID,
              ]),
              let data = try? await host.askWorker(request),
              let answer = WiltedCloudPrepareDiscardAnswer.parse(data),
              answer.ok, answer.state == "discarded" else { return nil }
        return answer
    }

    /// Discards in the cloud, then settles. Also the last step after a save,
    /// where it removes the request's objects and reports `ready`.
    func discardEntry(_ entry: WiltedCloudSpendEntry) async {
        guard let requestID = entry.requestID, entry.isPrepare, !discarding.contains(requestID) else { return }
        discarding.insert(requestID)
        defer { discarding.remove(requestID) }
        guard let answer = await askDiscard(entry) else { return }
        let run = lastRunInfo[requestID]
        // A run that happened but lists no execution has an unknown cost, not none.
        let current = await prepareEntry(requestID) ?? entry
        let ran = current.saved == true || current.succeeded == true
            || ["running", "finished", "failed", "gone"].contains(run?.state ?? "")
        let unlisted = answer.executions.isEmpty && current.prepareExecutionNames.isEmpty && ran
        _ = try? await ledger.settlePrepare(
            requestID: requestID, executions: unlisted ? nil : answer.executions, usage: run?.usage,
            unansweredRequests: run?.unansweredRequests,
            succeeded: entry.saved == true ? true : nil, now: now())
        let closed = await mutateEntry(requestID) { $0.discardUnfinished = nil }
        forget(requestID)
        await host.report(entry.episodeID, requestID, closed?.discard == true ? .discarded : .ready)
    }

    // MARK: Shared helpers

    func forget(_ requestID: String) {
        lastRunInfo[requestID] = nil
        lastAttemptAt[requestID] = nil
        collectFailures[requestID] = nil
    }

    /// Nil when the ledger could not be read, which is not the same as none open.
    func openEntries() async -> [WiltedCloudSpendEntry]? {
        (try? await ledger.entries(now: now()))?.filter { $0.isOpenPrepare && $0.requestID != nil }
    }

    func prepareEntry(_ requestID: String) async -> WiltedCloudSpendEntry? {
        (try? await ledger.prepareEntry(requestID: requestID, now: now())) ?? nil
    }

    @discardableResult
    func mutateEntry(
        _ requestID: String, _ body: @escaping @Sendable (inout WiltedCloudSpendEntry) -> Void
    ) async -> WiltedCloudSpendEntry? {
        (try? await ledger.updatePrepare(requestID: requestID, now: now(), body)) ?? nil
    }

    /// The worker's cloud settings are kept on disk (no secrets), so a check or
    /// a discard after a relaunch does not depend on the episode still existing.
    func saveConfig(_ config: [String: Any]) {
        guard let data = WiltedCloudPrepareJSON.data(config) else { return }
        let url = directory.appendingPathComponent(Self.configFileName)
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func cloudConfig(for entries: [WiltedCloudSpendEntry]) async -> [String: Any]? {
        let url = directory.appendingPathComponent(Self.configFileName)
        if let config = WiltedCloudPrepareJSON.object(try? Data(contentsOf: url)) { return config }
        for entry in entries {
            guard let id = entry.requestID,
                  let start = try? await host.makeStart(entry.episodeID, id, entry.prepareReservedSeconds)
            else { continue }
            return start.cloudTranscript
        }
        return nil
    }
}

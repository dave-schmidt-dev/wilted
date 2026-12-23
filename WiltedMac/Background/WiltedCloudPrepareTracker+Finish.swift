import Foundation

/// What happens once a run has ended: collect, save, fail, restart.
extension WiltedCloudPrepareTracker {
    // MARK: Collect and save

    func collectAndSave(_ entry: WiltedCloudSpendEntry) async {
        guard let requestID = entry.requestID, collectIsDue(requestID) else { return }
        guard let transcript = await cloudConfig(for: [entry]),
              let digest = entry.imageDigest ?? (transcript["imageDigest"] as? String) else { return }
        let manager = FileManager.default
        try? manager.createDirectory(
            at: collectDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // The worker refuses an existing path, so every attempt gets a new one.
        let output = collectDirectory.appendingPathComponent(
            "\(requestID)-\(UUID().uuidString.lowercased()).mp3")
        guard let request = WiltedCloudPrepareJSON.data([
            "operation": "cloud-collect", "protocolVersion": 2,
            "cloudTranscript": transcript, "requestID": requestID,
            "outputPath": output.path, "imageDigest": digest,
        ]) else { return }
        do {
            guard try await ledger.claimDownload(requestID: requestID, caps: caps, now: now()) != nil
            else { return }
        } catch is WiltedCloudSpendRefusal {
            await host.report(entry.episodeID, requestID, .waitingForLimit)
            return
        } catch {
            return
        }
        await host.report(entry.episodeID, requestID, .downloading)
        // A lost or unreadable reply leaves the download counted at the largest file.
        guard let data = try? await host.askWorker(request),
              let answer = WiltedCloudPrepareCollectAnswer.parse(data) else { return noteCollectFailure(requestID) }
        if let bytes = answer.bytesTransferred {
            try? await ledger.recordDownload(requestID: requestID, bytes: bytes, now: now())
        }
        guard answer.ok else {
            if let code = answer.code, code == "cloud-result-invalid" || code == "cloud-image-changed",
               let fresh = await prepareEntry(requestID), fresh.discard != true {
                await fail(fresh, code: code, run: lastRunInfo[requestID])
            } else {
                noteCollectFailure(requestID)
            }
            return
        }
        // Cancel, Skip or Remove may have arrived during the download.
        guard let current = await prepareEntry(requestID), current.discard != true else {
            try? manager.removeItem(at: output)
            return
        }
        await host.report(entry.episodeID, requestID, .saving)
        let outcome: WiltedCloudPrepareSaveOutcome
        do {
            outcome = try await host.save(entry.episodeID, requestID, data)
        } catch {
            try? manager.removeItem(at: output)
            noteCollectFailure(requestID)
            return
        }
        switch outcome {
        case .unusable:
            try? manager.removeItem(at: output)
            if let fresh = await prepareEntry(requestID), fresh.discard != true {
                await fail(fresh, code: "cloud-result-invalid", run: lastRunInfo[requestID])
            }
        case .superseded:
            try? manager.removeItem(at: output)
            if let marked = await markDiscard(requestID) { await discardEntry(marked) }
        case .saved:
            let saved = await mutateEntry(requestID) { current in
                current.saved = true
                current.succeeded = true
            }
            if let saved { await discardEntry(saved) }
        }
    }

    /// Each download costs money, so after two failures the wait doubles from
    /// 15 minutes to six hours.
    private func collectIsDue(_ requestID: String) -> Bool {
        guard let failed = collectFailures[requestID], failed.count >= 2 else { return true }
        let delay = min(6 * 3_600, 900 * pow(2, Double(min(failed.count - 2, 10))))
        return now().timeIntervalSince(failed.at) >= delay
    }

    private func noteCollectFailure(_ requestID: String) {
        collectFailures[requestID] = ((collectFailures[requestID]?.count ?? 0) + 1, now())
    }

    // MARK: Failures and restarts

    /// Saves the answer on the entry, then settles, tells the app, and only then
    /// closes it, so a quit between the steps repeats them instead of losing it.
    func fail(
        _ entry: WiltedCloudSpendEntry, code: String, run: WiltedCloudPrepareCheckRun?,
        route: WiltedCloudPrepareHandOver? = nil
    ) async {
        guard let requestID = entry.requestID else { return }
        let intent = await mutateEntry(requestID) { current in
            guard current.discard != true else { return }
            current.failing = code
            current.failingRoute = route?.rawValue
        }
        guard let intent, intent.failing != nil else { return }
        await finishFailing(intent, run: run)
    }

    /// Also how `poll` resumes a failure a quit interrupted.
    func finishFailing(_ entry: WiltedCloudSpendEntry, run: WiltedCloudPrepareCheckRun?) async {
        guard let requestID = entry.requestID, let code = entry.failing else { return }
        await settle(requestID, run: run)
        // A discard that arrived meanwhile cleared the mark and takes over.
        guard let current = await prepareEntry(requestID), current.failing != nil,
              current.discard != true else { return }
        if let route = current.failingRoute.flatMap(WiltedCloudPrepareHandOver.init(rawValue:)) {
            await host.handOver(entry.episodeID, requestID, route)
        } else {
            await host.report(entry.episodeID, requestID, .failed(code: code))
        }
        await mutateEntry(requestID) { current in
            if current.discard != true { current.failure = code }
            current.failing = nil
            current.failingRoute = nil
        }
        forget(requestID)
    }

    private func settle(_ requestID: String, run: WiltedCloudPrepareCheckRun?) async {
        // No rows about a run that ended means its cost is unknown, not zero.
        let executions = run.flatMap { $0.executions.isEmpty ? nil : $0.executions }
        _ = try? await ledger.settlePrepare(
            requestID: requestID, executions: executions, usage: run?.usage,
            unansweredRequests: run?.unansweredRequests, now: now())
    }

    func handleJobFailure(
        _ entry: WiltedCloudSpendEntry, code: String, run: WiltedCloudPrepareCheckRun
    ) async {
        switch WiltedCloudPrepareFailure.answer(for: code) {
        case .failed:
            await fail(entry, code: code, run: run)
        case .uploadPath:
            await fail(entry, code: code, run: run, route: .uploadPath)
        case .thisMac:
            await fail(entry, code: code, run: run, route: .thisMac)
        case .restartOnce:
            // A longer-than-stated run that already had four hours cannot fit.
            let tooLong = code == "longer-than-stated"
                && (entry.restartOf != nil
                    || entry.prepareReservedSeconds >= WiltedCloudPreparePricing.maximumReservedAudioSeconds)
            if tooLong {
                await fail(entry, code: code, run: run, route: .thisMac)
            } else if entry.restartOf != nil {
                await fail(entry, code: code, run: run)
            } else {
                guard let oldID = entry.requestID else { return }
                let newID = UUID().uuidString.lowercased()
                let intent = await mutateEntry(oldID) { current in
                    current.failure = code
                    current.restartPending = newID
                }
                if let intent { await resumeRestart(intent) }
            }
        }
    }

    /// Carries a recorded restart to its reservation. Safe to repeat from any
    /// point: the intent stays on the old entry until the new one is written.
    func resumeRestart(_ stale: WiltedCloudSpendEntry) async {
        guard let oldID = stale.requestID, let newID = stale.restartPending,
              !launching.contains(newID) else { return }
        launching.insert(newID)
        defer { launching.remove(newID) }
        guard let old = await prepareEntry(oldID), old.restartPending == newID else { return }
        if old.discard == true || pendingDiscards.remove(newID) != nil {
            return await abandonRestart(old, newID: newID)
        }
        do {
            var held = try await host.rebind(old.episodeID, oldID, newID)
            // After a quit the ticket may already hold the new ID.
            if !held { held = try await host.rebind(old.episodeID, newID, newID) }
            if !held { return await abandonRestart(old, newID: newID) }
        } catch {
            return
        }
        await settle(oldID, run: lastRunInfo[oldID])
        forget(oldID)
        let reason = old.failure ?? "run-died"
        await admit(PendingStart(
            episodeID: old.episodeID, requestID: newID,
            reservedSeconds: reason == "longer-than-stated"
                ? WiltedCloudPreparePricing.maximumReservedAudioSeconds : old.prepareReservedSeconds,
            restartOf: oldID, restartReason: reason))
    }

    /// The ticket no longer wants this episode, or it was discarded.
    private func abandonRestart(_ old: WiltedCloudSpendEntry, newID: String) async {
        guard let oldID = old.requestID, let marked = await markDiscard(oldID) else { return }
        await clearRestart(oldID)
        await host.report(old.episodeID, newID, .discarded)
        await discardEntry(marked)
    }

    func clearRestart(_ oldID: String?) async {
        guard let oldID else { return }
        await mutateEntry(oldID) { $0.restartPending = nil }
    }
}

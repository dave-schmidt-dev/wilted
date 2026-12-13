import Foundation
import WiltedDomain
import WiltedLibrary

extension LibraryAppModel {
    /// Restores the scoped cloud projection from local disk. This path never contacts the cloud
    /// service, so verified audio remains available after a relaunch without connectivity.
    func restoreCloudLarderFromDisk() async {
        cloudState.livePreparationSettingsScope = nil
        guard let delivery = cloudState.delivery, let binding = cloudState.ownerBinding,
              let cache = cloudState.mediaCache, cloudState.isInjected else {
            clearCloudHostProjection()
            return
        }
        guard let context = await cloudHostContext() else {
            await holdCloudCacheAfterOwnerChange()
            clearCloudHostProjection()
            return
        }
        do {
            try await cache.bindOwner(ownerToken: binding.libraryOwnerToken,
                libraryScope: delivery.cacheScopeKey, held: false)
            guard await cloudHostContextIsCurrent(context) else { return }
            let catalog = try await delivery.cachedCatalog()
            guard catalog.scope == binding.scope,
                  await cloudHostContextIsCurrent(context) else { return }
            let intents = try await delivery.pendingIntents()
            guard await cloudHostContextIsCurrent(context) else { return }
            let receipts = try await delivery.cachedReceipts()
            guard receipts.scope == binding.scope,
                  await cloudHostContextIsCurrent(context) else { return }

            cloudState.catalog = catalog
            cloudState.replacePendingIntents(intents)
            cloudState.receipts = Dictionary(receipts.receipts.map { ($0.operationID, $0) },
                uniquingKeysWith: { first, latest in
                    first.serverSequence >= latest.serverSequence ? first : latest
                })
            applyCloudReceipts(receipts.receipts)
            cloudState.loadDownloadJobs(ownerToken: binding.libraryOwnerToken,
                scopeKey: delivery.cacheScopeKey)
            updateCloudDurations(catalog)
            rebuildRows()
            await refreshCloudMediaFromCache(context: context)
            guard await cloudHostContextIsCurrent(context) else { return }
            resumeCloudDownloadJobs()
        } catch {
            cloudState.notice = "Cloud episodes could not be restored. Try refreshing the Larder."
            rebuildRows()
        }
    }

    /// Refreshes cloud metadata and receipts only for the owner to which this phone was explicitly
    /// paired. A failed refresh retains the last catalog and every verified offline file.
    func refreshCloudLarder() async {
        guard !cloudState.refreshing else {
            cloudState.refreshQueued = true
            return
        }
        guard let delivery = cloudState.delivery, let binding = cloudState.ownerBinding,
              cloudState.isBound(to: binding.libraryOwnerToken, delivery: delivery),
              binding.scope == delivery.scope else { clearCloudHostProjection(); return }
        cloudState.livePreparationSettingsScope = nil
        cloudState.refreshing = true
        defer {
            cloudState.refreshing = false
            if cloudState.refreshQueued {
                cloudState.refreshQueued = false
                Task { @MainActor [weak self] in await self?.refreshCloudLarder() }
            }
        }
        if let verifiedOwner = await transport.verifiedOwnerToken(),
           verifiedOwner != binding.libraryOwnerToken {
            await holdCloudCacheAfterOwnerChange()
            clearCloudHostProjection()
            return
        }
        guard let context = await cloudHostContext(requireVerifiedOwner: true),
              cloudState.isBound(to: context.ownerToken, delivery: delivery),
              binding.scope == delivery.scope else { return }
        let noticeAtStart = cloudState.notice
        var observedLiveCatalog: CloudCatalogSnapshot?
        do {
            let prior = cloudState.catalog
            let updated = try await delivery.refreshCatalog()
            guard updated.scope == binding.scope,
                  await cloudHostContextIsCurrent(context, requireVerifiedOwner: true) else { return }
            cloudState.livePreparationSettingsScope = binding.scope
            cloudState.catalog = updated
            observedLiveCatalog = updated
            updateCloudDurations(updated)
            await applyCloudCatalogChanges(from: prior, to: updated, context: context)
            guard await liveCloudSettingsCatalogIsCurrent(
                updated, binding: binding, delivery: delivery, context: context
            ) else {
                cloudState.livePreparationSettingsScope = nil
                return
            }
            rebuildRows()
            await refreshCloudMediaFromCache(context: context)
            guard await liveCloudSettingsCatalogIsCurrent(
                updated, binding: binding, delivery: delivery, context: context
            ) else {
                cloudState.livePreparationSettingsScope = nil
                return
            }

            let intents = try await delivery.pendingIntents()
            guard await liveCloudSettingsCatalogIsCurrent(
                updated, binding: binding, delivery: delivery, context: context
            ) else {
                cloudState.livePreparationSettingsScope = nil
                return
            }
            cloudState.replacePendingIntents(intents)
            applyCloudReceipts(Array(cloudState.receipts.values))
            let delivered = try await delivery.deliverPendingIntents()
            guard await liveCloudSettingsCatalogIsCurrent(
                updated, binding: binding, delivery: delivery, context: context
            ) else {
                cloudState.livePreparationSettingsScope = nil
                return
            }
            applyCloudReceipts(delivered)
            let receipts = try await delivery.refreshReceipts()
            guard receipts.scope == binding.scope,
                  await liveCloudSettingsCatalogIsCurrent(
                    updated, binding: binding, delivery: delivery, context: context
                  ) else {
                cloudState.livePreparationSettingsScope = nil
                return
            }
            applyCloudReceipts(receipts.receipts)
            rebuildRows()
            cloudState.notice = nil
            resumeCloudDownloadJobs()
        } catch is CancellationError {
            if !(await liveCloudSettingsCatalogIsCurrent(
                observedLiveCatalog, binding: binding, delivery: delivery, context: context
            )) {
                cloudState.livePreparationSettingsScope = nil
            }
            return
        } catch {
            let catalogStillCurrent = await liveCloudSettingsCatalogIsCurrent(
                observedLiveCatalog, binding: binding, delivery: delivery, context: context
            )
            if !catalogStillCurrent {
                cloudState.livePreparationSettingsScope = nil
            }
            // Keep a more specific failure raised during this refresh, such as a failed media withdrawal.
            if cloudState.notice == nil || cloudState.notice == noticeAtStart {
                cloudState.notice = catalogStillCurrent
                    ? "Cloud status was refreshed, but episode action status may be out of date. Try refreshing again."
                    : "Cloud episodes could not be refreshed. Downloaded audio stays available offline."
            }
            rebuildRows()
        }
    }

    private func liveCloudSettingsCatalogIsCurrent(
        _ observedCatalog: CloudCatalogSnapshot?,
        binding: LibraryCloudOwnerBinding,
        delivery: CloudDelivery,
        context: LibraryMediaContext
    ) async -> Bool {
        guard let observedCatalog,
              observedCatalog.scope == binding.scope,
              binding.scope == delivery.scope,
              cloudState.livePreparationSettingsScope == binding.scope,
              cloudState.catalog == observedCatalog,
              cloudState.ownerBinding == binding,
              cloudState.isBound(to: binding.libraryOwnerToken, delivery: delivery),
              context.ownerToken == binding.libraryOwnerToken,
              !accountQuarantined else { return false }
        return await cloudHostContextIsCurrent(context, requireVerifiedOwner: true)
    }

    /// Admission for local cloud state compares the saved owner binding at every async boundary.
    /// An observed different CloudKit owner invalidates the old synthetic-scope cache and queue.
    func cloudHostContext(requireVerifiedOwner: Bool = false) async -> LibraryMediaContext? {
        guard let delivery = cloudState.delivery, let binding = cloudState.ownerBinding,
              cloudState.isBound(to: binding.libraryOwnerToken, delivery: delivery),
              !accountQuarantined else { return nil }
        guard let context = await mediaContext(), context.ownerToken == binding.libraryOwnerToken else { return nil }
        let verifiedOwner = await transport.verifiedOwnerToken()
        guard verifiedOwner == nil || verifiedOwner == binding.libraryOwnerToken,
              !requireVerifiedOwner || verifiedOwner == binding.libraryOwnerToken,
              await mediaContextIsCurrent(context) else { return nil }
        return context
    }

    func cloudHostContextIsCurrent(_ context: LibraryMediaContext,
                                   requireVerifiedOwner: Bool = false) async -> Bool {
        guard let delivery = cloudState.delivery,
              cloudState.isBound(to: context.ownerToken, delivery: delivery),
              context.ownerToken == cloudState.ownerBinding?.libraryOwnerToken,
              await mediaContextIsCurrent(context) else { return false }
        let verifiedOwner = await transport.verifiedOwnerToken()
        guard verifiedOwner == nil || verifiedOwner == context.ownerToken,
              !requireVerifiedOwner || verifiedOwner == context.ownerToken,
              await mediaContextIsCurrent(context) else { return false }
        return true
    }

    func clearCloudHostProjection() {
        let entries = Set(cloudState.catalog?.entries.map(\.entryID) ?? [])
            .union(cloudState.downloadJobs.keys)
        for entryID in Array(mediaRuns.keys) where cloudState.downloadJobs[entryID] != nil {
            let run = mediaRuns[entryID]
            run?.task?.cancel()
            mediaRuns[entryID] = nil
            media[entryID] = nil
        }
        cloudState.catalog = nil
        cloudState.livePreparationSettingsScope = nil
        cloudState.downloadJobs = [:]
        cloudState.replacePendingIntents([])
        cloudState.receipts = [:]
        cloudState.notice = nil
        for entryID in entries { media[entryID] = nil }
        rebuildRows()
    }

    private func holdCloudCacheAfterOwnerChange() async {
        guard let delivery = cloudState.delivery, let binding = cloudState.ownerBinding,
              let cache = cloudState.mediaCache else { return }
        let saved = await store.state()
        let verified = await transport.verifiedOwnerToken()
        guard saved.ownerToken != binding.libraryOwnerToken || saved.reviewHold || accountQuarantined
                || (verified != nil && verified != binding.libraryOwnerToken) else { return }
        try? await cache.bindOwner(ownerToken: saved.ownerToken,
            libraryScope: delivery.cacheScopeKey, held: true)
    }

    private func updateCloudDurations(_ catalog: CloudCatalogSnapshot) {
        for item in catalog.entries {
            if let duration = item.revision?.durationMilliseconds ?? item.durationMilliseconds, duration > 0 {
                entryDurations[item.entryID] = TimeInterval(duration) / 1_000
            }
        }
    }

    private func applyCloudCatalogChanges(from prior: CloudCatalogSnapshot?, to updated: CloudCatalogSnapshot,
                                          context: LibraryMediaContext) async {
        guard let prior, let cache = cloudState.mediaCache else { return }
        let latest = Dictionary(updated.entries.map { ($0.entryID, $0) }, uniquingKeysWith: { _, newer in newer })
        for old in prior.entries {
            guard await cloudHostContextIsCurrent(context, requireVerifiedOwner: true) else { return }
            let current = latest[old.entryID]
            guard LibraryCloudState.requiresPreparationWithdrawal(previous: old, current: current,
                                                                   resetRequired: updated.resetRequired) else { continue }
            let hadDownloadJob = cloudState.downloadJobs[old.entryID] != nil
            cancelCloudDownload(entryID: old.entryID, persistRemoval: false)
            if hadDownloadJob { persistCloudDownloadJobs() }
            withdrawQueuePlayback(old.entryID)
            media[old.entryID] = .notPrepared
            do { try await cache.revokePreparation(entryID: old.entryID) }
            catch { cloudState.notice = "A changed cloud episode could not withdraw its old audio safely." }
            guard await cloudHostContextIsCurrent(context, requireVerifiedOwner: true) else { return }
        }
    }

    func applyCloudReceipts(_ receipts: [CloudIntentReceipt]) {
        for receipt in receipts.sorted(by: { $0.serverSequence < $1.serverSequence }) {
            cloudState.receipts[receipt.operationID] = receipt
            guard let item = cloudState.managedItem(receipt.entryID), item.revisionID == receipt.revisionID else { continue }
            switch receipt.resultCode {
            case "revision_unavailable":
                cloudState.removePendingIntent(operationID: receipt.operationID)
                cloudState.decisionNotices[receipt.entryID] = "That prepared revision is no longer available. Refresh and try again."
            case "already_completed":
                cloudState.removePendingIntent(operationID: receipt.operationID)
                cloudState.decisionNotices[receipt.entryID] = nil
            case "queued":
                if let scope = cloudState.delivery?.scope,
                   let pending = try? CloudListenerIntent(scope: scope, operationID: receipt.operationID,
                    entryID: receipt.entryID, revisionID: receipt.revisionID, kind: receipt.kind,
                    expectedEpoch: receipt.expectedEpoch) {
                    cloudState.appendPendingIntent(pending)
                }
                cloudState.decisionNotices[receipt.entryID] = nil
            case "accepted", "already_visible":
                cloudState.removePendingIntent(operationID: receipt.operationID)
                cloudState.decisionNotices[receipt.entryID] = nil
            default:
                cloudState.removePendingIntent(operationID: receipt.operationID)
                cloudState.decisionNotices[receipt.entryID] = "The cloud decision was not applied. Refresh and try again."
            }
        }
    }

    private func refreshCloudMediaFromCache(context: LibraryMediaContext) async {
        guard await cloudHostContextIsCurrent(context), let cache = cloudState.mediaCache,
              cloudCatalogIsCurrent else { return }
        let inventory = await cache.cachedEntries()
        guard await cloudHostContextIsCurrent(context) else { return }
        for (entryID, candidate) in inventory {
            guard mediaRuns[entryID] == nil, let item = cloudItemForSupplementalEntry(entryID),
                  let proof = candidate.preparation?.offer,
                  Self.samePreparedIdentity(proof, item.mediaOffer ?? .notReady(entryID: entryID)),
                  await cloudCachedProofMatches(candidate, item: item),
                  await cache.verifies(candidate), await cloudHostContextIsCurrent(context) else { continue }
            media[entryID] = .onPhone
        }
        for entryID in Array(media.keys) where isCloudCatalogEntry(entryID) && media[entryID] == .onPhone
            && inventory[entryID] == nil && mediaRuns[entryID] == nil {
            media[entryID] = nil
        }
    }

    func isCloudCatalogEntry(_ entryID: ItemID) -> Bool {
        cloudCatalogIsCurrent && cloudState.managedItem(entryID) != nil
    }

    func startCloudDownload(entryID: ItemID) {
        Task { @MainActor [weak self] in await self?.persistAndStartCloudDownload(entryID: entryID) }
    }

    private func persistAndStartCloudDownload(entryID: ItemID) async {
        guard mediaRuns[entryID] == nil, media[entryID] != .onPhone,
              let item = cloudItemForSupplementalEntry(entryID), let revision = item.revisionID,
              let delivery = cloudState.delivery, let binding = cloudState.ownerBinding,
              let cache = cloudState.mediaCache,
              let context = await cloudHostContext(), context.ownerToken == binding.libraryOwnerToken,
              cloudItemForSupplementalEntry(entryID) == item else { return }
        let requestedAt = now()
        let job = LibraryCloudDownloadJob(entryID: entryID, revisionID: revision,
            scopeKey: delivery.cacheScopeKey, requestedAt: requestedAt)
        cloudState.downloadJobs[entryID] = job
        do { try cloudState.persistDownloadJobs(ownerToken: binding.libraryOwnerToken, scopeKey: delivery.cacheScopeKey) }
        catch {
            cloudState.downloadJobs[entryID] = nil
            media[entryID] = .failed("The download could not be saved. Try again.")
            return
        }
        media[entryID] = .downloading(bytes: 0, total: item.revision?.byteCount ?? 0, since: requestedAt)
        launchCloudDownload(job, item: item, delivery: delivery, binding: binding, cache: cache)
    }

    private func launchCloudDownload(_ job: LibraryCloudDownloadJob, item: CloudCatalogItem,
                                     delivery: CloudDelivery, binding: LibraryCloudOwnerBinding,
                                     cache: any LibraryMediaCache) {
        guard mediaRuns[job.entryID] == nil else { return }
        var run = LibraryMediaRun()
        let runID = run.id
        media[job.entryID] = .downloading(bytes: 0,
            total: item.revision?.byteCount ?? 0, since: job.requestedAt)
        run.task = Task { [weak self] in
            await self?.runCloudDownload(job, item: item, delivery: delivery, binding: binding,
                cache: cache, runID: runID)
        }
        mediaRuns[job.entryID] = run
    }

    private func runCloudDownload(_ job: LibraryCloudDownloadJob, item: CloudCatalogItem,
                                  delivery: CloudDelivery, binding: LibraryCloudOwnerBinding,
                                  cache: any LibraryMediaCache, runID: UUID) async {
        let entryID = job.entryID
        guard isCurrentCloudDownload(job, runID: runID) else {
            finishCloudDownload(job, runID: runID, state: nil)
            return
        }
        guard let context = await cloudHostContext(requireVerifiedOwner: true) else {
            let offlineOwnerStillMatches = await cloudHostContext() != nil
            finishCloudDownload(job, runID: runID, state: offlineOwnerStillMatches
                ? .failed("Cloud access is unavailable. Connect and retry.") : nil)
            return
        }
        guard
              context.ownerToken == binding.libraryOwnerToken,
              cloudItemForSupplementalEntry(entryID) == item, item.revisionID == job.revisionID else {
            finishCloudDownload(job, runID: runID, state: nil)
            return
        }
        do {
            let cached = try await delivery.download(entryID: entryID, revisionID: job.revisionID) { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrentCloudDownload(job, runID: runID) else { return }
                    self.media[entryID] = .downloading(bytes: progress.receivedBytes,
                        total: progress.totalBytes, since: job.requestedAt)
                }
            }
            guard isCurrentCloudDownload(job, runID: runID),
                  await cloudHostContextIsCurrent(context, requireVerifiedOwner: true),
                  cloudItemForSupplementalEntry(entryID) == item,
                  cloudDownloadedMediaMatches(cached, item: item, delivery: delivery) else {
                finishCloudDownload(job, runID: runID, state: .failed("The episode changed during download. Refresh and retry."))
                return
            }
            media[entryID] = .verifying
            guard let offer = item.mediaOffer else {
                finishCloudDownload(job, runID: runID,
                    state: .failed("The prepared episode could not be verified."))
                return
            }
            try await cache.bindOwner(ownerToken: binding.libraryOwnerToken,
                libraryScope: delivery.cacheScopeKey, held: false)
            guard isCurrentCloudDownload(job, runID: runID),
                  await cloudHostContextIsCurrent(context, requireVerifiedOwner: true),
                  cloudItemForSupplementalEntry(entryID) == item,
                  let admission = await cache.admission(entryID: entryID,
                    ownerToken: binding.libraryOwnerToken, libraryScope: delivery.cacheScopeKey,
                    transportGeneration: context.generation),
                  await cache.permits(admission, for: offer) else {
                finishCloudDownload(job, runID: runID, state: nil)
                return
            }
            let staging = cached.fileURL.deletingLastPathComponent()
                .appendingPathComponent(".host-\(UUID().uuidString).\(FileMediaCache.fileExtension(for: offer.mediaType))")
            try await Task.detached(priority: .utility) {
                try FileManager.default.copyItem(at: cached.fileURL, to: staging)
            }.value
            defer { try? FileManager.default.removeItem(at: staging) }
            guard isCurrentCloudDownload(job, runID: runID),
                  await cloudHostContextIsCurrent(context, requireVerifiedOwner: true),
                  cloudItemForSupplementalEntry(entryID) == item else {
                finishCloudDownload(job, runID: runID, state: nil)
                return
            }
            _ = try await cache.adopt(verifiedFile: staging, for: offer, admission: admission)
            guard isCurrentCloudDownload(job, runID: runID),
                  await cloudHostContextIsCurrent(context, requireVerifiedOwner: true),
                  cloudItemForSupplementalEntry(entryID) == item else {
                finishCloudDownload(job, runID: runID, state: nil)
                return
            }
            finishCloudDownload(job, runID: runID, state: .onPhone)
        } catch is CancellationError {
            finishCloudDownload(job, runID: runID, state: nil)
        } catch {
            finishCloudDownload(job, runID: runID,
                state: .failed("The download did not finish. Tap Retry when you are ready."))
        }
    }

    private func cloudDownloadedMediaMatches(_ cached: CloudCachedMedia, item: CloudCatalogItem,
                                             delivery: CloudDelivery) -> Bool {
        guard let expected = item.revision else { return false }
        return cached.scope == delivery.scope && cached.entryID == item.entryID
            && cached.revisionID == expected.revisionID && cached.sha256 == expected.sha256
            && cached.manifestSHA256 == expected.manifestSHA256 && cached.byteCount == expected.byteCount
            && cached.mediaType == expected.mediaType && cached.durationMilliseconds == expected.durationMilliseconds
            && cached.generation == expected.generation && cached.etag == expected.etag
            && cached.intentID == expected.intentID && cached.policyDigest == expected.policyDigest
            && cached.preparedAtMilliseconds == expected.preparedAtMilliseconds
    }

    private func isCurrentCloudDownload(_ job: LibraryCloudDownloadJob, runID: UUID) -> Bool {
        guard mediaRuns[job.entryID]?.id == runID,
              cloudState.downloadJobs[job.entryID] == job,
              cloudCatalogIsCurrent,
              cloudState.delivery?.cacheScopeKey == job.scopeKey,
              cloudItemForSupplementalEntry(job.entryID)?.revisionID == job.revisionID else { return false }
        return true
    }

    private func finishCloudDownload(_ job: LibraryCloudDownloadJob, runID: UUID,
                                     state: LibraryMediaState?) {
        guard mediaRuns[job.entryID]?.id == runID else { return }
        mediaRuns[job.entryID] = nil
        media[job.entryID] = state
        if state == .onPhone {
            cloudState.downloadJobs[job.entryID] = nil
            persistCloudDownloadJobs()
        }
        rebuildRows()
    }

    func cancelCloudDownload(entryID: ItemID, persistRemoval: Bool = true) {
        guard let job = cloudState.downloadJobs[entryID],
              let binding = cloudState.ownerBinding, let delivery = cloudState.delivery else { return }
        if persistRemoval {
            cloudState.downloadJobs[entryID] = nil
            do { try cloudState.persistDownloadJobs(ownerToken: binding.libraryOwnerToken,
                scopeKey: delivery.cacheScopeKey) }
            catch {
                cloudState.downloadJobs[entryID] = job
                cloudState.notice = "The download could not be cancelled safely. Try again."
                return
            }
        } else {
            cloudState.downloadJobs[entryID] = nil
        }
        if let run = mediaRuns.removeValue(forKey: entryID) { run.task?.cancel() }
        media[entryID] = nil
        rebuildRows()
    }

    private func persistCloudDownloadJobs() {
        guard let binding = cloudState.ownerBinding, let delivery = cloudState.delivery else { return }
        do { try cloudState.persistDownloadJobs(ownerToken: binding.libraryOwnerToken,
            scopeKey: delivery.cacheScopeKey) }
        catch { cloudState.notice = "The downloaded episode could not be saved for relaunch." }
    }

    private func resumeCloudDownloadJobs() {
        guard cloudCatalogIsCurrent, let delivery = cloudState.delivery,
              let binding = cloudState.ownerBinding, let cache = cloudState.mediaCache else { return }
        for job in Array(cloudState.downloadJobs.values) where mediaRuns[job.entryID] == nil {
            if media[job.entryID] == .onPhone {
                cloudState.downloadJobs[job.entryID] = nil
                continue
            }
            guard job.scopeKey == delivery.cacheScopeKey,
                  let item = cloudItemForSupplementalEntry(job.entryID), item.revisionID == job.revisionID else {
                cloudState.downloadJobs[job.entryID] = nil
                continue
            }
            launchCloudDownload(job, item: item, delivery: delivery, binding: binding, cache: cache)
        }
        persistCloudDownloadJobs()
    }

    func canRequestAudio(for entryID: ItemID) -> Bool {
        isCloudSupplementalEntry(entryID) || canRequestAudio
    }
}

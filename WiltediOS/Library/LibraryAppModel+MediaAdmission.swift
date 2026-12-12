import Foundation
import WiltedDomain
import WiltedLibrary

/// The durable mirror identity that owns one cache or playback operation.
struct LibraryMediaContext: Equatable {
    let storeIdentity: ObjectIdentifier
    let ownerToken: String
    let generation: UInt64
}

extension LibraryAppModel {
    static var mediaLibraryScope: String { LibraryEnvironment.containerIdentifier + "/" + LibraryEnvironment.zoneName }

    func mediaContext(live: Bool = false) async -> LibraryMediaContext? {
        let identity = playbackStoreIdentity
        let generation = await transport.operationGeneration()
        let saved = await mediaStoreState()
        guard let owner = saved.ownerToken, !owner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !saved.reviewHold, !accountQuarantined, playbackStoreIdentity == identity else { return nil }
        let context = LibraryMediaContext(storeIdentity: identity, ownerToken: owner, generation: generation)
        return await mediaContextIsCurrent(context, live: live) ? context : nil
    }

    func mediaContextIsCurrent(_ context: LibraryMediaContext, entryID: ItemID? = nil, live: Bool = false) async -> Bool {
        let generation = await transport.operationGeneration()
        let saved = await mediaStoreState()
        let owner = live ? await transport.verifiedOwnerToken() : context.ownerToken
        let finalGeneration = await transport.operationGeneration()
        guard !Task.isCancelled, playbackStoreIdentity == context.storeIdentity,
              generation == context.generation, finalGeneration == context.generation,
              saved.ownerToken == context.ownerToken, owner == context.ownerToken,
              !saved.reviewHold, !accountQuarantined else { return false }
        let final = await mediaStoreState()
        guard playbackStoreIdentity == context.storeIdentity, final.ownerToken == context.ownerToken,
              !final.reviewHold, !accountQuarantined else { return false }
        if let entryID {
            return final.content.entries[entryID] != nil && final.content.entries[entryID] == decisionContent.entries[entryID]
                && final.content.queue.contains { $0.entryID == entryID }
                && queued.contains { $0.id == entryID } && !mediaRevocations.contains(entryID)
        }
        return true
    }

    /// Bind before inventory. An unknown or held mirror cannot promote retained files.
    func bindMediaOwner() async -> LibraryMediaContext? {
        let identity = playbackStoreIdentity
        let saved = await mediaStoreState()
        do {
            try await mediaCache.bindOwner(ownerToken: saved.ownerToken, libraryScope: Self.mediaLibraryScope,
                                          held: saved.reviewHold || accountQuarantined || saved.ownerToken == nil)
        } catch {
            media = media.filter { $0.value != .onPhone }
            mediaAdmissionFailed("The audio cache could not bind to the saved account.")
            return nil
        }
        guard playbackStoreIdentity == identity else { return nil }
        return await mediaContext()
    }

    func cachedProofMatches(_ cached: CachedMedia, entryID: ItemID, context: LibraryMediaContext) -> Bool {
        guard let proof = cached.preparation else { return false }
        let offer = proof.offer
        return proof.ownerToken == context.ownerToken && proof.libraryScope == Self.mediaLibraryScope
            && offer.entryID == entryID && offer.isPrepared && offer.revisionID == cached.revisionID
            && offer.contentHash == cached.contentHash && offer.byteCount == cached.byteCount
            && cached.url.pathExtension == FileMediaCache.fileExtension(for: offer.mediaType)
    }

    /// The cloud cache has its own owner and scope ledger, separate from the Mac's CloudKit cache.
    func cloudCachedProofMatches(_ cached: CachedMedia, item: CloudCatalogItem) async -> Bool {
        guard let binding = cloudState.ownerBinding, let delivery = cloudState.delivery,
              let cache = cloudState.mediaCache, let offer = item.mediaOffer,
              cloudCatalogIsCurrent, item.state == .ready, !item.isTombstone,
              let proof = cached.preparation, proof.ownerToken == binding.libraryOwnerToken,
              proof.libraryScope == delivery.cacheScopeKey,
              Self.samePreparedIdentity(proof.offer, offer), proof.offer.entryID == item.entryID,
              proof.offer.revisionID == cached.revisionID,
              cached.byteCount == offer.byteCount,
              cached.url.pathExtension == FileMediaCache.fileExtension(for: offer.mediaType),
              let admission = await cache.admission(entryID: item.entryID,
                ownerToken: binding.libraryOwnerToken, libraryScope: delivery.cacheScopeKey,
                transportGeneration: await transport.operationGeneration()),
              admission.ownerEpoch == proof.ownerEpoch,
              admission.entryRevocationEpoch == proof.entryRevocationEpoch else { return false }
        return await cache.permits(admission, for: offer)
    }

    /// Uses cloud-certified bytes only for cloud-only rows; a same-ID Mac row keeps the Mac cache.
    func mediaCache(for entryID: ItemID) -> any LibraryMediaCache {
        if isCloudSupplementalEntry(entryID), let cache = cloudState.mediaCache { return cache }
        return mediaCache
    }

    /// One playback walk includes the selected source cache while preserving Mac media on ID collisions.
    func cachedMediaEntries() async -> [ItemID: CachedMedia] {
        var entries = await mediaCache.cachedEntries()
        guard cloudCatalogIsCurrent, let cache = cloudState.mediaCache else { return entries }
        for (entryID, cached) in await cache.cachedEntries()
            where isCloudSupplementalEntry(entryID) && entries[entryID] == nil {
            entries[entryID] = cached
        }
        return entries
    }

    /// One final local boundary for row starts, Continue and retained system playback.
    /// Exact owner-bound preparation remains usable offline until a semantic withdrawal is observed.
    ///
    /// `walked` is a cache inventory the same action already read, so it is not walked again. Passing
    /// only an earlier result (`[entryID: cached]`) re-admits that exact file after an await: every
    /// fence below still runs, and the cache's memo spares a second hash of unchanged bytes.
    func verifiedCachedMedia(_ entryID: ItemID, token: UInt64, walked: [ItemID: CachedMedia]? = nil) async -> CachedMedia? {
        LibraryPlaybackTrace.shared.record(.admissionBegan, token: token)
        defer { LibraryPlaybackTrace.shared.record(.admissionSettled, token: token) }
        if isCloudSupplementalEntry(entryID) {
            return await verifiedCloudCachedMedia(entryID, token: token, walked: walked)
        }
        guard let context = await mediaContext() else { return nil }
        let identity = context.storeIdentity
        guard let entry = decisionContent.entries[entryID] else { return nil }
        func current() -> Bool {
            commandState.token == token && !accountQuarantined && playbackStoreIdentity == identity
                && decisionContent.entries[entryID] == entry
                && queued.contains { $0.id == entryID } && media[entryID] == .onPhone
        }
        let generation = await transport.operationGeneration()
        guard current() else { return nil }
        let found: CachedMedia?
        if let walked { found = walked[entryID] } else { found = await mediaCache.cachedEntries()[entryID] }
        guard current(), let cached = found, cachedProofMatches(cached, entryID: entryID, context: context),
              let identityBefore = cached.fileIdentity(),
              await mediaContextIsCurrent(context, entryID: entryID) else { return nil }
        guard await mediaCache.verifies(cached), current() else { return nil }
        let currentGeneration = await transport.operationGeneration()
        guard await mediaContextIsCurrent(context, entryID: entryID), current(),
              currentGeneration == generation, cached.fileIdentity() == identityBefore,
              cachedProofMatches(cached, entryID: entryID, context: context) else { return nil }
        return cached
    }

    private func verifiedCloudCachedMedia(
        _ entryID: ItemID, token: UInt64, walked: [ItemID: CachedMedia]?
    ) async -> CachedMedia? {
        guard let context = await cloudHostContext(), let binding = cloudState.ownerBinding,
              let delivery = cloudState.delivery, let cache = cloudState.mediaCache,
              context.ownerToken == binding.libraryOwnerToken,
              let item = cloudItemForSupplementalEntry(entryID), let offer = item.mediaOffer else { return nil }
        let generation = context.generation
        func current() -> Bool {
            commandState.token == token && !accountQuarantined && cloudCatalogIsCurrent
                && cloudState.delivery?.scope == delivery.scope
                && cloudState.ownerBinding == binding
                && cloudItemForSupplementalEntry(entryID) == item
                && queued.contains { $0.id == entryID } && media[entryID] == .onPhone
        }
        guard current(), await cloudHostContextIsCurrent(context) else { return nil }
        let found: CachedMedia?
        if let walked { found = walked[entryID] }
        else { found = await cache.cachedEntries()[entryID] }
        guard current(), let cached = found, await cloudCachedProofMatches(cached, item: item),
              let identity = cached.fileIdentity(), await cache.verifies(cached), current(),
              await cloudHostContextIsCurrent(context),
              await transport.operationGeneration() == generation,
              cached.fileIdentity() == identity,
              Self.samePreparedIdentity(cached.preparation?.offer ?? .notReady(entryID: entryID), offer) else {
            return nil
        }
        return cached
    }

    /// Inventory permission checks ledger epochs without hashing every cached episode.
    func cachedPreparationIsCurrent(_ cached: CachedMedia, entryID: ItemID, context: LibraryMediaContext) async -> Bool {
        guard cachedProofMatches(cached, entryID: entryID, context: context), let proof = cached.preparation,
              let admission = await mediaCache.admission(entryID: entryID, ownerToken: context.ownerToken,
                libraryScope: Self.mediaLibraryScope, transportGeneration: context.generation),
              admission.ownerEpoch == proof.ownerEpoch,
              admission.entryRevocationEpoch == proof.entryRevocationEpoch else { return false }
        return await mediaCache.permits(admission, for: proof.offer)
    }

    /// Only observed semantic negatives revoke; absence and failed reads preserve offline proof.
    func applyMediaOffers(_ offers: [LibraryMediaOffer], context: LibraryMediaContext) async -> Bool {
        guard await mediaContextIsCurrent(context, live: true) else { return false }
        let cached = await mediaCache.cachedEntries()
        guard await mediaContextIsCurrent(context, live: true) else { return false }
        for offer in offers {
            let prior = cached[offer.entryID]?.preparation?.offer
            let changed = prior.map { offer.isPrepared && !Self.samePreparedIdentity($0, offer) } ?? false
            if offer.state == .notReady || changed {
                guard await revokeMediaPreparation(offer.entryID, context: context) else { return false }
            }
        }
        await discardStalePartials(for: offers)
        return await mediaContextIsCurrent(context, live: true)
    }

    static func samePreparedIdentity(_ first: LibraryMediaOffer, _ second: LibraryMediaOffer) -> Bool {
        first.entryID == second.entryID && first.revisionID == second.revisionID
            && first.contentHash == second.contentHash && first.byteCount == second.byteCount
            && first.mediaType == second.mediaType && first.preparation == second.preparation
    }

    func revokeMediaPreparation(_ entryID: ItemID, context: LibraryMediaContext) async -> Bool {
        guard await mediaContextIsCurrent(context, live: true) else { return false }
        mediaRevocations.insert(entryID)
        cancelMediaRequest(entryID: entryID)
        let cached = await mediaCache.cachedEntries()[entryID]
        guard await mediaContextIsCurrent(context, live: true) else { return false }
        if let revisionID = cached?.revisionID {
            await preserveNotebookExcerptEvidence(entryID: entryID, revisionID: revisionID)
            guard await mediaContextIsCurrent(context, live: true) else { return false }
        }
        cancelTranscript(entryID: entryID)
        unacknowledgedMedia[entryID] = nil
        transcripts[entryID] = nil
        media[entryID] = .notPrepared
        if handoffState.player?.item?.entryID == entryID {
            handoffState.player?.invalidateLoadedItem(reason: .mediaRevoked)
        }
        do { try await mediaCache.revokePreparation(entryID: entryID) }
        catch { mediaAdmissionFailed("The audio preparation withdrawal could not be saved."); return false }
        guard await mediaContextIsCurrent(context, live: true) else { return false }
        mediaRevocations.remove(entryID)
        return true
    }

    /// Playback withdrawal is independent of durable certificate revocation.
    /// Run IDs fence late downloads/transcripts; the command token fences a
    /// retained cache lookup even after rapid Remove/Undo of the same entry.
    func withdrawQueuePlayback(_ entryID: ItemID) {
        cancelMediaRequest(entryID: entryID)
        cancelTranscript(entryID: entryID)
        unacknowledgedMedia[entryID] = nil
        if commandState.pending?.entryID == entryID { _ = beginExternalStart() }
        if let player = handoffState.player, player.item?.entryID == entryID {
            player.refreshPosition()
            // Capture the real position before unloading publishes zero. The
            // local record remains durable even if its cache lookup is held.
            let stoppedAt = now()
            handoffState.lastPosition = player.position
            handoffState.lastPositionAt = stoppedAt
            handoffState.lastItemEntry = entryID
            handoffState.unpublished[entryID] = (player.position, stoppedAt)
            saveLoadedPositionLocally(player.position)
            journal?.note("stop reason=withdraw trigger=queue-removed entry=\(entryID.rawValue) position=\(String(format: "%.1f", player.position))")
            player.invalidateLoadedItem(reason: .queueRemoved)
        }
        media[entryID] = nil
    }

    func revokeRemovedQueueMedia(
        previous: Set<ItemID>, current: Set<ItemID>, content: LibrarySnapshot,
        context: LibraryMediaContext
    ) async -> Bool {
        // Membership withdrawal cannot wait behind an inventory lookup: a
        // held download/start must not stall publication of its own removal.
        let departed = previous.subtracting(current)
        let dismissed = Set(content.entries.values.filter { $0.removal == .dismissed }.map(\.id))
        let newlyDismissed = dismissed.filter { decisionContent.entries[$0]?.removal != .dismissed }
        let immediate = departed.union(dismissed.intersection(previous.union(current))).union(newlyDismissed)
        for entryID in immediate {
            if dismissed.contains(entryID), let transcript = transcripts[entryID] {
                await preserveNotebookExcerptEvidence(entryID: entryID, revisionID: transcript.revisionID)
            }
            withdrawQueuePlayback(entryID)
        }
        guard await mediaContextIsCurrent(context, live: true) else { return false }
        guard !dismissed.isEmpty else { return true }
        let cached = await mediaCache.cachedEntries()
        guard await mediaContextIsCurrent(context, live: true) else { return false }
        // An unchanged lifetime dismissal with no certificate has nothing left
        // to revoke. A cached certificate is still withdrawn even off queue.
        let relevant = dismissed.intersection(immediate.union(cached.keys))
        for entryID in relevant {
            if !immediate.contains(entryID) { withdrawQueuePlayback(entryID) }
            guard await revokeMediaPreparation(entryID, context: context) else { return false }
        }
        return true
    }
}

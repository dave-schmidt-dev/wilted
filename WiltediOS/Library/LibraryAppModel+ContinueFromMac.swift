import Foundation
import WiltedDomain
import WiltedLibrary

/// A request keeps its original target through an async transfer. A newer
/// checkpoint for that same revision may improve the resume position.
struct LibraryContinuationRequest {
    let token: UInt64
    let offer: LibraryContinuation
    let store: ObjectIdentifier
    let transportCount: Int

    func matches(_ plan: LibraryContinuation?) -> Bool {
        plan?.entryID == offer.entryID && plan?.source.record.revision == offer.source.record.revision
    }
}

extension LibraryAppModel {
    func resetListeningChoice() {
        handoffState.supersededOffer = nil
        preferredPhoneEntry = nil
        withdrawContinuation()
    }

    func choosePhoneEntry(_ id: ItemID) {
        preferredPhoneEntry = id
        if let offer = continuation ?? continuationRequest?.offer {
            handoffState.supersededOffer = offer.source
            withdrawContinuation()
        }
    }

    func withdrawContinuation(reason: String? = nil) {
        if let request = continuationRequest, commandState.token == request.token { commandState.token &+= 1 }
        continuationRequest = nil
        if reason == nil { continuation = nil }
        handoffMessage = reason
    }

    private func isCurrent(_ request: LibraryContinuationRequest) -> Bool {
        !Task.isCancelled && !accountQuarantined && playbackStoreIdentity == request.store
            && commandState.token == request.token && continuationRequest?.token == request.token
            && handoffState.player?.transportCount == request.transportCount
            && !mediaRevocations.contains(request.offer.entryID)
    }

    // MARK: - Continue from Mac

    /// Recomputes the banner from fresh device records. Runs on every sync, so it covers app
    /// activation, pull to refresh and silent pushes.
    func updateContinuation(from records: LibraryDeviceRecords) async {
        // Keep Local's existing rebind behavior when cloud delivery is off. With cloud enabled,
        // only actual Local entries may be rebound; a cloud-only pause must keep its stored revision.
        let identity = playbackStoreIdentity
        let command = commandState.token
        let pending = handoffState.unpublished.filter { entryID, _ in
            cloudState.delivery == nil || decisionContent.entries[entryID] != nil
        }
        await republishUnpublishedPositions()
        for (entryID, saved) in pending { await rememberOwnPosition(entryID, position: saved.position) }
        guard !accountQuarantined, identity == playbackStoreIdentity, command == commandState.token else { return }
        if let own = records.nowPlaying.first(where: { $0.record.deviceID == deviceID }),
           let offset = HandoffResolver.clockOffset(of: own) { handoffState.clockOffset = offset }
        if handoffState.player?.isPlaying == true { continuation = nil; return }
        let inventory = await continuationInventory()
        var plan = LibraryContinuationPlanner.plan(
            records: records, deviceID: deviceID, cachedRevisions: inventory.revisions, durations: entryDurations,
            now: now(), clockOffset: handoffState.clockOffset,
            entries: Array(decisionContent.entries.values), mediaOffers: inventory.offers)
        if case let .needsAudio(entryID, revision, source) = plan, handoffState.refusedRevisions[entryID] == revision {
            plan = .refused(entryID: entryID, reason: Self.offerMismatchReason, source: source)
        }
        guard !accountQuarantined, identity == playbackStoreIdentity, command == commandState.token else { return }
        if handoffState.player?.isPlaying == true { continuation = nil; return }
        if let prior = handoffState.supersededOffer, let candidate = plan,
           !HandoffResolver.supersedes(candidate.source, over: prior) { plan = nil }
        if let request = continuationRequest, !request.matches(plan) {
            withdrawContinuation(reason: "Playback changed on the other device. Check the latest position.")
        }
        continuation = plan
    }

    static let offerMismatchReason = "The Mac has a different version of this episode ready than the one it is playing."

    /// The title shown for a continuation.
    func continuationTitle(_ entryID: ItemID) -> String {
        decisionContent.entries[entryID]?.title ?? "Episode"
    }

    /// Continues what the Mac plays. Always re-reads the records so the position is current.
    /// When the audio is not on the phone it requests it first, refusing a revision that does
    /// not match what the Mac plays; the transfer shows on the episode's row.
    func continueFromMac() async {
        guard let player = handoffState.player, let offer = continuation, continuationRequest == nil,
              !accountQuarantined else { return }
        let token = beginExternalStart()
        let request = LibraryContinuationRequest(token: token, offer: offer,
            store: playbackStoreIdentity, transportCount: player.transportCount)
        continuationRequest = request
        handoffMessage = nil
        defer {
            if continuationRequest?.token == token { continuationRequest = nil }
        }
        guard var planned = await freshPlan(request), isCurrent(request) else { return }
        if case let .needsAudio(entryID, revision, source) = planned.plan {
            guard case .needsAudio = offer else {
                handoffMessage = "This audio is no longer on the phone. Request it to continue."
                return
            }
            guard await fetchAudio(entryID, revision: revision, source: source, request: request),
                  isCurrent(request), let replanned = await freshPlan(request), isCurrent(request) else { return }
            planned = replanned
        }
        let plan = planned.plan
        switch plan {
        case let .ready(entryID, position, rate, _, _, source):
            // The record fetch in the plan supplies this position and rate, so it stays first. The
            // plan's own cache walk then serves the verification and the resume check.
            guard let cached = await verifiedCachedMedia(entryID, token: token, walked: planned.walked) else {
                if isCurrent(request) { handoffMessage = "Couldn’t verify the downloaded audio. Check the episode and try again." }
                return
            }
            let inventory = await continuationInventory(walked: planned.walked)
            guard isCurrent(request) else { return }
            let target = HandoffResolver.resumeTarget(observed: [source], localDeviceID: deviceID,
                entries: Array(decisionContent.entries.values), localRevision: { inventory.revisions[$0] },
                mediaOffer: { inventory.offers[$0] }, now: now(), clockOffset: handoffState.clockOffset,
                durationSeconds: { self.entryDurations[$0] })
            guard case let .resume(resume) = target, resume.entryID == entryID,
                  resume.revision == cached.revisionID else { handoffMessage = Self.offerMismatchReason; return }
            // Re-admit the file verified above: every fence runs again, with no walk or second hash.
            guard let final = await verifiedCachedMedia(entryID, token: token, walked: [entryID: cached]),
                  final == cached else { return }
            let entry = decisionContent.entries[logicalEntryID(entryID)]
            let item = LibraryPlayer.Item(
                entryID: entryID, title: entry?.title ?? "Episode",
                showTitle: entry.map {
                    $0.kind == .audiobook
                        ? LibraryRowBuilder.showTitle($0, sources: decisionContent.sources)
                        : decisionContent.sources[$0.sourceID]?.title ?? ""
                } ?? "",
                showID: entry?.kind == .podcastEpisode ? entry?.sourceID : nil,
                fileURL: cached.url, artworkURL: LibraryRowBuilder.artworkURL(entry?.artworkRef),
                chapters: entry.map(LibraryRowBuilder.chapters) ?? [],
                podcastChapters: decisionContent.entries[entryID].map {
                    LibraryRowBuilder.podcastChapters($0, revisionID: cached.revisionID)
                } ?? [],
                feedbackRevisionID: entry?.kind == .podcastEpisode ? cached.revisionID : nil,
                cachedRevisionID: cached.revisionID)
            let forwardSequence = manualForwardSuffix(from: entryID)
            guard isCurrent(request), request.matches(continuation) else { return }
            continuationRequest = nil
            handoffState.supersededOffer = source
            preferredPhoneEntry = nil
            continuation = nil
            // Loading applies phone defaults; the winning Mac rate belongs to this continuation.
            journal?.note("start-request kind=continue-from-mac entry=\(entryID.rawValue)")
            player.pendingPositionSource = (entryID, "other-device")
            if player.start(item, at: position, autoplay: false, startingRate: rate) {
                if player.playAdmitted() { handoffState.forwardSequenceIDs = forwardSequence }
            }
        case let .refused(_, reason, _):
            handoffMessage = reason
            continuation = plan
        case .needsAudio:
            handoffMessage = "Audio unavailable. Check the episode and try again."
        }
    }

    /// The plan from freshly fetched device records, with the cache walk it was planned against.
    private func freshPlan(_ request: LibraryContinuationRequest) async -> (plan: LibraryContinuation, walked: [ItemID: CachedMedia])? {
        guard let records = try? await transport.fetchDeviceRecords() else {
            guard isCurrent(request) else { return nil }
            handoffMessage = throttleNotice ?? "Could not read the Mac's playback. Check your connection."
            return nil
        }
        let walked = await cachedMediaEntries()
        let inventory = await continuationInventory(walked: walked)
        guard isCurrent(request) else { return nil }
        let plan = LibraryContinuationPlanner.plan(
            records: records, deviceID: deviceID, cachedRevisions: inventory.revisions, durations: entryDurations,
            now: now(), clockOffset: handoffState.clockOffset,
            entries: Array(decisionContent.entries.values), mediaOffers: inventory.offers)
        guard let plan, request.matches(plan) else {
            continuation = plan
            handoffMessage = "The offered position changed. Check the latest playback before continuing."
            return nil
        }
        continuation = plan
        return (plan, walked)
    }

    /// Requests the audio and waits for it. Returns false when it did not arrive on the phone or
    /// the Mac offers a different revision than the one being continued.
    private func fetchAudio(_ entryID: ItemID, revision: RevisionID, source: ObservedPlayback,
                            request: LibraryContinuationRequest) async -> Bool {
        let fetched = try? await transport.mediaOffers()
        guard isCurrent(request) else { return false }
        if let offers = fetched,
           let offer = offers.first(where: { $0.entryID == entryID }), offer.isPrepared,
           let offered = offer.revisionID, offered != revision {
            handoffState.refusedRevisions[entryID] = revision
            continuation = .refused(entryID: entryID, reason: Self.offerMismatchReason, source: source)
            handoffMessage = Self.offerMismatchReason
            return false
        }
        guard deviceLinked else {
            // The offer already explains linking and will update on reconnection.
            return false
        }
        startMediaRequest(entryID: entryID)
        await waitForMedia(entryID: entryID)
        guard isCurrent(request) else { return false }
        let media = mediaState(for: entryID)
        guard media == .onPhone else {
            if media == .available { handoffMessage = "Download canceled. You can try again." }
            return false
        }
        return true
    }
}

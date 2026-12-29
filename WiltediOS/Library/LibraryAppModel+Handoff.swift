import Combine
import Foundation
import OSLog
import WiltedDomain
import WiltedLibrary

private let handoffLog = Logger(subsystem: "com.zerodelta.wilted", category: "LibraryHandoff")

/// Waits the phone's sync tick uses. Injected so tests drive the cadence without real time.
struct LibraryHandoffTiming: Sendable {
    /// The tick interval (`SyncCadence.phoneObserveInterval`, 30 s): the gap between rounds that look at
    /// the other devices and publish the playing checkpoint. Peers treat a device as dead after
    /// `SyncCadence.staleAfter`, so a Mac takeover pauses the phone within about 30 s.
    var observeInterval: TimeInterval = SyncCadence.phoneObserveInterval
    /// Waits `observeInterval` between rounds.
    var sleep: @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    /// The coordinator's settle wait; the phone no longer makes a confirming fetch after a takeover, the next round decides.
    var settleSleep: @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    /// The longest a manual start waits for the episode's fresh records (`freshenStartRecords`).
    var startRecordsWait: Duration = .seconds(2)
    /// A resume of the loaded, paused episode reads its records fresh only when the phone set that
    /// paused position at least this long ago: another device cannot have taken the episode over
    /// and played it on in less, and a quick pause and play stays instant.
    var resumeReadAfterPause: TimeInterval = SyncCadence.tickInterval
    /// The longest such a resume waits for the records (`resumePositionFromOtherDevice`).
    var resumeRecordsWait: Duration = .seconds(1)
}

/// Mutable handoff bookkeeping. A class so the model's extension can keep state without stored
/// properties of its own; everything here is touched only on the main actor.
@MainActor
final class LibraryHandoffState {
    var player: LibraryPlayer?
    /// Spoken interruptions for the attached player; live outside tests, injected by them.
    var interruptions: LibraryInterruptionController?
    var subscriptions = Set<AnyCancellable>()
    /// The last queued player-change task; each new one waits for it, so coordinator calls stay in order.
    var chain: Task<Void, Never>?
    var syncQueued = false
    /// True between a successful takeover and the next pause, stop or relinquish.
    var reportedPlaying = false
    var reportedEntry: ItemID?
    /// The entry the coordinator's session belongs to; only a successful takeover sets it. Whether
    /// the session still exists is the coordinator's `epoch`, not this.
    var sessionEntry: ItemID?
    /// The entry the player held at the previous sync, so a change of item is not read as a seek.
    var lastItemEntry: ItemID?
    var lastPosition: Double = 0
    var lastPositionAt: Date?
    /// When a takeover last failed; nil after a success. Failed attempts repeat at the observe interval.
    var lastTakeoverFailure: Date?
    /// This phone's own last position per entry (progress records), so Play resumes where the phone
    /// left off when nothing newer came from another device. Refreshed from every device-record fetch.
    var ownPositions: [ItemID: ObservedPlayback] = [:] {
        didSet { persistOwnPositions() }
    }
    /// Persists `ownPositions` so a launch with no network still resumes where the phone left off.
    var ownPositionStore = LibraryOwnPositionStore(url: nil)
    /// The other devices' newest records as last fetched, persisted for a cold offline start.
    var savedCheckpoints: [ItemID: ObservedPlayback] = [:] {
        didSet { persistOwnPositions() }
    }

    func persistOwnPositions() {
        ownPositionStore.save(.init(positions: ownPositions, unpublished: unpublished, checkpoints: savedCheckpoints))
    }
    /// Positions this phone saved but could not publish (offline, a failed write), by entry. The
    /// Mac adopts the phone's position only from a published record, so each is republished on the
    /// next sync, and meanwhile stays this phone's own position for Play.
    var unpublished: [ItemID: (position: Double, savedAt: Date)] = [:] {
        didSet { persistOwnPositions() }
    }
    /// Server clock minus this phone's clock, learned from this device's own record.
    var clockOffset: TimeInterval = 0
    /// The playing position last written to the phone's own store, so the next write waits for
    /// `LibraryAppModel.localSaveInterval` of listening.
    /// nil after the loaded item changes: the first position of an episode is the baseline, not a save.
    var lastLocalSave: Double?
    /// A newer save supersedes only an older save for the same episode.
    var localSaveTokens: [ItemID: UInt64] = [:]
    /// A local choice outranks this observation, even if a sync repeats it
    /// before the phone's own playback checkpoint has been published.
    var supersededOffer: ObservedPlayback?
    var refusedRevisions: [ItemID: RevisionID] = [:]
    /// Completed observations; lets tests wait for a cycle.
    var observeCycles = 0
    /// Stable forward sequence captured at manual start to prevent autoContinue from wrapping backwards.
    var forwardSequenceIDs: [ItemID] = []
}

/// Lets the transport gate, built before the model exists, report to it afterwards.
@MainActor
final class LibraryThrottleRelay {
    weak var model: LibraryAppModel?
}

extension LibraryAppModel {
    /// A position change larger than this from what elapsed time predicts counts as a seek.
    static let seekThreshold: Double = 2
    /// Seconds of listening between writes of the playing position to the phone's own store.
    static let localSaveInterval: Double = 10

    // MARK: - Player wiring

    /// Starts driving the coordinator from `player`. Lock-screen and headset commands go to the
    /// player directly, so its published state is the source of truth, not the buttons.
    func attachPlayer(_ player: LibraryPlayer, interruptions fixtureInterruptions: LibraryInterruptionController? = nil) {
        guard handoffState.player !== player else { return }
        if player.journal == nil { player.journal = journal }
        player.onListened = { [phoneStats] wall, rate in phoneStats.recordListening(wall: wall, rate: rate) }
        player.onFinished = { [weak self] ended, autoPlayNext in
            let storyRequestID = player.item?.entryID == ended ? player.item?.storyRequestID : nil
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let requestID = storyRequestID {
                    await self.finishStoryPlayback(requestID: requestID, autoPlayNext: autoPlayNext)
                } else {
                    await self.episodeFinished(ended, autoPlayNext: autoPlayNext)
                }
            }
        }
        player.resumePosition = { [weak self] item in
            guard item.storyRequestID == nil else { return nil }
            return await self?.resumePositionFromOtherDevice(item.entryID)
        }
        player.onWillReplaceItem = { [weak self] outgoingID, position in
            MainActor.assumeIsolated {
                guard let self else { return }
                let saveTask: Task<Void, Never>?
                if let requestID = player.item?.storyRequestID, player.item?.entryID == outgoingID {
                    self.saveStoryPlaybackPosition(requestID: requestID, positionSeconds: position)
                    saveTask = nil
                } else {
                    saveTask = self.savePositionLocally(for: outgoingID, position: position)
                }
                let reportedPlaying = self.handoffState.reportedPlaying && self.handoffState.reportedEntry == outgoingID
                if reportedPlaying { self.handoffState.reportedPlaying = false }
                let previous = self.handoffState.chain
                self.handoffState.chain = Task { @MainActor [weak self] in
                    await previous?.value
                    await saveTask?.value
                    guard let self else { return }
                    if reportedPlaying {
                        await self.publishPause(outgoingID, at: position, stopped: false, clock: self.now())
                    }
                }
            }
        }
        handoffState.subscriptions.removeAll()
        handoffState.player = player
        handoffState.interruptions = fixtureInterruptions ?? (NSClassFromString("XCTestCase") == nil
            ? LibraryInterruptionController.live(player: player, model: self) : nil)
        if let interruptions = handoffState.interruptions {
            interruptions.objectWillChange.sink { [weak self] in
                MainActor.assumeIsolated { self?.objectWillChange.send() }
            }.store(in: &handoffState.subscriptions)
        }
        // `@Published` emits on the thread that mutates it, which is always the main actor here.
        player.$status.removeDuplicates().sink { [weak self] status in
            // The status is already visible on the player when its own subscribers run on the next turn.
            MainActor.assumeIsolated {
                // Before anything queues behind the network: a pause is when the car drops the phone.
                if status == .paused { self?.saveLoadedPositionLocally() }
                self?.enqueueHandoffSync()
                Task { @MainActor [weak self] in self?.refreshProgress() }
            }
        }.store(in: &handoffState.subscriptions)
        player.$position.sink { [weak self] position in
            MainActor.assumeIsolated {
                if let requestID = player.item?.storyRequestID {
                    self?.saveStoryPlaybackPosition(requestID: requestID, positionSeconds: position)
                    return
                }
                if let state = self?.handoffState {
                    if let last = state.lastLocalSave {
                        if player.status == .playing, abs(position - last) >= Self.localSaveInterval {
                            self?.saveLoadedPositionLocally(position)
                        }
                    } else {
                        state.lastLocalSave = position
                    }
                }
                self?.enqueueHandoffSync()
            }
        }.store(in: &handoffState.subscriptions)
        // Any transport command given meanwhile (lock screen, headset, a seek) replaces a pending start.
        player.onCommand = { [weak self] in self?.playerCommandArrived() }
        player.onExplicitPlay = { [weak self, weak player] id in
            guard let self, let player, self.handoffState.player === player,
                  player.item?.entryID == id, !self.accountQuarantined else { return }
            self.choosePhoneEntry(id)
        }
        player.onStoryQueueRearm = { [weak self] epoch in self?.rearmStoryQueueAfterExplicitStart(at: epoch) }
        player.restoreStoryAutoStartEpoch(preferences.object(forKey: Self.listenNextPlaybackHoldKey) as? UInt64 ?? 0)
        player.onStoryQueueHold = { [weak self] epoch in self?.persistStoryQueueHold(at: epoch) }
        player.$item.sink { [weak self] _ in
            // The incoming item is published while the outgoing playhead is still loaded.
            // Sample both together once this synchronous player change has finished.
            MainActor.assumeIsolated {
                self?.handoffState.lastLocalSave = nil
                Task { @MainActor [weak self] in self?.refreshProgress() }
                self?.enqueueHandoffSync()
            }
        }.store(in: &handoffState.subscriptions)
    }

    /// Waits until every queued coordinator call has finished. For tests.
    func waitForHandoff() async { await handoffState.chain?.value }

    /// Saves a car-disconnect playhead synchronously, without waiting for a cache inventory walk.
    func saveCarInterruptedPosition(_ entryID: ItemID, revision: RevisionID, position: Double, at date: Date) {
        guard position.isFinite, position >= 0 else { return }
        let epoch = max(handoffState.ownPositions[entryID]?.record.epoch ?? 0,
                        checkpoints[entryID]?.record.epoch ?? 0)
        guard let record = try? DevicePlaybackPosition(
            deviceID: deviceID, entryID: entryID, revision: revision,
            positionSeconds: position, isPlaying: false, epoch: epoch, publishedAt: date) else { return }
        handoffState.ownPositions[entryID] = ObservedPlayback(record: record, serverModifiedAt: date)
        handoffState.unpublished[entryID] = (position, date)
        handoffState.lastLocalSave = position
    }

    /// Where `entryID` should start: the newest same-revision position, else the start.
    func resumeStart(for entryID: ItemID, cachedRevision: RevisionID) -> Double {
        let candidates = [checkpoints[entryID], handoffState.ownPositions[entryID]]
            .compactMap { $0 }.filter { $0.record.revision == cachedRevision }
        let winner = HandoffResolver.winner(among: candidates)
        let position = LibraryRowBuilder.resumeSeconds(winner, duration: entryDurations[entryID]) ?? 0
        notePositionSource(winner?.record.deviceID, position: position, for: entryID)
        return position
    }

    /// Hands the next start's journal line where its position came from: this iPhone's own record,
    /// another device's (the Mac's), or nothing.
    func notePositionSource(_ sourceDeviceID: String?, position: Double, for entryID: ItemID) {
        let source = position == 0 || sourceDeviceID == nil ? "zero" : sourceDeviceID == deviceID ? "own" : "other-device"
        handoffState.player?.pendingPositionSource = (entryID, source)
    }

    /// The app moved to the background: publish the current position now, since the next
    /// cadence tick may be a long way off.
    func sceneEnteredBackground() async {
        saveLoadedPositionLocally()
        // The phone may be suspended next; write the counts so far to its operations file.
        operationCounters?.logNoticeSummary(now: now())
        await sceneBecameBackground()
        await republishUnpublishedPositions()
        guard handoffState.reportedPlaying, let player = handoffState.player else { return }
        await runOnHandoffChain { [weak self] in
            guard let self, self.handoffState.reportedPlaying else { return }
            self.handoffState.lastPosition = player.position
            self.handoffState.lastPositionAt = self.now()
            try? await self.coordinator.seeked(to: player.position)
        }
    }

    // MARK: - Event chain

    /// The round found nothing to publish for a phone that is playing: the session went quiet. Forget
    /// that playback was reported, so the next sync takes over again and checkpoints resume.
    func retakeQuietSession() {
        guard let player = handoffState.player, player.isPlaying, handoffState.reportedPlaying,
              handoffState.reportedEntry == player.item?.entryID else { return }
        handoffLog.notice("Playing with no session to publish; taking over again")
        handoffState.reportedPlaying = false
        enqueueHandoffSync()
    }

    private func enqueueHandoffSync() {
        guard !handoffState.syncQueued else { return }
        handoffState.syncQueued = true
        let previous = handoffState.chain
        handoffState.chain = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            self.handoffState.syncQueued = false
            await self.syncHandoff()
        }
    }

    /// Runs `work` after everything already queued and returns when it is done.
    private func runOnHandoffChain(_ work: @escaping @MainActor () async -> Void) async {
        let previous = handoffState.chain
        let task = Task { @MainActor in
            await previous?.value
            await work()
        }
        handoffState.chain = task
        await task.value
    }

    /// Reads the settled player state and tells the coordinator what changed since last time.
    private func syncHandoff() async {
        guard let player = handoffState.player else { return }
        guard player.item?.storyRequestID == nil else { return }
        let state = handoffState
        let (status, position, item) = (player.status, player.position, player.item)
        let clock = now()
        let localSaveToken = item.map { state.localSaveTokens[$0.entryID] ?? 0 }
        defer {
            // An unloaded player publishes zero, and an awaited takeover may
            // finish after withdrawal saved a newer real playhead. Neither
            // sample owns the paused position of the departed item.
            if let item, state.localSaveTokens[item.entryID] ?? 0 == localSaveToken {
                state.lastPosition = position
                state.lastPositionAt = clock
                state.lastItemEntry = item.entryID
            }
        }
        if status == .playing, let item {
            if !state.reportedPlaying || state.reportedEntry != item.entryID {
                await beginPlayback(item, position: position, rate: player.rate, at: clock)
                // A listen with no session (offline, a failed takeover) is published on the next sync.
                if !state.reportedPlaying, state.localSaveTokens[item.entryID] ?? 0 == localSaveToken {
                    state.unpublished[item.entryID] = (position, clock)
                    if let checkpoint = await rememberOwnPosition(item.entryID, position: position,
                        unless: { state.localSaveTokens[item.entryID] ?? 0 != localSaveToken })
                    {
                        await persistCloudPlaybackCheckpoint(checkpoint, whileCurrent: {
                            state.localSaveTokens[item.entryID] ?? 0 == localSaveToken
                                && state.ownPositions[item.entryID]?.record == checkpoint
                        })
                    }
                }
            } else if hasJumped(to: position, rate: player.rate, at: clock) {
                try? await coordinator.seeked(to: position)
                refreshProgress()
            }
            // Otherwise the position is only noted locally: the sync round publishes the checkpoint.
        } else if state.reportedPlaying {
            state.reportedPlaying = false
            let entryID = item?.entryID ?? state.reportedEntry
            let paused = item == nil
                ? entryID.flatMap { state.unpublished[$0]?.position } ?? state.lastPosition
                : position
            await publishPause(entryID, at: paused, stopped: item == nil, clock: clock)
        } else if let item, state.lastItemEntry == item.entryID, abs(position - state.lastPosition) > 0.01 {
            // The coordinator's session speaks for a seek only while it is this entry's, still exists
            // and has not been outranked by another device's epoch since (a Mac takeover): its
            // records publish at its own epoch. Anything else is a stored position, which takes
            // the entry's highest epoch and needs no session.
            var published = false
            if state.sessionEntry == item.entryID, let epoch = await coordinator.epoch,
               epoch >= (checkpoints[item.entryID]?.record.epoch ?? 0) {
                do { try await coordinator.seeked(to: position); published = true } catch {}
            }
            if !published {
                state.unpublished[item.entryID] = (position, clock)
                if let checkpoint = await rememberOwnPosition(item.entryID, position: position,
                    unless: { state.localSaveTokens[item.entryID] ?? 0 != localSaveToken }) {
                    await persistCloudPlaybackCheckpoint(checkpoint, whileCurrent: {
                        state.localSaveTokens[item.entryID] ?? 0 == localSaveToken
                            && state.ownPositions[item.entryID]?.record == checkpoint
                    })
                    if state.localSaveTokens[item.entryID] ?? 0 == localSaveToken {
                        await republishUnpublishedPositions()
                    }
                }
            }
            refreshProgress()
        }
    }

    /// Publishes a pause (or a stop) and notes whether it reached the server, so the next sync
    /// retries one that did not. A pause the session did not publish, because it already belongs to
    /// the next episode, is kept and goes out as a stored position.
    private func publishPause(_ entryID: ItemID?, at position: Double, stopped: Bool, clock: Date) async {
        let state = handoffState
        let localSaveToken = entryID.map { state.localSaveTokens[$0] ?? 0 }
        var published = true
        do {
            published = stopped
                ? try await coordinator.stopped(at: position, entryID: entryID)
                : try await coordinator.paused(at: position, entryID: entryID)
        } catch {
            published = false
            handoffLog.error("Could not publish the playback pause")
        }
        journal?.note(PlaybackJournalRecord(
            source: .phone, event: published ? .pausePublished : .pauseQueued,
            itemID: entryID, positionSeconds: position, epoch: await coordinator.epoch,
            result: published ? .published : .pending))
        if let entryID, let localSaveToken,
           state.localSaveTokens[entryID] ?? 0 == localSaveToken,
           let checkpoint = await rememberOwnPosition(entryID, position: position,
                unless: { state.localSaveTokens[entryID] ?? 0 != localSaveToken }) {
            if state.localSaveTokens[entryID] ?? 0 == localSaveToken {
                await persistCloudPlaybackCheckpoint(checkpoint, whileCurrent: {
                    state.localSaveTokens[entryID] ?? 0 == localSaveToken
                        && state.ownPositions[entryID]?.record == checkpoint
                })
            }
            if state.localSaveTokens[entryID] ?? 0 == localSaveToken {
                state.unpublished[entryID] = published ? nil : (position, clock)
            }
        }
        await updateSyncTick()
    }

    /// Writes the loaded episode's position to the phone's own store now, outside the handoff event
    /// chain. The chain waits on the network (a pause publish, or an earlier call that is still
    /// hanging in a car park), and a locked, backgrounded phone is suspended before it gets there:
    /// the next launch then resumed from the last record the server held, usually the start. The
    /// position is also marked unpublished, so a fetch cannot replace it with an older server copy
    /// and the next sync publishes it.
    /// Returns the queued save so callers can wait for local persistence.
    @discardableResult
    func savePositionLocally(for entryID: ItemID, position: Double) -> Task<Void, Never> {
        let token = (handoffState.localSaveTokens[entryID] ?? 0) &+ 1
        handoffState.localSaveTokens[entryID] = token
        handoffState.lastLocalSave = position
        return Task { @MainActor [weak self] in
            guard let self else { return }
            guard let checkpoint = await self.rememberOwnPosition(entryID, position: position,
                unless: { self.handoffState.localSaveTokens[entryID] != token }),
                self.handoffState.localSaveTokens[entryID] == token else { return }
            self.handoffState.unpublished[entryID] = (position, checkpoint.publishedAt ?? self.now())
            await self.persistCloudPlaybackCheckpoint(checkpoint, whileCurrent: {
                self.handoffState.localSaveTokens[entryID] == token
                    && self.handoffState.ownPositions[entryID]?.record == checkpoint
            })
        }
    }

    /// Returns the queued save so callers can wait for local persistence.
    @discardableResult
    func saveLoadedPositionLocally(_ position: Double? = nil) -> Task<Void, Never>? {
        guard let player = handoffState.player, let entryID = player.item?.entryID else { return nil }
        if let requestID = player.item?.storyRequestID {
            saveStoryPlaybackPosition(requestID: requestID, positionSeconds: position ?? player.position)
            return nil
        }
        return savePositionLocally(for: entryID, position: position ?? player.position)
    }

    /// Keeps this phone's own last position current between device-record fetches, so returning to
    /// an episode after playing another one resumes here rather than at an older record. `stale`
    /// is asked again after the lookups, so a write that a newer one overtook is dropped. `walked`
    /// is a cache inventory the caller already read, so the revision lookup does not walk again.
    @discardableResult
    func rememberOwnPosition(_ entryID: ItemID, position: Double, walked: [ItemID: CachedMedia]? = nil,
                             unless stale: () -> Bool = { false }) async -> DevicePlaybackPosition? {
        // The highest epoch this phone knows for the entry, so its own position outranks an older
        // Mac record when the phone resumes offline.
        let epoch = max(await coordinator.epoch ?? 0, checkpoints[entryID]?.record.epoch ?? 0)
        let cached: CachedMedia?
        if let walked { cached = walked[entryID] } else { cached = await cachedMediaEntries()[entryID] }
        let loadedItem = handoffState.player?.item.flatMap { $0.entryID == entryID ? $0 : nil }
        let isCloudOnly = decisionContent.entries[entryID] == nil && cloudState.managedItem(entryID) != nil
        let pendingPosition = isCloudOnly && handoffState.unpublished[entryID] != nil
            ? handoffState.ownPositions[entryID]?.record : nil
        let revision = isCloudOnly
            ? loadedItem?.feedbackRevisionID ?? pendingPosition?.revision ?? cached?.revisionID
            : cached?.revisionID
        guard let revision, !stale(),
                  let record = try? DevicePlaybackPosition(
                  deviceID: deviceID, entryID: entryID, revision: revision, positionSeconds: max(0, position),
                  isPlaying: false, epoch: epoch, publishedAt: now()) else { return nil }
        handoffState.ownPositions[entryID] = ObservedPlayback(
            record: record, serverModifiedAt: now().addingTimeInterval(handoffState.clockOffset))
        refreshProgress()
        return record
    }

    /// Publishes paused Progress records. Cloud-only positions stay pending until the same
    /// device, entry, revision and playhead are confirmed. Local entries keep their usual retry rules.
    func republishUnpublishedPositions() async {
        let state = handoffState
        guard !state.unpublished.isEmpty else { return }
        let cached = await cachedMediaEntries()
        let pending = state.unpublished
        let cloudPendingIDs = Set(pending.keys.filter {
            decisionContent.entries[$0] == nil
                && (cloudState.delivery != nil || cloudState.managedItem($0) != nil)
        })
        do {
            if cloudPendingIDs.isEmpty {
                var stored: [HandoffCoordinator.StoredPosition] = []
                for (entryID, saved) in pending {
                    if state.player?.isPlaying == true, state.player?.item?.entryID == entryID { continue }
                    if let revision = cached[entryID]?.revisionID {
                        stored.append(.init(entryID: entryID, revision: revision,
                            positionSeconds: saved.position, updatedAt: saved.savedAt))
                    }
                }
                _ = try await coordinator.publishStoredPositions(stored)
                for (entryID, saved) in pending where state.unpublished[entryID]?.savedAt == saved.savedAt {
                    state.unpublished[entryID] = nil
                }
                return
            }

            var stored: [HandoffCoordinator.StoredPosition] = []
            var expectedRecords: [ItemID: DevicePlaybackPosition] = [:]
            var cloudEntries = Set<ItemID>()
            for (entryID, saved) in pending {
                // The entry playing here remains queued until it becomes eligible for a stored save.
                if state.player?.isPlaying == true, state.player?.item?.entryID == entryID { continue }
                if cloudPendingIDs.contains(entryID) {
                    // A cloud-only ID missing during a catalog reset is still cloud-owned. Keep it
                    // pending until its current exact revision can be checked; never use Mac cache bytes.
                    guard let item = cloudState.managedItem(entryID) else { continue }
                    guard cloudCatalogIsCurrent, item.state == .ready, !item.isTombstone else { continue }
                    guard let revision = item.revisionID,
                          let observed = state.ownPositions[entryID],
                          let position = LibraryPendingPlaybackReplay.storedPosition(
                            entryID: entryID, pending: saved, observed: observed,
                            deviceID: deviceID, currentRevision: revision) else { continue }
                    stored.append(position)
                    expectedRecords[entryID] = observed.record
                    cloudEntries.insert(entryID)
                } else {
                    if let revision = cached[entryID]?.revisionID {
                        stored.append(.init(entryID: entryID, revision: revision,
                            positionSeconds: saved.position, updatedAt: saved.savedAt))
                    }
                }
            }
            guard !stored.isEmpty else { return }
            let cloudContext = cloudEntries.isEmpty ? nil : await cloudHostContext()
            guard cloudEntries.isEmpty || cloudContext != nil else { return }
            _ = try await coordinator.publishStoredPositions(stored)
            for (entryID, saved) in pending where !cloudPendingIDs.contains(entryID)
                && state.unpublished[entryID]?.savedAt == saved.savedAt {
                state.unpublished[entryID] = nil
            }
            guard !cloudEntries.isEmpty else { return }
            let verified = try await transport.fetchDeviceRecords(entries: cloudEntries)
            if let cloudContext {
                guard await cloudHostContextIsCurrent(cloudContext) else { return }
            }
            let currentCache = await cachedMediaEntries()
            for position in stored {
                let entryID = position.entryID
                guard let saved = pending[entryID], let expected = expectedRecords[entryID],
                      state.unpublished[entryID]?.savedAt == saved.savedAt,
                      state.ownPositions[entryID]?.record == expected,
                      LibraryPendingPlaybackReplay.isResolved(expected, by: verified) else { continue }
                if cloudEntries.contains(entryID) {
                    guard let cloudContext, let delivery = cloudState.delivery,
                          let binding = cloudState.ownerBinding,
                          await cloudHostContextIsCurrent(cloudContext), cloudCatalogIsCurrent,
                          cloudState.managedItem(entryID)?.revisionID == expected.revision else { continue }
                    if let checkpoint = try await delivery.pendingPlaybackProgress().first(where: {
                        $0.entryID == entryID && $0.revisionID == expected.revision
                    }) {
                        guard LibraryPendingPlaybackReplay.isExactCloudCheckpoint(
                                checkpoint, scope: binding.scope, position: expected),
                              state.unpublished[entryID]?.savedAt == saved.savedAt,
                              state.ownPositions[entryID]?.record == expected,
                              await cloudHostContextIsCurrent(cloudContext) else { continue }
                        try await delivery.acknowledgePlaybackProgress(checkpoint)
                        guard await cloudHostContextIsCurrent(cloudContext),
                              state.unpublished[entryID]?.savedAt == saved.savedAt,
                              state.ownPositions[entryID]?.record == expected else { continue }
                    }
                } else {
                    guard currentCache[entryID]?.revisionID == expected.revision else { continue }
                }
                state.unpublished[entryID] = nil
            }
        } catch {
            handoffLog.error("Could not republish saved playback positions")
        }
    }

    private func hasJumped(to position: Double, rate: Double, at clock: Date) -> Bool {
        guard let last = handoffState.lastPositionAt else { return false }
        let expected = handoffState.lastPosition + max(0, clock.timeIntervalSince(last)) * rate
        return abs(position - expected) > Self.seekThreshold
    }

    /// Takes over playback for the entry that just started. Failing to publish never stops the
    /// audio; the attempt repeats no more often than the observe interval.
    private func beginPlayback(_ item: LibraryPlayer.Item, position: Double, rate: Double, at clock: Date) async {
        let state = handoffState
        if let failed = state.lastTakeoverFailure, clock.timeIntervalSince(failed) < handoffTiming.observeInterval,
           state.reportedEntry == item.entryID { return }
        state.reportedEntry = item.entryID
        let localSaveToken = state.localSaveTokens[item.entryID] ?? 0
        guard let revision = await cachedMediaEntries()[item.entryID]?.revisionID else {
            state.lastTakeoverFailure = clock
            handoffLog.warning("Playing item has no cached revision; handoff not published")
            return
        }
        do {
            let epoch = try await coordinator.takeover(
                entryID: item.entryID, revision: revision, positionSeconds: position, rate: rate)
            state.reportedPlaying = true
            state.lastTakeoverFailure = nil
            state.sessionEntry = item.entryID
            if state.localSaveTokens[item.entryID] ?? 0 == localSaveToken {
                state.unpublished[item.entryID] = nil
            }
            handoffMessage = nil
            handoffLog.info("Took over playback at epoch \(epoch, privacy: .public)")
            journal?.note(PlaybackJournalRecord(
                source: .phone, event: .takeover, itemID: item.entryID,
                positionSeconds: position, epoch: epoch, result: .playing, isPlaying: true))
            await updateSyncTick()
        } catch {
            state.lastTakeoverFailure = clock
            handoffMessage = "Handoff is unavailable: \(Self.text(for: error))"
            handoffLog.error("Playback handoff failed")
        }
    }

    // MARK: - Relinquishing

    /// Pauses for `winner`, the device that outranks this one, from the round's own `records`.
    func relinquish(to winner: String, records: LibraryDeviceRecords) async {
        await runOnHandoffChain { [weak self] in
            guard let self, let player = self.handoffState.player, self.handoffState.reportedPlaying else { return }
            let state = self.handoffState
            state.reportedPlaying = false
            player.pause(reason: "relinquish")
            state.lastPosition = player.position
            // The coordinator does not publish a paused record on its own after a loss.
            try? await self.coordinator.paused(at: player.position)
            self.handoffMessage = "Paused because \(winner) started playing."
            handoffLog.info("Relinquished playback after a peer takeover")
            self.journal?.note(PlaybackJournalRecord(
                source: .phone, event: .relinquish, itemID: player.item?.entryID,
                positionSeconds: player.position, epoch: await self.coordinator.epoch,
                cause: .higherEpoch, result: .relinquished, isPlaying: false))
            await self.updateSyncTick()
            await self.updateContinuation(from: records)
        }
    }
}

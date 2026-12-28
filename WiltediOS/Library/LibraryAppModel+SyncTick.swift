import Foundation
import OSLog
import WiltedDomain
import WiltedLibrary

private let tickLog = Logger(subsystem: "com.zerodelta.wilted", category: "LibrarySyncTick")

/// What one refresh reads. Defined in WiltedKit as `SyncTick.RoundPlan`.
typealias LibraryRefreshPlan = SyncTick.RoundPlan

/// The phone's tick bookkeeping. A class so the model's extension can keep state without stored
/// properties of its own; touched only on the main actor.
@MainActor
final class LibraryTickState {
    /// One timer for the active, paused CarPlay and idle intervals.
    var tick: SyncTick?
    var sceneActive = false
    /// True while the tick runs the hourly idle cadence: backgrounded, not playing, no connected car.
    var idle = false
    /// True while a CarPlay scene is connected (`carSceneConnected`).
    var carConnected = false
    /// Rounds the timer or a push has run, to space the state and offer reads.
    var rounds = 0
    /// The next round reads everything: set by a foreground, a push and a first sync.
    var forceFull = false
    /// When the last purely idle push-prompted round ran; idle pushes keep the five-minute spacing.
    var lastIdlePushRoundAt: Date?
    /// Successful state-and-offer reads fetched, applied and saved this session.
    var stateSyncs = 0
    /// The background run that owns the running refresh round, if any (`LibraryBackgroundRefresh`).
    var refreshOwnerID: UUID?
    /// The plan currently served by the model's single-flight refresh task.
    var refreshPlan: LibraryRefreshPlan?
    /// Follow-up needed when joining a partial pass or receiving a push after a read began.
    var refreshRequestedPlan: LibraryRefreshPlan?
    /// The offers as of the last read, with when they were read.
    var offers: [ItemID: LibraryMediaOffer] = [:]
    var offersReadAt: Date?
    /// True once the wake-record subscription check succeeded this launch.
    var phoneWakeSubscriptionEnsured = false
    /// The wake-record subscription check task, if one is running.
    var phoneWakeSubscriptionTask: Task<Void, Never>?
}

/// The phone's side of the cadence rule (`SyncCadence`): one `SyncTick` that adjusts for active work,
/// background idle time and the connected paused-car check. Everything periodic rides its rounds: the
/// playback records, the offers, the Mac's outcomes for pending decisions, the playing checkpoint.
/// A user action sends its own write at once; any read that confirms it waits for the next round.
extension LibraryAppModel {
    /// Pull to refresh, a retry after a rate limit and the first sync: a full round now, the 30 s timer
    /// restarted from it. While iCloud is rate limiting it sends nothing; the throttle banner already
    /// shows the retry time. Pulls made while a round runs share it.
    func pullToRefresh() async {
        startPhoneWakeSubscriptionIfNeeded()
        guard let tick = tickState.tick else { await refresh(); return }
        if case let .throttled(state) = await tick.refreshNow() {
            tickLog.info("Pull to refresh held until \(state.retryAt, privacy: .public)")
        }
    }

    /// The app came to the front. The first sync (`start()`) runs the first round; later ones run a round
    /// only when one is due.
    func sceneBecameActive() async {
        tickState.sceneActive = true
        LibraryBackgroundRefresh.retryScheduleOnLiveActivation()
        resumeSuspendedDirectRuns()
        handoffState.interruptions?.appBecameActive()
        guard started else { return }
        // A suspended phone may have missed the account-change notice, so this round asks iCloud again.
        await transport.expireOwnerLookup()
        tickState.forceFull = true
        await updateSyncTick()
        _ = await tickState.tick?.requestSoon()
    }

    func sceneBecameBackground() async {
        tickState.sceneActive = false
        await updateSyncTick()
    }

    /// Starts or adjusts the tick to match the phone's cadence: 30 s while playing, a request is
    /// pending, or the app is in front; the existing five-minute live check for a connected, paused
    /// car while the phone's UI is inactive; one hour otherwise. The paused-car check and the
    /// hourly idle timer stay distinct.
    func updateSyncTick() async {
        let activeCadence = tickState.sceneActive || handoffState.reportedPlaying
            || media.values.contains { $0.isInFlight } || hasListenNextSyncWork
        let pausedCarCheck = tickState.carConnected && !activeCadence
        tickState.idle = !activeCadence && !pausedCarCheck
        let interval = activeCadence ? handoffTiming.observeInterval
            : pausedCarCheck ? SyncCadence.phoneCarPlayPausedInterval : SyncCadence.phoneIdleInterval
        if let tick = tickState.tick {
            await tick.setInterval(interval)
        } else {
            let tick = SyncTick(
                interval: interval, gate: throttleGate, clock: now, sleep: handoffTiming.sleep,
                round: { [weak self] trigger in await self?.syncRound(trigger) })
            tickState.tick = tick
            // Whoever starts the tick has just read, or runs the first round themselves.
            await tick.start(immediately: false)
        }
    }

    /// One round of the tick. A pull is a full refresh; the timer and an event read what is due.
    func syncRound(_ trigger: SyncTick.Trigger) async {
        startPhoneWakeSubscriptionIfNeeded()
        switch trigger {
        case .refresh:
            await refresh(.full)
        case .timer, .event:
            await refresh(nextPlan(for: trigger))
        }
        await syncListenNextRequests()
        await handoffState.interruptions?.syncTick()
    }

    /// Starts the wake-record subscription check on its own task, without awaiting it, until it
    /// has succeeded once this launch. A slow or hanging check never delays the round.
    func startPhoneWakeSubscriptionIfNeeded() {
        guard !tickState.phoneWakeSubscriptionEnsured, tickState.phoneWakeSubscriptionTask == nil else { return }
        let transport = self.transport
        tickState.phoneWakeSubscriptionTask = Task { [weak self] in
            let ensured = await transport.ensurePhoneWakeSubscription()
            guard let self else { return }
            self.tickState.phoneWakeSubscriptionTask = nil
            if ensured { self.tickState.phoneWakeSubscriptionEnsured = true }
        }
    }

    /// Counts one silent-push callback in the transport's existing operation counters and archive.
    func noteSilentPush(newData: Bool) {
        operationCounters?.recordSilentPush(newData: newData)
    }

    /// The car screen connected (`CarPlaySceneDelegate`). While it stays connected, a paused car
    /// keeps the existing five-minute check, so resuming from the car meets fresh state.
    func carSceneConnected() {
        tickState.carConnected = true
        Task { await self.updateSyncTick() }
    }

    /// The car screen disconnected: the hourly idle cadence returns; active work keeps its own rate.
    func carSceneDisconnected() {
        tickState.carConnected = false
        Task { await self.updateSyncTick() }
    }

    /// One purely idle push-prompted round at most every `SyncCadence.phoneIdlePushInterval`: the
    /// explicit idle push cap, separate from the hourly idle timer. A silent push never waits out
    /// an idle hour, and a burst of pushes cannot round more often than the old idle cadence allowed.
    func idlePushRoundIsDue() async -> Bool {
        guard !accountQuarantined else { return false }
        if let throttle = await throttleGate.state, now() < throttle.retryAt { return false }
        let saved = await store.state()
        guard !accountQuarantined, !saved.reviewHold else { return false }
        let current = now()
        if let last = tickState.lastIdlePushRoundAt, current.timeIntervalSince(last) < SyncCadence.phoneIdlePushInterval {
            return false
        }
        tickState.lastIdlePushRoundAt = current
        return true
    }

    /// A silent push returns true only when the visible library changed.
    func handleSilentPush() async -> Bool {
        startPhoneWakeSubscriptionIfNeeded()
        let queuedBefore = queued
        let offersBefore = readyOffers
        let newEpisodesBefore = newEpisodeRows
        if let tick = tickState.tick, !tickState.idle {
            tickState.forceFull = true
            guard await tick.requestSoon() else { return false }
        } else {
            if let tick = tickState.tick {
                guard await idlePushRoundIsDue() else { return false }
                tickState.forceFull = false
                await tick.noteExternalRound()
            } else if let throttle = await throttleGate.state, now() < throttle.retryAt {
                return false
            }
            // The Mac change can be newer than an in-flight state read. Coalesce it into a
            // single follow-up before reporting the push result, even if that read was full.
            if tickState.refreshPlan?.isFull == true { tickState.refreshRequestedPlan = .quietFull }
            await refresh(.quietFull)
        }
        return queued != queuedBefore || readyOffers != offersBefore || newEpisodeRows != newEpisodesBefore
    }

    private func nextPlan(for trigger: SyncTick.Trigger = .timer) -> LibraryRefreshPlan {
        let state = tickState
        state.rounds += 1
        let forced = state.forceFull
        state.forceFull = false
        var plan = LibraryRefreshPlan.plan(for: trigger, round: state.rounds, forceFull: forced, hasDecisions: !decisions.isEmpty)
        // An idle round is the one read of its hour, so it always reads the state; the
        // every-tenth-round rule stays for the 30 s active rounds.
        if state.idle { plan.readsState = true }
        return plan
    }

    /// Keeps the offers a round read, for a request that waits for the Mac's.
    func noteOffers(_ offers: [LibraryMediaOffer]) {
        tickState.offers = Dictionary(offers.map { ($0.entryID, $0) }, uniquingKeysWith: { first, _ in first })
        tickState.offersReadAt = now()
        rememberDirectOffers(offers)
    }

    /// Entries any device, this one included, has played past the start.
    static func startedEntries(from records: LibraryDeviceRecords) -> Set<ItemID> {
        Set((records.nowPlaying + records.progress).filter { $0.record.positionSeconds > 0 }.map(\.record.entryID))
    }

    // MARK: - Handoff, inside the round

    /// What the round does for a playing phone: another device that outranks it pauses it, otherwise the
    /// position is published as the checkpoint. The records are the round's own, so there is no second read.
    /// A checkpoint that published nothing while the phone still plays starts a new takeover.
    func observeHandoff(_ records: LibraryDeviceRecords) async {
        guard handoffState.reportedPlaying else { return }
        defer { handoffState.observeCycles += 1 }
        if case let .relinquish(winner) = await coordinator.decision(from: records) {
            await relinquish(to: winner, records: records)
            return
        }
        guard let player = handoffState.player else { return }
        do {
            if try await coordinator.checkpoint(player.position, rate: player.rate) == false { retakeQuietSession() }
        } catch {
            tickLog.error("Could not publish the checkpoint: \(String(describing: error), privacy: .public)")
        }
    }
}

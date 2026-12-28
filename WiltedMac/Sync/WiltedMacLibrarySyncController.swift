import Foundation
import Observation
import os
import OSLog
import CloudKit
import WiltedCloudKit
import WiltedCloudKitLibrary
import WiltedDomain
import WiltedLibrary

#if canImport(WiltedProducer)
import WiltedProducer

// MARK: - Controller

/// One send left to the next sync round, with the caller waiting for its result.
@MainActor
private final class RoundSend {
    let send: @Sendable () async throws -> Void
    var waiter: CheckedContinuation<Void, any Error>?
    /// Set by the waiting task's cancellation handler, on any thread; read before the send runs.
    nonisolated let cancelled = OSAllocatedUnfairLock(initialState: false)

    init(_ send: @escaping @Sendable () async throws -> Void) { self.send = send }
}

/// Republishes when the queue or removals change: it watches the model with
/// `withObservationTracking`, coalesces bursts, and runs one publisher pass at a time. While the
/// inbound poller is running, edits and `requestPublish()` wait for the next sync round
/// (`tickRound`, 30 s) instead of starting their own pass. When no poller is running, a trigger
/// still runs a pass, spaced at least 30 seconds after the previous pass started. Everything else,
/// statistics, the playing checkpoint and the headline bulletin (`sendWithRound`) included, also
/// waits for `tickRound`, which is what retries a failed pass; `syncNow()` runs at once. An edit
/// still waiting at quit is durable locally and goes out with the first round of the next launch
/// (W-INV-019: a quit starts no pass). Owned by the
/// model through an associated object, so it ends with the model.
@MainActor
final class WiltedMacLibrarySyncController {
    let publisher: WiltedMacLibraryPublisher
    let sink: WiltedMacLibraryIntentSink
    private(set) var lastReport: LibraryPublishReport?
    private(set) var lastFailure: String?
    private(set) var passCount = 0
    /// The media service, inbound poller and intent ledger; stopped with the controller.
    var inbound: WiltedMacInboundRuntime? {
        didSet { inbound?.onRoundsEnded = { [weak self] in self?.roundsEnded() } }
    }
    /// The only writer of the Mac's playback records; stopped with the controller.
    var handoff: WiltedMacHandoffController?
    /// The iCloud account binding that gates every server call; nil when unmanaged (Task 5.0).
    var account: WiltedMacLibraryAccountController?
    private weak var model: WiltedMacModel?
    private let debounce: Duration
    private let minimumInterval: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    private let sleep: @Sendable (Duration) async throws -> Void
    private var lastPassStartedAt: ContinuousClock.Instant?
    private(set) var pendingTrigger = false
    /// Triggers left to the next sync round because a poller was running (observed by tests).
    private(set) var triggersDeferredToRound = 0
    /// Sends left to the next sync round, oldest first. Taking an entry out of this list is the
    /// only licence to resume its caller, so a round, a stop and a cancel never resume one twice.
    private var roundSends: [RoundSend] = []
    private var roundSendDrain: Task<Void, Never>?
    /// How many sends wait for the next round (observed by tests).
    var roundSendsWaiting: Int { roundSends.count }
    private let triggers: AsyncStream<Void>.Continuation
    private var loop: Task<Void, Never>?
    var publicationHydration: Task<Void, Never>?
    private var offerReconcile: Task<Void, Never>?
    private var offerReconcileRequested = false
    private struct OfferReconcileStamp: Equatable {
        var generation: UInt64
        var lifecycle: Int
    }
    private var lastOfferReconcile: (stamp: OfferReconcileStamp, succeeded: Bool, startedAt: ContinuousClock.Instant)?
    /// Offer reconcile runs started since this controller began (observed by tests).
    private(set) var offerReconcileRuns = 0
    func waitForOfferReconcile() async { await offerReconcile?.value }
    static let offerReconcileRefresh: Duration = .seconds(600)
    private var passTail: Task<Bool, Never>?
    private var syncNowTask: Task<Void, Never>?
    private(set) var syncNowRuns = 0
    private var phoneWakeTask: Task<Void, Never>?
    private var lastLoggedPhoneWakeFailure: String?
    /// Wake failures written to the log (observed by tests).
    private(set) var phoneWakeFailureLogCount = 0
    private var phoneWakeSubscriptionTask: Task<Void, Never>?
    private var phoneWakeSubscriptionEnsured = false
    private var stopped = false
    private var observedInputs: WiltedMacLibraryPublicationInputs?
    private(set) var observedChangeCount = 0
    /// Injected lifecycle observation for deterministic shutdown tests.
    var onShutdownDrain: (@MainActor () async -> Void)?

    init(
        model: WiltedMacModel, publisher: WiltedMacLibraryPublisher, sink: WiltedMacLibraryIntentSink,
        debounce: Duration,
        minimumInterval: Duration = .seconds(30),
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.model = model
        self.publisher = publisher
        self.sink = sink
        self.debounce = debounce
        self.minimumInterval = minimumInterval
        self.now = now
        self.sleep = sleep
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        triggers = continuation
        loop = Task { [weak self] in
            await self?.runTriggerLoop(stream)
        }
        // The launch trigger. The loop first runs after the creator's synchronous setup (assigning
        // `inbound` and starting the poller), so with a poller this trigger is deferred and the
        // poller's first round, which runs at once, is the launch's one pass.
        enqueueTrigger()
        observe()
    }

    /// Asks for a publisher pass when no poller is running (coalesced and spaced by at least
    /// `minimumInterval`); while the poller is running, the next sync round publishes the change.
    func requestPublish() { enqueueTrigger() }

    private func enqueueTrigger() {
        guard !stopped else { return }
        pendingTrigger = true
        triggers.yield()
    }

    /// Whether a sync round is coming: the runtime holds a poller from `start()` until `stop()`,
    /// and every round publishes (`tickRound`). The first round runs once the runtime's startup
    /// finishes (normally at once; after a restart, once the previous shutdown drains). Read
    /// synchronously, so the window before the poller's timer starts counts too.
    private var roundIsComing: Bool { inbound?.poller != nil }

    /// How long until a pass may start, or nil when one may start now.
    private var spacingLeft: Duration? {
        guard let last = lastPassStartedAt else { return nil }
        let left = minimumInterval - last.duration(to: now())
        return left > .zero ? left : nil
    }

    private func runTriggerLoop(_ stream: AsyncStream<Void>) async {
        for await _ in stream where pendingTrigger {
            if !roundIsComing, debounce > .zero { try? await sleep(debounce) }
            // A pass started meanwhile (a round, Sync now) restarts the wait; triggers coalesce.
            while !roundIsComing, !Task.isCancelled, let wait = spacingLeft { try? await sleep(wait) }
            guard !Task.isCancelled, !stopped else { return }
            pendingTrigger = false
            if roundIsComing {
                triggersDeferredToRound += 1
                continue
            }
            // A failed edit waits for the next sync round instead of running its own retry timer.
            _ = await runPass(includesStats: false)
        }
    }

    /// Sync now: one round at once (the reads, then this Mac's sends), or one publisher pass while
    /// the poller is not running. A press while one runs joins it, so a burst costs one round.
    func syncNow() -> Task<Void, Never> {
        if let syncNowTask { return syncNowTask }
        syncNowRuns += 1
        model?.librarySyncActivity.isSyncing = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            if let poller = self.inbound?.poller, await poller.isRunning {
                // The round's own `publishRound` runs the pass; a closed gate shows as the throttle.
                _ = await poller.refreshNow()
            } else {
                _ = await self.runPass(includesStats: false)
            }
            // A stopped owner's activity was already cleared; a successor's must not be touched.
            if !self.stopped { self.model?.librarySyncActivity.isSyncing = false }
            self.syncNowTask = nil
        }
        syncNowTask = task
        return task
    }

    /// The Mac's own work in one sync round, after the round's reads: the library state and
    /// statistics (a request only when one changed), then the playing checkpoint and the stored
    /// positions, then the sends that waited for this round (`sendWithRound`).
    func tickRound() async {
        guard !stopped else { return }
        _ = await runPass(includesStats: true)
        await handoff?.tickRound()
        await runRoundSends()
        startPhoneWakeIfDue()
        startPhoneWakeSubscriptionIfNeeded()
    }

    /// Starts the round's phone wake check on its own task, so a slow or hanging wake never delays
    /// the next round's position checkpoint. A wake still in flight keeps the next round from
    /// starting a second one.
    private func startPhoneWakeIfDue() {
        guard !stopped, phoneWakeTask == nil else { return }
        let publisher = publisher
        phoneWakeTask = Task { [weak self] in
            let failure: (any Error)?
            do {
                try await publisher.sendPhoneWakeIfDue()
                failure = nil
            } catch {
                failure = error
            }
            self?.finishPhoneWake(failure)
        }
    }

    /// Starts the round's wake-subscription check on its own task, beside the wake send, until it
    /// succeeds once this launch. A check still in flight keeps the next round from starting another,
    /// and a slow or hanging check never delays the next round's position checkpoint.
    private func startPhoneWakeSubscriptionIfNeeded() {
        guard !stopped, !phoneWakeSubscriptionEnsured, phoneWakeSubscriptionTask == nil else { return }
        let publisher = publisher
        phoneWakeSubscriptionTask = Task { [weak self] in
            let ensured: Bool
            do { ensured = try await publisher.ensurePhoneWakeSubscription() }
            catch { ensured = false }
            self?.finishPhoneWakeSubscription(ensured)
        }
    }

    /// Clears the subscription task and stops starting one after it has succeeded once. A closed
    /// gate or account hold reports itself through its own status and is retried next round; the
    /// transport logs a request failure once and blocks nothing.
    private func finishPhoneWakeSubscription(_ ensured: Bool) {
        phoneWakeSubscriptionTask = nil
        if ensured { phoneWakeSubscriptionEnsured = true }
    }

    /// Clears the wake task and logs a genuine failure once per distinct error; a closed gate or
    /// account hold reports itself through its own status, and a wake failure never fails the round.
    private func finishPhoneWake(_ error: (any Error)?) {
        phoneWakeTask = nil
        guard let error else {
            lastLoggedPhoneWakeFailure = nil
            return
        }
        guard !Self.isPause(error), let safeFailure = Self.safePublishFailure(error) else { return }
        let failure = String(describing: error)
        guard failure != lastLoggedPhoneWakeFailure else { return }
        lastLoggedPhoneWakeFailure = failure
        phoneWakeFailureLogCount += 1
        librarySyncLog.error("Phone wake failed \(safeFailure, privacy: .public)")
    }

    /// Runs `send` in the next sync round, after the publisher pass, so the round stays the only
    /// moment this Mac writes to iCloud; with no round coming it runs at once. Returns or throws
    /// that send's own result. A caller cancelled while it waits gets `CancellationError` and its
    /// send does not run (one already started is not recalled). `stop()` fails what still waits
    /// the same way; a poller stopped for the account runs it (`roundsEnded`).
    func sendWithRound(_ send: @escaping @Sendable () async throws -> Void) async throws {
        guard roundIsComing, !stopped else { return try await send() }
        let entry = RoundSend(send)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                entry.waiter = continuation
                roundSends.append(entry)
            }
        } onCancel: {
            entry.cancelled.withLock { $0 = true }
            Task { @MainActor [weak self] in self?.failRoundSends { $0 === entry } }
        }
    }

    /// Runs what waited for this round, oldest first; each caller gets its own send's result.
    private func runRoundSends() async {
        let batch = roundSends
        roundSends = []
        for entry in batch {
            let result: Result<Void, any Error>
            if stopped || entry.cancelled.withLock({ $0 }) {
                result = .failure(CancellationError())
            } else {
                do { result = .success(try await entry.send()) } catch { result = .failure(error) }
            }
            entry.waiter?.resume(with: result)
        }
    }

    /// Fails the waiting sends that match with `CancellationError`, without running them.
    private func failRoundSends(where matches: (RoundSend) -> Bool = { _ in true }) {
        let failed = roundSends.filter(matches)
        roundSends.removeAll(where: matches)
        for entry in failed { entry.waiter?.resume(throwing: CancellationError()) }
    }

    /// The poller stopped while this controller lives on (the account gate closed): no round is
    /// coming, so what waited for one runs now, as any send does with no round coming. It fails at
    /// the closed gate without a request, and its caller hears the account's own error.
    private func roundsEnded() {
        guard !stopped, !roundSends.isEmpty else { return }
        let previous = roundSendDrain
        roundSendDrain = Task { [weak self] in
            await previous?.value
            await self?.runRoundSends()
        }
    }

    /// Waits for an in-flight phone wake send (tests).
    func waitForPhoneWake() async { await phoneWakeTask?.value }

    /// Waits for an in-flight wake-subscription check (tests).
    func waitForPhoneWakeSubscription() async { await phoneWakeSubscriptionTask?.value }

    func stop() {
        stopped = true
        failRoundSends()
        account?.stop()
        inbound?.stop()
        handoff?.stop()
        phoneWakeTask?.cancel()
        phoneWakeSubscriptionTask?.cancel()
        loop?.cancel()
        publicationHydration?.cancel()
        offerReconcile?.cancel()
        triggers.finish()
    }

    /// Stops accepting work and drains finite writers before their directory can go away.
    func close() async {
        stop()
        await onShutdownDrain?()
        await account?.close()
        await inbound?.close()
        await loop?.value
        await publicationHydration?.value
        await offerReconcile?.value
        await roundSendDrain?.value
        await syncNowTask?.value
        _ = await passTail?.value
    }

    isolated deinit { stop() }

    private func observe() {
        guard !stopped, let model else { return }
        let previous = observedInputs
        let current = withObservationTracking {
            model.librarySyncPublicationInputs()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.stopped else { return }
                // Observation is one-shot even when only normalized byte counts changed.
                self.observe()
                self.observedChangeCount += 1
            }
        }
        observedInputs = current
        if let previous, previous != current { enqueueTrigger() }
    }

    /// Publishes `available` offers, one run at a time; a request that arrives during a run makes
    /// it repeat, so bursts coalesce. A run that could not publish everything is repeated by the
    /// next sync round.
    private func scheduleOfferReconcile() {
        guard !stopped, let service = inbound?.service else { return }
        guard offerReconcile == nil else {
            offerReconcileRequested = true
            return
        }
        // An idle round, with the store unchanged since a reconcile that published everything,
        // has nothing new to offer. The refresh interval still re-checks what the store cannot
        // report: a prepared file that vanished from disk, and a pre-upload skip that expired.
        let stamp = offerReconcileStamp()
        if let stamp, let last = lastOfferReconcile, last.succeeded, last.stamp == stamp,
           last.startedAt.duration(to: now()) < Self.offerReconcileRefresh { return }
        offerReconcile = Task { [weak self] in
            var succeeded = false
            let startedAt = self?.now()
            repeat {
                self?.offerReconcileRequested = false
                self?.offerReconcileRuns += 1
                succeeded = await service.reconcileAvailable()
            } while self?.offerReconcileRequested == true && !Task.isCancelled
            if let self {
                self.lastOfferReconcile = stamp.flatMap { stamp in
                    startedAt.map { (stamp: stamp, succeeded: succeeded, startedAt: $0) }
                }
                self.offerReconcile = nil
            }
        }
    }

    /// What a reconcile's result depends on besides the clock: the store's saves, and the poller
    /// (a restart after an account change re-learns the server's offers).
    private func offerReconcileStamp() -> OfferReconcileStamp? {
        guard let store = model?.store, let inbound else { return nil }
        return OfferReconcileStamp(generation: store.changeGeneration, lifecycle: inbound.lifecycle)
    }

    /// One pass at a time: an edit and a sync round never publish the same diff twice.
    private func runPass(includesStats: Bool) async -> Bool {
        guard !stopped else { return true }
        let previous = passTail
        let task = Task { @MainActor [weak self] in
            _ = await previous?.value
            return await self?.performPass(includesStats: includesStats) ?? true
        }
        passTail = task
        return await task.value
    }

    private func performPass(includesStats: Bool) async -> Bool {
        guard !stopped, let model, !model.isClosingTemporaryState else { return true }
        // Paused for the account: nothing to send, and nothing to report as a failure.
        if let account, !account.gate.isOpen { return true }
        lastPassStartedAt = now()
        do {
            let report = try await publisher.sync(includesStats: includesStats)
            lastReport = report
            // What this pass diffed but iCloud did not acknowledge (conflicts and retries).
            let unsent = max(0, report.pushed - report.acknowledged)
            updateActivity {
                $0.recordSend(acknowledged: report.acknowledged, unsent: unsent,
                              publicationCompleted: report.publicationCompleted, at: Date())
                $0.publication = report.publication
                $0.publicationOwner = account?.approvedPublicationOwner
            }
            // Offers follow the same triggers as state (the queue and the prepared set) but run on
            // their own task: the media service serializes behind an upload in flight, and a long
            // upload must not hold up state publishing.
            scheduleOfferReconcile()
            lastFailure = nil
            passCount += 1
            return true
        } catch {
            lastFailure = String(describing: error)
            // A closed gate reports itself (the Sync card); only a new kind of failure is an error.
            if !Self.isPause(error) {
                if let safeFailure = Self.safePublishFailure(error) {
                    librarySyncLog.error("Library publish failed \(safeFailure, privacy: .public)")
                }
                // A thrown pass reports no count, so the card names none.
                updateActivity { $0.recordSendFailure(unsent: nil) }
            }
            return false
        }
    }

    /// Omits recognized cancellations. A mapped number alone cannot identify a cancellation.
    /// All other public details use fixed categories and bounded codes.
    static func safePublishFailure(_ error: Error) -> String? {
        if error is CancellationError { return nil }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled: return nil
            case .timedOut: return "category=url.timedOut"
            case .cannotFindHost: return "category=url.cannotFindHost"
            case .cannotConnectToHost: return "category=url.cannotConnectToHost"
            case .networkConnectionLost: return "category=url.networkConnectionLost"
            case .notConnectedToInternet: return "category=url.notConnectedToInternet"
            case .secureConnectionFailed: return "category=url.secureConnectionFailed"
            default: return "category=url.other"
            }
        }
        let bridged = error as NSError
        if bridged.domain == NSCocoaErrorDomain, bridged.code == NSUserCancelledError {
            return nil
        }
        if let cloudError = error as? CKError {
            guard cloudError.code != .operationCancelled else { return nil }
            return "category=cloudkit code=\(cloudError.code.rawValue)"
        }
        if let accountError = error as? WiltedMacLibraryAccountError {
            switch accountError {
            case .notApproved: return "category=ownerVerification.notApproved"
            }
        }
        if let bindingError = error as? LocalLibraryAccountBindingError {
            switch bindingError {
            case .unhashedToken, .corrupt: return "category=ownerVerification.binding"
            case .invalidState(_): return "category=ownerVerification.binding"
            }
        }
        if error is TransportThrottled { return "category=transport.throttled" }
        if let transportError = error as? LibraryTransportError {
            switch transportError {
            case .staleStagedBatch: return "category=transport.staleBatch"
            case .superseded: return "category=transport.superseded"
            case .sendBlockedByConflicts(count: _): return "category=transport.conflicts"
            case .notebookTombstoneResurrection: return "category=transport.tombstone"
            case .ownershipViolation(_): return "category=transport.ownership"
            case .transport(_): return "category=transport.failure"
            }
        }
        if let mapperError = error as? LibraryRecordMapperError {
            switch mapperError {
            case .invalidRecordName(_): return "category=mapper.invalidRecordName"
            case .wrongZone(_): return "category=mapper.wrongZone"
            case .missingPayload(_): return "category=mapper.missingPayload"
            case .payloadTooLarge(_): return "category=mapper.payloadTooLarge"
            case .malformedPayload(recordName: _, reason: _): return "category=mapper.malformedPayload"
            case .identityMismatch(_): return "category=mapper.identityMismatch"
            case .missingBaseEntry(_): return "category=mapper.missingBaseEntry"
            case .missingVersion: return "category=mapper.missingVersion"
            }
        }
        if let storeError = error as? LocalLibraryStoreError {
            switch storeError {
            case .immutableRevision(_, site: _): return "category=localStore.immutableRevision"
            case .revisionBelongsToDifferentItem: return "category=localStore.revisionMismatch"
            case .invalidPreparationStatus(_), .invalidPodcastState(_): return "category=localStore.invalidState"
            case .migrationPreflightFailed(_): return "category=localStore.migrationPreflight"
            case .invalidWorkTicketTransition(from: _, to: _): return "category=localStore.workTicketTransition"
            case .invalidFeedAutomationPolicy(_): return "category=localStore.automationPolicy"
            case .incompatibleStoreVersion(_): return "category=localStore.incompatibleVersion"
            case .migrationRequired(fromVersion: _): return "category=localStore.migrationRequired"
            case .migrationFailedRestored(backupURL: _, reason: _): return "category=localStore.migrationFailedRestored"
            case .migrationRestoreFailed(backupURL: _, reason: _): return "category=localStore.migrationRestoreFailed"
            case .statisticsRebuildInProgress: return "category=localStore.busy"
            }
        }
        if error is DecodingError { return "category=coding.decode" }
        if error is EncodingError { return "category=coding.encode" }
        if error is CocoaError { return "category=cocoa.other" }
        guard let cloudError = error as? CloudKitSyncError else { return "category=other" }
        switch cloudError {
        case let .cloudKit(code, _):
            guard (-1_000_000...1_000_000).contains(code) else { return "category=mapped code=unknown" }
            return "category=mapped code=\(code)"
        case .accountChanged, .quarantined: return "category=ownerVerification"
        case .cancelled: return nil
        case .serverRecordChanged: return "category=cloudkit.conflict"
        case .stateCorrupt: return "category=localState.corrupt"
        case .operationInProgress: return "category=transport.inProgress"
        case .invalidRecordIdentity: return "category=mapper.invalidRecordIdentity"
        case .invalidZone(_): return "category=mapper.invalidZone"
        case .unsupportedRecordType(_): return "category=mapper.unsupportedRecordType"
        case .missingField(_): return "category=mapper.missingField"
        case .invalidField(_): return "category=mapper.invalidField"
        case .assetUnavailable(_): return "category=media.assetUnavailable"
        case .assetCopyFailed(_): return "category=media.assetCopyFailed"
        }
    }

    /// Writes the model's activity only when it changed, so an idle round wakes no view.
    private func updateActivity(_ change: (inout WiltedMacLibrarySyncActivity) -> Void) {
        guard let model else { return }
        var next = model.librarySyncActivity
        change(&next)
        if next != model.librarySyncActivity { model.librarySyncActivity = next }
    }

    /// A rate limit or an account hold: each has its own status, so neither is a send failure.
    static func isPause(_ error: any Error) -> Bool {
        error is TransportThrottled || isAccountPause(error)
    }

    /// A call refused or superseded by the account gate; the account status reports it.
    static func isAccountPause(_ error: any Error) -> Bool {
        error is WiltedMacLibraryAccountError || (error as? LibraryTransportError) == .superseded
    }
}
#endif

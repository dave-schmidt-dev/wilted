import CloudKit
import Foundation
import OSLog
import WiltedCloudKit
import WiltedDomain
import WiltedLibrary

/// `LibraryTransport` over one `CKSyncEngine` in `WiltedLibraryZone`.
///
/// The engine's serialized state is the change token: it is provisional until the caller
/// commits it after its store has applied the batch, and a token that differs from the live
/// engine's position rebuilds the engine from that token. When the server reports the zone
/// or the state missing (a Development reset) the state is discarded and the library is
/// refetched from nothing. Account changes are quarantined through `CloudKitAccountOwnership`.
public actor CloudKitLibraryTransport: LibraryTransport {
    let headlineProjectionGate = CloudKitHeadlineProjectionGate()
    public nonisolated let supportsHeadlineProjection = true
    public nonisolated let accountChanges: AsyncStream<CloudKitAccountChangeSignal>
    public nonisolated let deviceID: String
    public nonisolated let isLibraryWriter: Bool
    public nonisolated let notebookCloudWriteMode: NotebookCloudWriteMode
    public nonisolated let counters: CloudKitOperationCounters
    let mapper: LibraryRecordMapper

    enum Operation { case fetch, send }
    private let driverFactory: CloudKitEngineDriverFactory
    private let outbox: CloudKitLibraryOutbox
    /// Lists, saves and deletes database subscriptions; nil when no subscription store is configured.
    let subscriptionStore: (any CloudKitSubscriptionStore)?
    let sendDiagnosticSuppression: CloudKitSendDiagnostics.Suppression
    let log = Logger(subsystem: "com.zerodelta.wilted", category: "CloudKitLibraryTransport")
    var driver: any CloudKitEngineDriver
    var mainEpoch = 0
    var activeEpoch = -1
    private var consumer: Task<Void, Never>?
    /// Fetch position of the live engine; a differing `since` token rebuilds it.
    var enginePosition: Data?
    var resetCount = 0
    private var scanCount = 0
    var operationGenerationValue: UInt64 = 0
    var quarantined = false
    /// A review hold (`initialReviewHold`) outlives the owner seed; a reset clears it.
    private var reviewHeld: Bool
    /// Set until `seedKnownOwner(_:)`: nothing is looked up, sent or deleted, and account changes wait
    /// in `heldAccountChanges`, so no account can be adopted before the saved owner is known.
    private var awaitingOwnerSeed: Bool
    private var heldAccountChanges: [(CloudKitAccountChangeType, CloudKitAccountIdentity)] = []
    /// True while `seedKnownOwner` replays held changes; a change arriving then queues behind them
    /// so the replay can never run an older change after a newer one.
    private var replayingHeldAccountChanges = false
    var knownOwnerToken: String?
    var observedOwnerToken: String?
    /// Moves whenever the current account may have changed (an engine account event, an account
    /// reset or hold, a rebuilt engine, an authentication error, an activation). A live lookup is
    /// reused while this, the system notification count and its age allow (see `hasCurrentOwnerLookup`),
    /// so a steady account's reads and idle checks cost one CloudKit lookup per 15 minutes, not one
    /// per operation. Writes never reuse it (see `confirmOwnerBeforeSend`).
    var ownerLookupInvalidations: UInt64 = 0
    var confirmedOwnerLookup: OwnerLookupStamp?
    let accountObservation: CloudKitAccountChangeObservation
    var needsFetchRebuild = false
    var freshNilDriver: Bool
    var atomicHeadlinePublishRefused = false
    var operation: Operation?
    private var waiter: CheckedContinuation<Void, Error>?
    var fetchAcc = LibraryFetchAccumulator()
    private var sendAcc = LibrarySendAccumulator()
    var sendRecordErrors: [String: Error] = [:]
    var serverRecords: [String: CKRecord] = [:]
    /// Progress read history; cleared with `serverRecords` by `clearRecordCache()`.
    var progressReads = LibraryProgressReads()
    private var busy = false
    /// Devices and entries learned from fetched records, so targeted fetches know which names to ask for.
    var peers = LibraryPeerDirectory()
    var intentCache: [String: LibraryIntent] = [:]
    /// Outcomes already fetched; an outcome is immutable, so a cached one never needs refreshing.
    var outcomeCache: [String: IntentOutcome] = [:]
    /// Command batches in flight, joined by identical payloads; see `CloudKitLibraryTransport+Commands`.
    var commandFlights: [CommandFlightKey: CommandFlight] = [:]
    var nextCommandFlightID: UInt64 = 0
    /// Moves when a reset invalidates every command result an older batch was about to report.
    var commandEpoch: UInt64 = 0
    /// Ids a successful index save put in each index record, by record name. Only that save updates it.
    var confirmedIndexIDs: [String: Set<String>] = [:]
    /// The last read found no intent index for this device, so it is not asked for again until this
    /// device sends an intent (which creates it). A device that never sends one stops paying for it.
    var ownIntentIndexMissing = false
    var consecutiveDirectoryFailures = 0
    var directoryRecordPresent = false
    var lastObservedOfferGeneration: UInt64?
    var cachedOffers: [LibraryMediaOffer] = []
    var phoneWake = PhoneWakeState()
    var phoneWakeSubscription = PhoneWakeSubscriptionState()
    var clock: @Sendable () -> Date = { Date() }
    /// Ages the reusable account lookup; keeps counting during sleep and ignores wall-clock changes.
    var monotonicNow: @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    /// Seconds without upload or download progress before a media transfer is abandoned.
    let mediaWatchdogInterval: TimeInterval
    private var gate: [CheckedContinuation<Void, Never>] = []
    private let accountContinuation: AsyncStream<CloudKitAccountChangeSignal>.Continuation
    public internal(set) var provisionalFetchToken: LibraryChangeToken?
    public private(set) var committedFetchToken: LibraryChangeToken?
    public private(set) var committedSentToken: LibraryChangeToken?

    /// `driver` must have been built from `state`; `driverFactory` rebuilds it for a different token or a reset.
    public init(deviceID: String, isLibraryWriter: Bool, driver: any CloudKitEngineDriver,
                driverFactory: @escaping CloudKitEngineDriverFactory, outbox: CloudKitLibraryOutbox,
                state: LibraryChangeToken? = nil, knownOwnerToken: String? = nil, initialReviewHold: Bool = false,
                awaitingOwnerSeed: Bool = false,
                mapper: LibraryRecordMapper = LibraryRecordMapper(),
                mediaWatchdogInterval: TimeInterval = 300,
                counters: CloudKitOperationCounters? = nil,
                notebookCloudWriteMode: NotebookCloudWriteMode = .localOnly,
                subscriptionStore: (any CloudKitSubscriptionStore)? = nil,
                accountNotifications: NotificationCenter = .default) throws {
        let opCounters = counters ?? CloudKitOperationCounters()
        let diagnosticSuppression = (driver as? CountingEngineDriver)?.sendDiagnosticSuppression ?? .init()
        self.counters = opCounters
        self.sendDiagnosticSuppression = diagnosticSuppression
        self.mediaWatchdogInterval = mediaWatchdogInterval
        self.deviceID = deviceID
        self.isLibraryWriter = isLibraryWriter
        self.notebookCloudWriteMode = notebookCloudWriteMode
        self.subscriptionStore = subscriptionStore
        self.driverFactory = { state in
            let inner = try driverFactory(state)
            // A pre-wrapped driver already counts sends and suppresses its own repeated throws.
            // The transport suppresses event reports separately, even across driver replacement.
            if let counting = inner as? CountingEngineDriver { return counting }
            return CountingEngineDriver(inner: inner, counters: opCounters, outbox: outbox, mapper: mapper,
                                        sendDiagnosticSuppression: diagnosticSuppression)
        }
        if let counting = driver as? CountingEngineDriver {
            self.driver = counting
        } else {
            self.driver = CountingEngineDriver(inner: driver, counters: opCounters, outbox: outbox, mapper: mapper,
                                                sendDiagnosticSuppression: diagnosticSuppression)
        }
        self.outbox = outbox
        self.mapper = mapper
        self.knownOwnerToken = knownOwnerToken
        self.quarantined = initialReviewHold || awaitingOwnerSeed
        self.reviewHeld = initialReviewHold
        self.awaitingOwnerSeed = awaitingOwnerSeed
        self.freshNilDriver = state == nil
        self.enginePosition = try Self.stateData(state)
        self.committedFetchToken = state
        (accountChanges, accountContinuation) = AsyncStream<CloudKitAccountChangeSignal>.makeStream()
        accountObservation = CloudKitAccountChangeObservation(center: accountNotifications)
        Task { [weak self] in await self?.startConsuming() }
    }

    /// Engine events are buffered by the driver, so starting after `init` loses none.
    private func startConsuming() {
        if consumer == nil { consumer = consume(driver, epoch: mainEpoch) }
    }

    // MARK: LibraryTransport

    public func operationGeneration() async -> UInt64 { operationGenerationValue }
    public func verifiedOwnerToken() async -> String? { observedOwnerToken }
    public func verifyOwner() async throws {
        await acquire()
        defer { release() }
        do { try await observeCurrentOwner(generation: operationGenerationValue) }
        catch { throw failure(error) }
    }
    public func isQuarantined() -> Bool { quarantined }
    /// `async` so a direct call never resolves to the protocol's no-op default (async overloads win in async code).
    public func expireOwnerLookup() async { invalidateOwnerLookup() }

    public func setClock(_ clock: @escaping @Sendable () -> Date) { self.clock = clock }
    func setMonotonicClock(_ now: @escaping @Sendable () -> ContinuousClock.Instant) { monotonicNow = now }

    /// Exposes a Sendable snapshot of CloudKit operation counters for diagnostics and status lines.
    public func operationSummary() async -> CloudKitOperationSummary { counters.summary() }

    public func push(changes: [PendingLibraryChange]) async throws -> LibraryPushResult {
        guard isLibraryWriter else { throw LibraryTransportError.ownershipViolation("\(deviceID) may not write library state") }
        let rejectedNotebookChanges = changes.filter {
            if case .notebookEntry = $0.change { return notebookCloudWriteMode == .localOnly }
            return false
        }
        let admittedChanges = changes.filter {
            if case .notebookEntry = $0.change { return notebookCloudWriteMode == .development }
            return true
        }
        let localOnlyFailures = rejectedNotebookChanges.map {
            LibraryPushFailure(key: $0.key, disposition: .terminal)
        }
        await acquire()
        defer { release() }
        guard !quarantined else { throw CloudKitSyncError.quarantined }
        guard !admittedChanges.isEmpty else { return LibraryPushResult(failures: localOnlyFailures) }
        let generation = operationGenerationValue
        let owner = observedOwnerToken
        do {
            try await driver.ensureZone()
            try verifyFetchContext(generation: generation, owner: owner)
            let bases = try await baseRecords(for: admittedChanges)
            try verifyFetchContext(generation: generation, owner: owner)
            var saves: [CKRecord] = [], deletes: [CKRecord.ID] = []
            var sent: [PendingLibraryChange] = [], failures = localOnlyFailures
            for pending in admittedChanges {
                let existing = bases[mapper.recordID(for: pending.key).recordName]
                if case .notebookEntry = pending.change {
                    if pending.baseVersion == 0 {
                        if let existing {
                            failures.append(conflict(pending.key, existing))
                            continue
                        }
                    } else {
                        guard let existing, let version = LibraryRecordMapper.version(of: existing) else {
                            failures.append(LibraryPushFailure(key: pending.key, disposition: .terminal))
                            continue
                        }
                        guard version == pending.baseVersion else {
                            failures.append(conflict(pending.key, existing))
                            continue
                        }
                    }
                } else if let server = existing, let version = LibraryRecordMapper.version(of: server), version > pending.baseVersion,
                          pending.baseVersion > 0 {
                    failures.append(conflict(pending.key, server))
                    continue
                }
                do {
                    switch try mapper.operation(for: pending.change, existing: existing) {
                    case let .save(record): saves.append(record)
                    case let .delete(id): deletes.append(id)
                    }
                    sent.append(pending)
                } catch {
                    failures.append(LibraryPushFailure(key: pending.key, disposition: .retryable))
                }
            }
            guard !sent.isEmpty else { return LibraryPushResult(failures: failures) }
            let acc = try await runSend(saves: saves, deletes: deletes)
            try verifyFetchContext(generation: generation, owner: owner)
            if acc.zoneMissing {
                return LibraryPushResult(failures: failures + sent.map { LibraryPushFailure(key: $0.key, disposition: .retryable) })
            }
            var acknowledged: [LibraryAcknowledgement] = []
            for pending in sent {
                let id = mapper.recordID(for: pending.key).recordName
                if let version = acc.saved[id] {
                    acknowledged.append(.init(key: pending.key, version: version))
                } else if acc.deleted.contains(id) {
                    acknowledged.append(.init(key: pending.key, version: deletionVersion(pending.key, floor: pending.baseVersion)))
                } else if let failed = acc.failed[id] {
                    if failed.disposition == .conflict, let server = failed.server { failures.append(conflict(pending.key, server)) }
                    else { failures.append(.init(key: pending.key, disposition: failed.disposition == .conflict ? .retryable : failed.disposition)) }
                } else {
                    failures.append(.init(key: pending.key, disposition: .retryable))
                }
            }
            return LibraryPushResult(token: acc.state.map(Self.token), acknowledged: acknowledged, failures: failures)
        } catch { throw failure(error) }
    }

    public func publish(_ record: DevicePlaybackPosition, as channel: PlaybackChannel) async throws {
        try await CloudKitOperationContext.$caller.withValue(.handoff) {
            guard record.deviceID == deviceID else {
                throw LibraryTransportError.ownershipViolation("\(deviceID) may not write records for \(record.deviceID)")
            }
            let id = try mapper.recordID(playback: record, channel: channel).recordName
            try await write(name: id, conflictIsSuccess: false) { try self.mapper.record(playback: record, channel: channel, existing: $0) }
            peers.note(device: record.deviceID, entry: record.entryID)
        }
    }

    /// One write for all of a moment's playback records: now-playing and progress go up together.
    public func publish(_ records: [(record: DevicePlaybackPosition, channel: PlaybackChannel)]) async throws {
        try await CloudKitOperationContext.$caller.withValue(.handoff) {
            for item in records where item.record.deviceID != deviceID {
                throw LibraryTransportError.ownershipViolation("\(deviceID) may not write records for \(item.record.deviceID)")
            }
            let items = try records.map { item in
                (name: try mapper.recordID(playback: item.record, channel: item.channel).recordName, item: item)
            }
            try await writeMany(items.map { entry in
                (name: entry.name, build: { base in
                    try self.mapper.record(playback: entry.item.record, channel: entry.item.channel, existing: base)
                })
            })
            for item in records {
                peers.note(device: item.record.deviceID, entry: item.record.entryID)
            }
        }
    }

    public func commitFetchedState(_ token: LibraryChangeToken?) async throws {
        guard !quarantined else { throw CloudKitSyncError.quarantined }
        guard token == provisionalFetchToken || token == committedFetchToken else { throw CloudKitSyncError.stateCorrupt }
        committedFetchToken = token
    }

    public func commitSentState(_ token: LibraryChangeToken?) async throws {
        guard !quarantined else { throw CloudKitSyncError.quarantined }
        committedSentToken = token
    }

    /// Ends the hold of `awaitingOwnerSeed` once the saved owner is known: `token` is the owner the
    /// first account must match, or nil when none is saved (the first account seen is adopted). Account
    /// changes that arrived meanwhile are resolved against it, in order. Later calls do nothing.
    public func seedKnownOwner(_ token: String?) async {
        guard awaitingOwnerSeed else { return }
        awaitingOwnerSeed = false
        knownOwnerToken = token
        quarantined = reviewHeld
        replayingHeldAccountChanges = true
        while !heldAccountChanges.isEmpty {
            let (changeType, identity) = heldAccountChanges.removeFirst()
            await handleAccountChange(changeType, identity)
        }
        replayingHeldAccountChanges = false
    }

    /// Records `token` as the owner when the transport knows none yet: the controller has just bound
    /// it from its own account check (first owner of an empty library, or an approved review) before
    /// this transport resolved any account. The next operation looks the account up again and
    /// quarantines a different one instead of adopting it. A transport that already knows an owner,
    /// or still waits for its seed, keeps what it has.
    public func bindKnownOwner(_ token: String) async {
        guard !awaitingOwnerSeed, knownOwnerToken == nil else { return }
        knownOwnerToken = token
        invalidateOwnerLookup()
    }

    /// Re-enables operations once the owner has reviewed an account change. `knownOwner` is the owner
    /// the controller has just persisted, or nil when the next account seen becomes the owner.
    public func resetAfterAccountChange(knownOwner: String? = nil) async {
        operationGenerationValue &+= 1
        invalidateOwnerLookup()
        finish(.failure(LibraryTransportError.superseded))
        knownOwnerToken = knownOwner
        observedOwnerToken = nil
        needsFetchRebuild = true
        freshNilDriver = false
        enginePosition = nil
        committedFetchToken = nil
        clearRecordCache()
        clearCommandState()
        peers = LibraryPeerDirectory()
        consecutiveDirectoryFailures = 0
        lastObservedOfferGeneration = nil
        cachedOffers = []
        atomicHeadlinePublishRefused = false
        await driver.resetZoneBootstrap()
        reviewHeld = false
        quarantined = awaitingOwnerSeed
    }

    // MARK: Device records

    /// Every device record and intent, read by a throwaway engine with no state so it sees the
    /// whole zone. Only `discoverPeers()` uses it: polling reads named records instead.
    func scan() async throws -> LibraryFetchAccumulator {
        await acquire()
        defer { release() }
        guard !quarantined else { throw CloudKitSyncError.quarantined }
        do {
            let scanDriver = try driverFactory(nil)
            scanCount += 1
            let scanEpoch = -scanCount - 1
            let task = consume(scanDriver, epoch: scanEpoch)
            defer { task.cancel() }
            defer { Task { await scanDriver.cancelOperations() } }
            try await scanDriver.ensureZone()
            return try await CloudKitOperationContext.$caller.withValue(.scan) {
                try await runFetch(on: scanDriver, epoch: scanEpoch)
            }
        } catch { throw failure(error) }
    }

    /// Saves several records in one send. A record the server holds a newer copy of is rebuilt on that
    /// copy and sent again, once; playback records are replaced by the next publish, so a record
    /// still conflicting after that is reported as not acknowledged.
    func writeMany(_ items: [(name: String, build: (CKRecord?) throws -> CKRecord)]) async throws {
        guard !items.isEmpty else { return }
        let generation = operationGenerationValue
        let owner = observedOwnerToken
        await acquire()
        defer { release() }
        guard !quarantined else { throw CloudKitSyncError.quarantined }
        do {
            try verifyFetchContext(generation: generation, owner: owner)
            var bases: [String: CKRecord] = [:]
            for item in items { bases[item.name] = serverRecords[item.name] }
            var remaining = items
            for _ in 1...2 {
                try await driver.ensureZone()
                try verifyFetchContext(generation: generation, owner: owner)
                let acc = try await runSend(saves: try remaining.map { try $0.build(bases[$0.name]) }, deletes: [])
                try verifyFetchContext(generation: generation, owner: owner)
                var retry: [(name: String, build: (CKRecord?) throws -> CKRecord)] = []
                for item in remaining where acc.saved[item.name] == nil {
                    if let failed = acc.failed[item.name] {
                        guard failed.disposition == .conflict else {
                            if let recordError = sendRecordErrors[item.name] {
                                throw recordError
                            }
                            throw LibraryTransportError.transport("save failed: \(failed.disposition.rawValue)")
                        }
                        bases[item.name] = failed.server
                    } else if acc.zoneMissing {
                        bases[item.name] = nil
                    }
                    retry.append(item)
                }
                if retry.isEmpty { return }
                remaining = retry
            }
            if let recordError = sendRecordErrors[remaining[0].name] {
                throw recordError
            }
            throw LibraryTransportError.transport("record \(remaining[0].name) was not acknowledged")
        } catch { throw failure(error) }
    }

    func write(name: String, conflictIsSuccess: Bool, context: (UInt64, String?)? = nil,
               build: (CKRecord?) throws -> CKRecord) async throws {
        await acquire()
        defer { release() }
        guard !quarantined else { throw CloudKitSyncError.quarantined }
        let (generation, owner) = context ?? (operationGenerationValue, observedOwnerToken)
        do {
            try verifyFetchContext(generation: generation, owner: owner)
            var base = serverRecords[name]
            for _ in 1...2 {
                try await driver.ensureZone()
                try verifyFetchContext(generation: generation, owner: owner)
                let acc = try await runSend(saves: [try build(base)], deletes: [])
                try verifyFetchContext(generation: generation, owner: owner)
                if acc.saved[name] != nil { return }
                if let failed = acc.failed[name] {
                    guard failed.disposition == .conflict else {
                        if let recordError = sendRecordErrors[name] {
                            throw recordError
                        }
                        throw LibraryTransportError.transport("save failed: \(failed.disposition.rawValue)")
                    }
                    if conflictIsSuccess { return }
                    base = failed.server
                    continue
                }
                if acc.zoneMissing { base = nil }
            }
            if let recordError = sendRecordErrors[name] {
                throw recordError
            }
            throw LibraryTransportError.transport("record \(name) was not acknowledged")
        } catch { throw failure(error) }
    }

    // MARK: Engine plumbing

    /// Sends `saves` and `deletes` through the engine. With `atomic`, they go as one request that
    /// CloudKit applies entirely or not at all (see `CloudKitEngineDriver.sendChangesAtomically`);
    /// the caller must have checked `driver.supportsAtomicSend`.
    ///
    /// A batch passes the `clearance` its one fresh account lookup earned, so its requests share that
    /// lookup and each is still checked, synchronously, against the generation and owner it captured.
    func runSend(saves: [CKRecord], deletes: [CKRecord.ID], atomic: Bool = false,
                 clearance provided: SendClearance? = nil) async throws -> LibrarySendAccumulator {
        let generation: UInt64, owner: String?
        let clearance: SendClearance
        if let provided {
            (generation, owner, clearance) = (provided.generation, provided.owner, provided)
        } else {
            (generation, owner) = (operationGenerationValue, observedOwnerToken)
            // One fresh account lookup per send; the checks after it are synchronous and request-free.
            clearance = try await confirmOwnerBeforeSend(generation: generation, owner: owner)
        }
        outbox.set(saves)
        defer { outbox.clear() }
        sendAcc = LibrarySendAccumulator()
        sendRecordErrors.removeAll()
        operation = .send
        activeEpoch = mainEpoch
        defer { operation = nil; activeEpoch = -1 }
        let target = driver
        await target.addPendingRecordZoneChanges(saves.map { .saveRecord($0.recordID) } + deletes.map { .deleteRecord($0) })
        try requireClearance(clearance)
        // The submission task re-checks the clearance before calling the engine. A change announced
        // after that cannot be stopped in app code: CloudKit sends under the account current at submission.
        let saveIDs = saves.map(\.recordID)
        do {
            try await wait(clearance: clearance) {
                if atomic { try await target.sendChangesAtomically(saves: saveIDs, deletes: deletes) }
                else { try await target.sendChanges() }
            }
        } catch where Self.isServerReset(error) { sendAcc.zoneMissing = true }
        try verifyFetchContext(generation: generation, owner: owner)
        if sendAcc.zoneMissing {
            log.notice("Library zone missing while sending; discarding engine state")
            try await resetAfterServerReset()
        } else {
            notePhoneWake(saved: saves, deleted: deletes, result: sendAcc)
        }
        return sendAcc
    }

    func wait(clearance: SendClearance? = nil, _ body: @escaping @Sendable () async throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            waiter = continuation
            Task {
                do {
                    if let clearance { try self.requireClearance(clearance) }
                    try await body()
                } catch { self.finish(.failure(error)) }
            }
        }
    }

    private func finish(_ result: Result<Void, Error>) {
        guard let pending = waiter else { return }
        waiter = nil
        pending.resume(with: result)
    }

    func replaceDriver(state: Data?) async throws {
        let replacement = try driverFactory(state)
        // An event the old engine had not yet delivered is lost with it, so the next check looks again.
        invalidateOwnerLookup()
        consumer?.cancel()
        await driver.cancelOperations()
        driver = replacement
        mainEpoch += 1
        enginePosition = state
        freshNilDriver = state == nil
        needsFetchRebuild = false
        clearRecordCache()
        consumer = consume(replacement, epoch: mainEpoch)
    }

    func resetAfterServerReset() async throws {
        resetCount += 1
        counters.recordEngineRebuild(.serverReset)
        try await replaceDriver(state: nil)
        clearCommandState()
        await driver.resetZoneBootstrap()
        committedFetchToken = nil
        provisionalFetchToken = nil
        consecutiveDirectoryFailures = 0
        lastObservedOfferGeneration = nil
        cachedOffers = []
    }

    private nonisolated func consume(_ target: any CloudKitEngineDriver, epoch: Int) -> Task<Void, Never> {
        Task { [weak self] in
            for await event in await target.events { await self?.handle(event, epoch: epoch) }
        }
    }

    func acquire() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { gate.append($0) }
    }

    func release() {
        if gate.isEmpty { busy = false } else { gate.removeFirst().resume() }
    }

    func failure(_ error: Error) -> Error {
        if Self.isAccountError(error) { invalidateOwnerLookup() }
        if quarantined { return CloudKitSyncError.accountChanged }
        if error is LibraryTransportError || error is LibraryRecordMapperError { return error }
        return CloudKitSyncError.map(error)
    }

    // MARK: Events

    private func handle(_ event: CloudKitEngineEvent, epoch: Int) async {
        if case let .accountChanged(changeType, identity) = event {
            invalidateOwnerLookup()
            if epoch == mainEpoch {
                if awaitingOwnerSeed || replayingHeldAccountChanges {
                    heldAccountChanges.append((changeType, identity))
                }
                else { await handleAccountChange(changeType, identity) }
            }
            return
        }
        if epoch == mainEpoch, !quarantined,
           case let .sent(_, failed, _, failedDeletes) = event,
           let summary = CloudKitSendDiagnostics.eventSummary(failedSaves: failed, failedDeletes: failedDeletes) {
            CloudKitSendDiagnostics.log(
                summary, source: .event, logger: log, suppression: sendDiagnosticSuppression
            )
        }
        guard epoch == activeEpoch, !quarantined else { return }
        switch event {
        case let .stateUpdated(data):
            guard !data.isEmpty else { return }
            if operation == .fetch { fetchAcc.state = data } else { sendAcc.state = data }
        case let .fetched(modifications, deletions):
            guard operation == .fetch else { return }
            ingest(modifications, deletions)
        case .fetchCompleted:
            if operation == .fetch {
                if let error = fetchAcc.error { finish(.failure(error)) }
                else { finish(.success(())) }
            }
        case let .sent(saved, failed, deleted, failedDeletes):
            guard operation == .send else { return }
            recordSent(saved, failed.map { ($0.record.recordID, $0.error) }, deleted, failedDeletes)
        case .sendCompleted:
            if operation == .send { finish(.success(())) }
        default: break
        }
    }

    func handleAccountChange(_ changeType: CloudKitAccountChangeType, _ identity: CloudKitAccountIdentity) async {
        switch CloudKitAccountOwnership.resolve(changeType: changeType, identity: identity, recordedOwnerToken: knownOwnerToken) {
        case let .adopt(token):
            knownOwnerToken = token
            observedOwnerToken = token
            accountContinuation.yield(.ownershipAdopted(token: token))
        case .confirmed:
            observedOwnerToken = knownOwnerToken
            accountContinuation.yield(.ownershipConfirmed)
        case .quarantine:
            operationGenerationValue &+= 1
            invalidateOwnerLookup()
            observedOwnerToken = nil
            needsFetchRebuild = true
            freshNilDriver = false
            quarantined = true
            await driver.resetZoneBootstrap()
            clearRecordCache()
            clearCommandState()
            peers = LibraryPeerDirectory()
            enginePosition = nil
            finish(.failure(CloudKitSyncError.accountChanged))
            accountContinuation.yield(.quarantineRequired(changeType))
        }
    }

    private func recordSent(_ saved: [CKRecord], _ failed: [(CKRecord.ID, Error)], _ deleted: [CKRecord.ID],
                            _ failedDeletes: [CKRecord.ID: CKError]) {
        for record in saved {
            serverRecords[record.recordID.recordName] = record
            sendAcc.saved[record.recordID.recordName] = LibraryRecordMapper.version(of: record) ?? Self.nowMicros
        }
        for id in deleted { sendAcc.deleted.insert(id.recordName); serverRecords[id.recordName] = nil }
        for (id, error) in failed + failedDeletes.map({ ($0.key, $0.value as Error) }) {
            sendRecordErrors[id.recordName] = error
            let ckError = error as? CKError
            if ckError?.code == .unknownItem, failedDeletes[id] != nil {
                // The server says it is already gone, so the cached copy goes too.
                sendAcc.deleted.insert(id.recordName); serverRecords[id.recordName] = nil; continue
            }
            if Self.isServerReset(error) { sendAcc.zoneMissing = true; continue }
            if Self.isAccountError(error) { // The account may have changed: ask again, and keep the edit.
                invalidateOwnerLookup()
                sendAcc.failed[id.recordName] = (.retryable, nil)
                continue
            }
            if let server = ckError?.serverRecord, ckError?.code == .serverRecordChanged {
                serverRecords[id.recordName] = server
                sendAcc.failed[id.recordName] = (.conflict, server)
                continue
            }
            let retryable: Set<CKError.Code> = [.requestRateLimited, .serviceUnavailable, .networkFailure, .networkUnavailable,
                                                .zoneBusy, .batchRequestFailed, .operationCancelled]
            sendAcc.failed[id.recordName] = (ckError.map { retryable.contains($0.code) } == true ? .retryable : .terminal, nil)
        }
    }

    // MARK: Helpers

    private static var nowMicros: UInt64 { UInt64(Date().timeIntervalSince1970 * 1_000_000) }

    /// A deletion carries no server timestamp, so it is stamped with the local clock but never
    /// below what this transport has seen for the key, keeping versions increasing per key.
    func deletionVersion(_ key: LibraryRecordKey, floor: UInt64) -> UInt64 {
        let seen = serverRecords[mapper.recordID(for: key).recordName].flatMap(LibraryRecordMapper.version(of:)) ?? 0
        return max(Self.nowMicros, seen + 1, floor + 1)
    }

    private func conflict(_ key: LibraryRecordKey, _ server: CKRecord) -> LibraryPushFailure {
        guard case let .library(change)? = try? mapper.decode(server), let version = LibraryRecordMapper.version(of: server) else {
            return LibraryPushFailure(key: key, disposition: .retryable)
        }
        serverRecords[server.recordID.recordName] = server
        return LibraryPushFailure(key: key, disposition: .conflict, server: VersionedLibraryChange(version: version, change: change))
    }

    /// The server's current record for every pending change that updates one, from the cache
    /// when it is still at the base version and from the server otherwise. A record the server
    /// no longer has (after a reset) is simply absent, so the change is written as new.
    private func baseRecords(for changes: [PendingLibraryChange]) async throws -> [String: CKRecord] {
        var found: [String: CKRecord] = [:]
        var missing: [CKRecord.ID] = []
        let (generation, owner, epoch) = (operationGenerationValue, observedOwnerToken, commandEpoch)
        for pending in changes {
            let isNotebook: Bool
            if case .notebookEntry = pending.change { isNotebook = true } else { isNotebook = false }
            guard pending.baseVersion > 0 || isNotebook else { continue }
            if case .slotRemoved = pending.change { continue }
            let id = mapper.recordID(for: pending.key)
            if let cached = serverRecords[id.recordName], LibraryRecordMapper.version(of: cached) == pending.baseVersion {
                found[id.recordName] = cached
            } else { missing.append(id) }
        }
        for start in stride(from: 0, to: missing.count, by: 100) {
            let chunk = Array(missing[start..<min(start + 100, missing.count)])
            for record in try await driver.fetchRecordsIfPresent(chunk, desiredKeys: nil) { found[record.recordID.recordName] = record }
        }
        // A reset during the reads left these copies from the old account or zone: do not cache them.
        // A server reset keeps the generation but bumps the command epoch.
        try verifyFetchContext(generation: generation, owner: owner)
        guard epoch == commandEpoch else { throw LibraryTransportError.superseded }
        for (name, record) in found { serverRecords[name] = record }
        return found
    }
}

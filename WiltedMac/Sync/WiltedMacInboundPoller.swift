import Foundation
import OSLog
import WiltedDomain
import WiltedLibrary

private let pollerLog = Logger(subsystem: "com.zerodelta.wilted", category: "MacInboundPoller")

/// The Mac's sync round, run by its one `SyncTick` (30 s, `SyncCadence.tickInterval`): it reads
/// follower intents, every device's playback records and the device directory as one batch
/// (`LibraryTransport.poll`), hands the whole read to `onRead` before applying the intents (the
/// device handshake: link new devices, mark new requests received), hands the records to
/// `onDeviceRecords` (where the Mac adopts the phone's positions), and then
/// runs `publishRound`, the Mac's own batched writes (library state, statistics, the playing
/// checkpoint), so a round is one read and the few writes that are due, never a request per loop.
///
/// Every read is by record name; a cycle never scans the zone. The one scan is `discover`, run at
/// startup (retried until it succeeds) and again every `rediscoverEveryCycles` cycles while no other
/// device is known, or every `rediscoverEveryCyclesWithPeers` once one is, which teaches the
/// transport the device and entry names to ask for. Nothing in the background is faster than the
/// tick, and a Mac Play press makes no read of its own. `pollNow()` runs a cycle on demand
/// and joins one already running.
actor WiltedMacInboundPoller {
    static let pollInterval: Duration = .seconds(SyncCadence.tickInterval)
    static let rediscoverEveryCycles = SyncCadence.rediscoverEveryCycles
    static let rediscoverEveryCyclesWithPeers = SyncCadence.rediscoverEveryCyclesWithPeers

    typealias Sleep = @Sendable (Duration) async throws -> Void
    /// The round's first error (discovery or the read), or nil when the round's reads succeeded.
    typealias RoundFinished = @Sendable ((any Error)?) async -> Void
    typealias RoundRead = @Sendable (LibraryPollResult) async -> Void

    private let transport: any LibraryTransport
    private let sink: any LibraryIntentSink
    private let deviceID: String?
    private let gate: TransportGate?
    private let discover: (@Sendable () async throws -> Void)?
    private let onRead: RoundRead?
    private let onDeviceRecords: (@Sendable (LibraryDeviceRecords) async -> Void)?
    private let publishRound: (@Sendable () async -> Void)?
    private let maintenance: (@Sendable () async -> Void)?
    private let onStop: (@Sendable () async -> Void)?
    private let onRoundFinished: RoundFinished?
    private let sleep: Sleep
    private let clock: @Sendable () -> Date
    private var tick: SyncTick?
    private var lifecycleGeneration: UInt64 = 0
    private var inFlight: Task<Void, Never>?
    private var discovered = false
    private(set) var cycleCount = 0
    private(set) var lastFailure: String?
    private(set) var latestDeviceRecords = LibraryDeviceRecords()

    /// - Parameters:
    ///   - deviceID: this Mac, to tell its own records from a peer's when choosing how often to rescan.
    ///   - gate: the device's shared gate; a closed gate holds the whole tick until its retry time.
    ///   - onRead: the round's read, before its intents are applied.
    ///   - publishRound: the Mac's own writes for this round, run after the reads.
    ///   - onRoundFinished: told how the round's reads went, for the Sync card.
    init(
        transport: any LibraryTransport,
        sink: any LibraryIntentSink,
        deviceID: String? = nil,
        gate: TransportGate? = nil,
        discover: (@Sendable () async throws -> Void)? = nil,
        onRead: RoundRead? = nil,
        onDeviceRecords: (@Sendable (LibraryDeviceRecords) async -> Void)? = nil,
        publishRound: (@Sendable () async -> Void)? = nil,
        maintenance: (@Sendable () async -> Void)? = nil,
        onStop: (@Sendable () async -> Void)? = nil,
        onRoundFinished: RoundFinished? = nil,
        clock: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) }
    ) {
        self.onRoundFinished = onRoundFinished
        self.clock = clock
        self.transport = transport
        self.sink = sink
        self.deviceID = deviceID
        self.gate = gate
        self.discover = discover
        self.onRead = onRead
        self.onDeviceRecords = onDeviceRecords
        self.publishRound = publishRound
        self.maintenance = maintenance
        self.onStop = onStop
        self.sleep = sleep
    }

    /// Starts the tick; the first round runs at once. Calling it again while running does nothing.
    func start() async {
        guard tick == nil else { return }
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        let sleep = sleep
        let tick = SyncTick(gate: gate, clock: clock, sleep: { try await sleep(.seconds($0)) }, round: { [weak self] _ in
            await self?.pollFromTick(generation: generation)
        })
        self.tick = tick
        await tick.start()
        if lifecycleGeneration != generation { await tick.stop() }
    }

    func stop() async {
        lifecycleGeneration &+= 1
        let stopping = tick
        tick = nil
        await stopping?.stop()
        await onStop?()
        // SyncTick deliberately lets a round finish. Its maintenance can still
        // write accounting, so shutdown must join it before the root is removed.
        await inFlight?.value
    }

    var isRunning: Bool { tick != nil }

    private func pollFromTick(generation: UInt64) async {
        guard lifecycleGeneration == generation, tick != nil else { return }
        await pollNow()
    }

    /// A refresh the person asked for: a round now, the timer restarted from it, nothing sent while
    /// the gate is closed.
    func refreshNow() async -> SyncTick.RefreshOutcome? { await tick?.refreshNow() }

    /// Runs a cycle now. A call made while a cycle is running waits for that cycle instead of
    /// queueing another, so a burst of callers costs one round.
    func pollNow() async {
        if let inFlight {
            await inFlight.value
            return
        }
        let task = Task { await self.cycle() }
        inFlight = task
        await task.value
        inFlight = nil
    }

    /// Whether any device other than this Mac has published, so the costly scan can be rare.
    private var knowsAPeer: Bool {
        (latestDeviceRecords.nowPlaying + latestDeviceRecords.progress).contains { $0.record.deviceID != deviceID }
    }

    private func cycle() async {
        var failure: String?
        var firstError: (any Error)?
        var received = 0
        var scanned = false
        let every = knowsAPeer ? Self.rediscoverEveryCyclesWithPeers : Self.rediscoverEveryCycles
        let rediscoverDue = discovered && cycleCount % every == 0
        if !discovered || rediscoverDue, let discover {
            do {
                try await discover()
                if !discovered { pollerLog.notice("Peer discovery finished") }
                discovered = true
                scanned = true
            } catch {
                failure = "discovery: \(error)"
                firstError = error
            }
        }
        do {
            let polled = try await transport.poll([.intents, .deviceRecords, .deviceDirectory])
            received = polled.intents.count
            await onRead?(polled)
            for intent in polled.intents {
                do { try await sink.receive(intent) } catch {
                    pollerLog.error("Intent \(intent.id, privacy: .public) was not applied: \(String(describing: error), privacy: .public)")
                }
            }
            if let records = polled.records {
                latestDeviceRecords = records
                await onDeviceRecords?(records)
            }
        } catch {
            failure = failure ?? "poll: \(error)"
            firstError = firstError ?? error
        }
        await publishRound?()
        await maintenance?()
        cycleCount += 1
        await onRoundFinished?(firstError)
        // A failure repeats every cycle while offline, so only a change is logged. A closed gate is
        // reported by its own status, not once per cycle here.
        if let failure, failure != lastFailure, !failure.contains("throttled until") {
            pollerLog.error("Poll failed: \(failure, privacy: .public)")
        }
        lastFailure = failure
        // One line per round, so the request rate can be read from the unified log.
        pollerLog.notice("Sync round \(self.cycleCount): intents \(received), scan \(scanned ? "yes" : "no", privacy: .public), \(failure == nil ? "ok" : "failed", privacy: .public)")
    }
}

/// Everything the Mac needs to answer media intents: the ledger, the media service and the
/// poller, started and stopped together. Owned by the sync controller.
@MainActor
final class WiltedMacInboundRuntime {
    let ledger: WiltedMacIntentLedger
    let service: WiltedMacMediaService
    let links: WiltedMacDeviceLinks
    let lanServer: WiltedMacLANMediaServer?
    private let transport: any LibraryTransport
    private let deviceID: String?
    private let gate: TransportGate?
    private let discover: (@Sendable () async throws -> Void)?
    private let onDeviceRecords: (@Sendable (LibraryDeviceRecords) async -> Void)?
    private let maintenance: (@Sendable () async -> Void)?
    private let beforePollerStart: (@Sendable () async -> Void)?
    private let onPollerStop: (@Sendable () async -> Void)?
    private let onRoundFinished: WiltedMacInboundPoller.RoundFinished?
    private let now: @Sendable () -> Date
    private var startup: Task<Void, Never>?
    private var shutdown: Task<Void, Never>?
    private(set) var poller: WiltedMacInboundPoller?
    /// Called in `stop()` the moment the poller is gone and no round is coming, whoever stopped it
    /// (the controller, or the account gate closing), so nothing is left waiting for a round.
    var onRoundsEnded: (@MainActor () -> Void)?
    /// Bumped on every start and stop, so a read that spans one can tell it is stale.
    private(set) var lifecycle = 0

    init(
        source: any WiltedMacReadyAudioSource,
        transport: any LibraryTransport,
        directory: URL,
        deviceID: String? = nil,
        gate: TransportGate? = nil,
        accountGate: WiltedMacLibraryAccountGate? = nil,
        keyStore: (any LANKeyStore)? = nil,
        lanServer: (any LANMediaServing)? = nil,
        preferences: WiltedMacLANPreferences? = nil,
        discover: (@Sendable () async throws -> Void)? = nil,
        onDeviceRecords: (@Sendable (LibraryDeviceRecords) async -> Void)? = nil,
        maintenance: (@Sendable () async -> Void)? = nil,
        beforePollerStart: (@Sendable () async -> Void)? = nil,
        onPollerStop: (@Sendable () async -> Void)? = nil,
        onRoundFinished: WiltedMacInboundPoller.RoundFinished? = nil,
        onDevicesChange: WiltedMacDeviceLinks.OnChange? = nil,
        preuploadLimit: Int = 0,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.onRoundFinished = onRoundFinished
        self.now = now
        self.transport = transport
        self.deviceID = deviceID
        self.gate = gate
        self.discover = discover
        self.onDeviceRecords = onDeviceRecords
        self.maintenance = maintenance
        self.beforePollerStart = beforePollerStart
        self.onPollerStop = onPollerStop
        ledger = WiltedMacIntentLedger(fileURL: directory.appendingPathComponent("intent-ledger.json"), now: now)
        let links = WiltedMacDeviceLinks(
            transport: transport, macDeviceID: deviceID, now: now,
            onChange: onDevicesChange, preferences: preferences)
        self.links = links
        service = WiltedMacMediaService(
            source: source, transport: transport,
            accountingURL: directory.appendingPathComponent("media-accounting.json"),
            now: now,
            preuploadLimit: preuploadLimit,
            sleep: sleep,
            reportRequest: { intent, stage, detail in await links.record(intent, stage: stage, detail: detail) },
            queueURL: directory.appendingPathComponent("media-upload-queue.json")
        )
        // Without an account gate (tests, fixtures) there is no owner to bind keys to: no LAN server.
        self.lanServer = accountGate.map { accountGate in WiltedMacLANMediaServer(
            readySource: source,
            accountGate: accountGate,
            links: links,
            deviceID: deviceID,
            ownerTokenProvider: { await transport.verifiedOwnerToken() },
            keyStore: keyStore,
            preferences: preferences ?? WiltedMacLANPreferences(),
            server: lanServer
        ) }
    }

    /// Applies the intent and waits for what it queued; an id already recorded is skipped. A
    /// failure is logged: `admit` throws it for the intent sink, which retries next round.
    nonisolated func consume(_ intent: LibraryIntent) async {
        do { try await admit(intent)?.value } catch {
            pollerLog.error("Intent \(intent.id, privacy: .public) was not applied: \(String(describing: error), privacy: .public)")
        }
    }

    /// Applies the intent without waiting for an upload, so the round goes on reading. Nil when the
    /// id was already recorded.
    ///
    /// A `mediaCached` ack is accepted durably first, then its id is recorded, then a sweep is
    /// queued and returned: a crash between the two writes replays the ack, which is skipped as
    /// already accepted. Throws when the ack or the ledger write failed, so the sink releases the
    /// intent and the next round retries it.
    @discardableResult
    nonisolated func admit(_ intent: LibraryIntent) async throws -> Task<Void, Never>? {
        if case .requestMedia = intent.action {
            return await admitQueued(intent, to: service.uploadQueue)
        }
        if case .mediaCached = intent.action {
            if await ledger.contains(intent.id) { return nil }
            try await service.accept(intent)
            guard try await ledger.recordIfNew(intent.id) else { return nil }
            return await service.scheduleSweep()
        }
        do {
            guard try await ledger.recordIfNew(intent.id) else { return nil }
        } catch {
            pollerLog.error("Intent \(intent.id, privacy: .public) was not recorded and is not applied: \(String(describing: error), privacy: .public)")
            return nil
        }
        return await service.enqueue(intent)
    }

    /// Queues a media request durably before the ledger records it, so a crash between the two
    /// writes loses nothing: the next launch replays the queue and records what it holds. An id the
    /// ledger already has is served only if the queue still holds it (a crash after both writes, or
    /// a quit before it was served).
    private nonisolated func admitQueued(_ intent: LibraryIntent, to queue: WiltedMacMediaUploadQueue) async -> Task<Void, Never>? {
        if await ledger.contains(intent.id) { return await queue.resume(intent.id) }
        let task: Task<Void, Never>
        do {
            task = try await queue.admit(intent)
        } catch {
            pollerLog.error("Intent \(intent.id, privacy: .public) was not queued and is not applied: \(String(describing: error), privacy: .public)")
            return nil
        }
        do { _ = try await ledger.recordIfNew(intent.id) } catch {
            pollerLog.error("Intent \(intent.id, privacy: .public) is queued but was not recorded: \(String(describing: error), privacy: .public)")
        }
        return task
    }

    /// Replays the upload queue: records the ids it holds, so a request that outlived a crash before
    /// its ledger write is not served again when the server hands it over, then starts each upload.
    func resumeQueuedRequests() async {
        let queue = service.uploadQueue
        for intent in await queue.queuedIntents {
            do { _ = try await ledger.recordIfNew(intent.id) } catch {
                pollerLog.error("Queued intent \(intent.id, privacy: .public) was not recorded: \(String(describing: error), privacy: .public)")
            }
        }
        await queue.resumeAll()
    }

    /// The handshake half of a round, before its intents are applied: links devices from the
    /// directory, the intents and the playback records, marks each new media request `received`,
    /// and writes the links that changed (none in an idle round).
    nonisolated func noteRound(_ polled: LibraryPollResult) async {
        try? await lanServer?.updateDirectory(polled.directory)
        await links.noteDirectory(polled.directory)
        var devices = polled.intents.map(\.deviceID)
        if let records = polled.records { devices += (records.nowPlaying + records.progress).map(\.record.deviceID) }
        await links.noteDevices(devices)
        var fresh: [LibraryIntent] = []
        let cutoff = now().addingTimeInterval(-WiltedMacMediaService.maximumIntentAge)
        for intent in polled.intents where intent.createdAt >= cutoff {
            guard case .requestMedia = intent.action else { continue }
            let queued = await service.uploadQueue.contains(intent.id)
            if await !ledger.contains(intent.id) && !queued { fresh.append(intent) }
        }
        await links.noteReceived(fresh)
        await links.flush()
    }

    /// Starts the tick; intents reach `sink`, which routes media intents to `consume`. `publishRound`
    /// is the Mac's own batched writes, run in every round after the reads. A start after a `stop()`
    /// in the same launch (the iCloud account gate closing and reopening) waits for that shutdown,
    /// then lets ahead-of-time uploads run again before the first round.
    @discardableResult
    func start(sink: any LibraryIntentSink, publishRound: (@Sendable () async -> Void)? = nil) -> Task<Void, Never>? {
        guard poller == nil else { return nil }
        let service = service
        let poller = WiltedMacInboundPoller(
            transport: transport, sink: sink, deviceID: deviceID, gate: gate, discover: discover,
            onRead: { [weak self] polled in await self?.noteRound(polled) },
            onDeviceRecords: onDeviceRecords, publishRound: publishRound,
            // Queued behind any upload rather than awaited, so a long upload never holds up a round.
            maintenance: maintenance ?? { await service.scheduleSweep() }, onStop: onPollerStop,
            onRoundFinished: onRoundFinished
        )
        self.poller = poller
        lifecycle += 1
        let beforePollerStart = beforePollerStart
        let previousShutdown = shutdown
        let lanServer = lanServer
        let task = Task {
            await previousShutdown?.value
            guard !Task.isCancelled else { return }
            // The previous shutdown stopped pre-upload; a stop that follows this start joins this
            // task before it drains, so it sets the mark again.
            await service.resumePreupload()
            await self.resumeQueuedRequests()
            await beforePollerStart?()
            guard !Task.isCancelled else { return }
            await lanServer?.start()
            await poller.start()
        }
        startup = task
        return task
    }

    @discardableResult
    func stop() -> Task<Void, Never>? {
        guard let poller else { return shutdown }
        self.poller = nil
        lifecycle += 1
        onRoundsEnded?()
        let startup = startup
        startup?.cancel()
        let service = service
        let lanServer = lanServer
        let task = Task {
            // Stop promptly, then settle a startup already suspended on an actor
            // or injected wait, and stop again to cover its last possible start.
            await poller.stop()
            await lanServer?.stop()
            await startup?.value
            await poller.stop()
            await lanServer?.stop()
            // Rounds no longer wait on uploads and sweeps, so shutdown joins them here: they can
            // still write accounting. A wait for iCloud throttling ends first, as a failed request.
            await service.drainEndingThrottleWaits()
        }
        shutdown = task
        return task
    }

    func close() async {
        await stop()?.value
        await lanServer?.stop()
    }

    /// Drops direct download capabilities for one device ("Stop direct downloads for this iPhone").
    func stopDirectDownloads(for deviceID: String) async {
        await lanServer?.stopDirectDownloads(for: deviceID)
    }

    /// Removes one linked device and immediately stops its LAN access after the cloud delete succeeds.
    func removeDevice(_ deviceID: String) async throws {
        try await links.removeDevice(deviceID)
        await lanServer?.removeDevice(deviceID)
    }

    /// A snapshot of ahead-of-time media uploads and queued requests.
    func mediaActivity() async -> WiltedMacMediaActivity {
        var snapshot = await service.activitySnapshot()
        snapshot.requestsQueued = await service.uploadQueue.queuedCount
        return snapshot
    }
}

import Foundation
import WiltedCloudKit
import WiltedDomain
import WiltedLibrary

/// Outcome of one `sync()` pass, for status surfaces and tests.
struct LibraryPublishReport: Sendable, Equatable {
    var isEnabled = true
    var pushed = 0
    var acknowledged = 0
    var conflicts = 0
    var retryable = 0
    var terminal = 0
    var intentsDelivered = 0
    var intentFailures = 0
    var statsPublished = false
    var statsFailures = 0
    var publication: LibraryPublication?
    /// This pass sent and durably completed an author receipt, rather than hydrating history.
    var publicationCompleted = false

    static let disabled = Self(isEnabled: false)
}

struct WiltedMacNotebookWriteAuthority: Sendable {
    let ownerToken: String?
    let serverVersion: UInt64
    let hasPendingMutation: Bool
    let serverEntry: LibraryNotebookEntry?
}

/// Exact inputs to `LibraryStateSnapshot.replicatedContent`; transient playback readout is not
/// replicated and deliberately does not invalidate this value.
private struct LibraryStateProjectionInputs: Sendable, Equatable {
    var feeds: [LibrarySource]
    var episodes: [LibraryEntry]
    var queue: [ItemID]
    var listening: [ListeningRecord]
    var notebookEntries: [LibraryNotebookEntry]

    init(_ state: LibraryStateSnapshot) {
        feeds = state.feeds
        episodes = state.episodes
        queue = state.queue
        listening = state.listening
        notebookEntries = state.notebookEntries
    }
}

/// Publishes the Mac's library state through a `LibraryTransport` and, unless the Mac's sync round
/// already reads intents (`relaysIntents` false), relays inbound intents.
///
/// A pass touches the server only when something changed: state when the diff is not empty,
/// statistics when a metric moved. An edit (a Keep, a reorder) runs a state-only pass at once; the
/// statistics ride the next sync round, so a playing Mac's listening time never wakes the publisher.
///
/// It never writes playback records: `HandoffCoordinator` (driven by `WiltedMacHandoffController`)
/// is the only writer of the Mac's NowPlaying and Progress, so an epoch is never published twice.
///
/// `WiltedMacLibraryRuntimeSelection` decides whether a publisher exists: by default in a live
/// build, on `WILTED_LIBRARY_SYNC=1` anywhere. The publisher is the library's single writer, so it seeds its per-record base versions from the server on the
/// first pass, then sends only what `LibraryStateDiffer` reports as changed.
actor WiltedMacLibraryPublisher {
    static let environmentKey = WiltedMacLibraryRuntimeSelection.environmentKey

    /// True only when the environment forces the publisher on (`WILTED_LIBRARY_SYNC` exactly `1`).
    /// Whether it runs without the flag is the runtime selection's call, not this one's.
    static func isEnabled(in environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        WiltedMacLibraryRuntimeSelection.override(in: environment) == .on
    }

    /// The least time between two automatic headline catalog publishes. The catalog changes every few
    /// minutes while its feeds are only checked every 15, so a change waits for the next send instead
    /// of re-sending the whole catalog on every 30 s round. Owner actions and the first publish skip it.
    static let headlineCatalogMinimumSpacing: TimeInterval = 15 * 60

    nonisolated let isEnabled: Bool
    private let source: any LibraryStateSource
    private let transport: any LibraryTransport
    private let sink: any LibraryIntentSink
    private var published: LibrarySnapshot?
    private var versions: [LibraryRecordKey: UInt64] = [:]
    /// The fetch position `published` was seeded at; saved with the baseline so a relaunch resumes there.
    private var baselineToken: LibraryChangeToken?
    /// The playback pairs last written with the baseline; a pass saves again only when they change.
    private var savedPlaybackPairs: Set<LibraryPlaybackPair>?
    private var nextLocalSeq: UInt64 = 1
    private var deliveredIntentIDs = Set<String>()
    private let statsProvider: (@Sendable () async -> LifetimeStatistics?)?
    private let showStartOffsetsProvider: (@Sendable () async -> [String: LibraryShowStartOffset]?)?
    private let showPlaybackSpeedsProvider: (@Sendable () async -> [String: LibraryShowPlaybackSpeed]?)?
    private let relaysIntents: Bool
    private let clock: @Sendable () -> Date
    private var publishedStats: LibraryStats?
    private let publicationStore: WiltedMacLibraryPublicationStore?
    private let approvedOwner: (@Sendable () async -> String?)?
    private let headlineProjectionProvider: (@MainActor @Sendable () -> LibraryHeadlineProjection?)?
    private let notebookAcknowledged: (@Sendable (LibraryNotebookEntry, UInt64, String?) async -> Void)?
    /// Counts owner actions on the catalog; a count the publisher has not yet served skips the spacing.
    private let headlinePublishNowProvider: (@MainActor @Sendable () -> UInt64)?
    private var servedHeadlinePublishNow: UInt64 = 0
    /// In memory only: a new launch publishes its first catalog change at once.
    private var lastHeadlinePublishAt: Date?
    private var lastHeadlineProjection: LibraryHeadlineProjection?
    private var hasLoadedHeadlineProjection = false
    private let deviceID: String
    private let operationID: @Sendable () -> String
    private let onPendingPublicationAcknowledged: (@Sendable () -> Void)?
    private var epoch: UInt64 = 0
    /// Owner-controlled generation for every change to the acknowledged local baseline.
    private var publishedBaselineGeneration: UInt64 = 0
    private var cachedProjectionInputs: LibraryStateProjectionInputs?
    private var cachedReplicatedContent: LibrarySnapshot?
    private var cachedDiffInputs: LibraryStateProjectionInputs?
    private var cachedDiffBaselineGeneration: UInt64?
    private var cachedDiff: [LibraryChange]?
    private(set) var replicatedContentBuildCount = 0
    private(set) var replicatedContentReuseCount = 0
    private(set) var stateDiffBuildCount = 0
    private(set) var stateDiffReuseCount = 0
    private var inFlight = false
    private var envelope: WiltedMacLibraryPublicationEnvelope?

    private struct Context: Sendable {
        var epoch: UInt64
        var owner: String?
        var generation: UInt64
    }

    init(
        source: any LibraryStateSource,
        transport: any LibraryTransport,
        sink: any LibraryIntentSink,
        isEnabled: Bool = true,
        statsProvider: (@Sendable () async -> LifetimeStatistics?)? = nil,
        showStartOffsetsProvider: (@Sendable () async -> [String: LibraryShowStartOffset]?)? = nil,
        showPlaybackSpeedsProvider: (@Sendable () async -> [String: LibraryShowPlaybackSpeed]?)? = nil,
        relaysIntents: Bool = true,
        clock: @escaping @Sendable () -> Date = { Date() },
        publicationStore: WiltedMacLibraryPublicationStore? = nil,
        deviceID: String = "mac",
        approvedOwner: (@Sendable () async -> String?)? = nil,
        headlineProjectionProvider: (@MainActor @Sendable () -> LibraryHeadlineProjection?)? = nil,
        headlinePublishNowProvider: (@MainActor @Sendable () -> UInt64)? = nil,
        notebookAcknowledged: (@Sendable (LibraryNotebookEntry, UInt64, String?) async -> Void)? = nil,
        operationID: @escaping @Sendable () -> String = { UUID().uuidString },
        onPendingPublicationAcknowledged: (@Sendable () -> Void)? = nil
    ) {
        self.relaysIntents = relaysIntents
        self.source = source
        self.transport = transport
        self.sink = sink
        self.isEnabled = isEnabled
        self.statsProvider = statsProvider
        self.showStartOffsetsProvider = showStartOffsetsProvider
        self.showPlaybackSpeedsProvider = showPlaybackSpeedsProvider
        self.clock = clock
        self.publicationStore = publicationStore
        self.deviceID = deviceID
        self.approvedOwner = approvedOwner
        self.headlineProjectionProvider = headlineProjectionProvider
        self.headlinePublishNowProvider = headlinePublishNowProvider
        self.notebookAcknowledged = notebookAcknowledged
        self.operationID = operationID
        self.onPendingPublicationAcknowledged = onPendingPublicationAcknowledged
    }

    /// One publish-then-relay pass. Returns `.disabled` without touching the source or
    /// transport when the feature flag is off.
    func sync(includesStats: Bool = true) async throws -> LibraryPublishReport {
        guard isEnabled else { return .disabled }
        guard !inFlight else { throw LibraryTransportError.superseded }
        inFlight = true
        defer { inFlight = false }
        let context = try await captureContext()
        var report = LibraryPublishReport()
        if let publicationStore, let owner = context.owner, envelope == nil {
            let loaded = try await publicationStore.load(owner: owner)
            try await verify(context)
            envelope = loaded
        }
        let state = try await source.currentState()
        try await verify(context)
        let pendingPublicationID = envelope?.pending?.id
        try await publishState(state, context: context, into: &report)
        if report.publicationCompleted, let pendingPublicationID,
           envelope?.pending == nil, envelope?.fulfilled?.id == pendingPublicationID {
            onPendingPublicationAcknowledged?()
            librarySyncLog.notice("Previously pending library update acknowledged")
        }
        try await syncHeadlineProjection(context: context)
        if includesStats { try await publishStats(context: context, into: &report) }
        if relaysIntents { try await relayIntents(context: context, into: &report) }
        await saveBaselineIfPlaybackPairsChanged(context: context)
        try await verify(context)
        report.publication = envelope?.fulfilled
        return report
    }

    /// Writes the bulletin channel under the same account hold as every other send: nothing goes out
    /// unless the approved owner and transport generation are unchanged from start to finish.
    func publishBulletins(_ bulletins: LibraryBulletins) async throws {
        let context = try await captureContext()
        try await transport.publishBulletins(bulletins)
        try await verify(context)
    }

    /// Lets the transport save the single phone wake record if its pacer says one is due, under the
    /// same account hold as every other send.
    func sendPhoneWakeIfDue() async throws {
        let context = try await captureContext()
        try await transport.sendPhoneWakeIfDue(now: clock())
        try await verify(context)
    }

    /// Lets the transport keep the one wake-record subscription under the same account hold as
    /// every other send. Returns true once the transport has ensured it for this launch.
    func ensurePhoneWakeSubscription() async throws -> Bool {
        let context = try await captureContext()
        let ensured = await transport.ensurePhoneWakeSubscription()
        try await verify(context)
        return ensured
    }

    /// The channel as last published, or nil; read under the same hold.
    func fetchBulletins() async throws -> LibraryBulletins? {
        let context = try await captureContext()
        let value = try await transport.fetchBulletins()
        try await verify(context)
        return value
    }

    /// Publishes the Mac-owned story cards and Save/mute state under the library account hold.
    func publishHeadlineProjection(_ projection: LibraryHeadlineProjection) async throws {
        let context = try await captureContext()
        try await transport.publishHeadlineProjection(projection)
        try await verify(context)
    }

    /// Reads the latest complete story projection while the library account remains verified.
    func fetchHeadlineProjection() async throws -> LibraryHeadlineProjection? {
        let context = try await captureContext()
        let value = try await transport.fetchHeadlineProjection()
        try await verify(context)
        return value
    }

    /// Uses the publisher's observed server version and refuses edits while
    /// this Mac has a different local value waiting for acknowledgement.
    func notebookWriteAuthority(for entryID: ItemID) async throws -> WiltedMacNotebookWriteAuthority {
        let context = try await captureContext()
        let baseline = try await seededBaseline(context: context)
        let state = try await source.currentState()
        let local = try state.replicatedContent()
        try await verify(context)
        let key = LibraryRecordKey(kind: .notebookEntry, id: entryID)
        let envelopeHasPending = envelope?.pending?.remaining.contains { $0.key == key } == true
        let localChanged = local.notebookEntries[entryID] != baseline.notebookEntries[entryID]
        return WiltedMacNotebookWriteAuthority(
            ownerToken: context.owner,
            serverVersion: versions[key] ?? 0,
            hasPendingMutation: envelopeHasPending || localChanged,
            serverEntry: baseline.notebookEntries[entryID]
        )
    }

    /// Loads only the approved owner's durable evidence; it never starts a cloud operation.
    func fulfilledPublication() async throws -> LibraryPublication? {
        guard let publicationStore else { return nil }
        let context = try await captureContext()
        guard let owner = context.owner else { return nil }
        let loaded = try await publicationStore.load(owner: owner)
        try await verify(context)
        return loaded.fulfilled
    }

    /// The transport's current operation generation, for fences outside the publisher.
    func currentOperationGeneration() async -> UInt64 { await transport.operationGeneration() }

    private func captureContext() async throws -> Context {
        let start = epoch
        let owner = await approvedOwner?()
        guard publicationStore == nil || owner != nil else { throw WiltedMacLibraryAccountError.notApproved }
        let generation = await transport.operationGeneration()
        guard epoch == start else { throw LibraryTransportError.superseded }
        return Context(epoch: start, owner: owner, generation: generation)
    }

    private func verify(_ context: Context) async throws {
        guard epoch == context.epoch else { throw LibraryTransportError.superseded }
        let owner = await approvedOwner?()
        guard epoch == context.epoch, owner == context.owner else { throw LibraryTransportError.superseded }
        let generation = await transport.operationGeneration()
        guard epoch == context.epoch, generation == context.generation else { throw LibraryTransportError.superseded }
    }

    /// Forgets what was published, so the next pass seeds its baseline from the account it now
    /// serves (Task 5.0). A pass suspended across the reset is superseded by the account gate.
    func resetForAccount() {
        epoch &+= 1
        envelope = nil
        published = nil
        publishedBaselineGeneration &+= 1
        versions = [:]
        baselineToken = nil
        savedPlaybackPairs = nil
        publishedStats = nil
        lastHeadlineProjection = nil
        hasLoadedHeadlineProjection = false
        lastHeadlinePublishAt = nil
        deliveredIntentIDs = []
        cachedProjectionInputs = nil
        cachedReplicatedContent = nil
        cachedDiffInputs = nil
        cachedDiffBaselineGeneration = nil
        cachedDiff = nil
    }

    /// Reads the server once for a new owner, then writes only when the Mac's durable catalog changes.
    private func syncHeadlineProjection(context: Context) async throws {
        guard transport.supportsHeadlineProjection, let headlineProjectionProvider else { return }
        // Read the owner-action count before the catalog, so an action after this read is never lost.
        let publishNow = await headlinePublishNowProvider?() ?? 0
        let local = await headlineProjectionProvider()
        try await verify(context)
        guard let local else { return }
        if !hasLoadedHeadlineProjection {
            lastHeadlineProjection = try await transport.fetchHeadlineProjection()
            try await verify(context)
            hasLoadedHeadlineProjection = true
        }
        guard lastHeadlineProjection != local else { return }
        // An automatic change stays pending until the spacing has passed; nothing else in the pass waits.
        if publishNow == servedHeadlinePublishNow, let last = lastHeadlinePublishAt,
           clock().timeIntervalSince(last) < Self.headlineCatalogMinimumSpacing { return }
        try await transport.publishHeadlineProjection(local)
        try await verify(context)
        lastHeadlineProjection = local
        lastHeadlinePublishAt = clock()
        servedHeadlinePublishNow = publishNow
    }

    // MARK: - State

    private func publishState(_ state: LibraryStateSnapshot, context: Context,
                              into report: inout LibraryPublishReport) async throws {
        let inputs = LibraryStateProjectionInputs(state)
        let current: LibrarySnapshot
        if cachedProjectionInputs == inputs, let cachedReplicatedContent {
            current = cachedReplicatedContent
            replicatedContentReuseCount += 1
        } else {
            current = try state.replicatedContent()
            cachedProjectionInputs = inputs
            cachedReplicatedContent = current
            replicatedContentBuildCount += 1
        }
        let baseline = try await seededBaseline(context: context)
        let changes: [LibraryChange]
        if let pending = envelope?.pending {
            changes = pending.remaining
        } else if cachedDiffInputs == inputs,
                  cachedDiffBaselineGeneration == publishedBaselineGeneration,
                  let cachedDiff {
            changes = cachedDiff
            stateDiffReuseCount += 1
        } else {
            let diff = LibraryStateDiffer.diff(from: baseline, to: current)
            changes = diff
            cachedDiffInputs = inputs
            cachedDiffBaselineGeneration = publishedBaselineGeneration
            cachedDiff = changes
            stateDiffBuildCount += 1
        }
        let newlySendableChanges = changes.filter { change in
            guard transport.notebookCloudWriteMode != .development else { return true }
            if case .notebookEntry = change { return false }
            return true
        }
        if publicationStore != nil, envelope?.pending == nil, !newlySendableChanges.isEmpty {
            var next = envelope!
            next.pending = WiltedMacLibraryPublicationPending(
                id: operationID(), writerDeviceID: deviceID,
                captured: newlySendableChanges, remaining: newlySendableChanges)
            try await persist(next, context: context)
        }
        if envelope?.pending?.contentAcknowledged == true {
            report.publicationCompleted = try await completePublication(context: context)
            return
        }
        var pending: [PendingLibraryChange] = []
        let outstandingChanges = envelope?.pending?.remaining ?? newlySendableChanges
        let sendableChanges = outstandingChanges.filter { change in
            guard transport.notebookCloudWriteMode != .development else { return true }
            if case .notebookEntry = change { return false }
            return true
        }
        for change in sendableChanges {
            pending.append(PendingLibraryChange(localSeq: nextLocalSeq, change: change,
                                                baseVersion: versions[change.key] ?? 0))
            nextLocalSeq += 1
        }
        report.pushed = pending.count
        guard !pending.isEmpty else { return }
        try await verify(context)
        let result = try await transport.push(changes: pending)
        try await verify(context)
        let changesByKey = Dictionary(pending.map { ($0.key, $0.change) }, uniquingKeysWith: { _, last in last })
        let failedKeys = Set(result.failures.map(\.key))
        let accepted = result.acknowledged.filter { changesByKey[$0.key] != nil && !failedKeys.contains($0.key) }
        var next = baseline
        var notebookAcks: [(LibraryNotebookEntry, UInt64)] = []
        for ack in accepted {
            versions[ack.key] = ack.version
            if let change = changesByKey[ack.key] {
                next = next.applying(change)
                if case let .notebookEntry(entry) = change { notebookAcks.append((entry, ack.version)) }
            }
        }
        published = next
        if !accepted.isEmpty { publishedBaselineGeneration &+= 1 }
        report.acknowledged = accepted.count
        for (entry, version) in notebookAcks {
            await notebookAcknowledged?(entry, version, context.owner)
            try await verify(context)
        }
        for failure in result.failures {
            switch failure.disposition {
            case .conflict:
                report.conflicts += 1
                if let server = failure.server { versions[failure.key] = server.version }
            case .retryable: report.retryable += 1
            case .terminal: report.terminal += 1
            }
        }
        if !accepted.isEmpty { await saveBaseline(next, context: context) }
        if var durable = envelope, var obligation = durable.pending {
            let acknowledged = Set(accepted.map(\.key))
            obligation.remaining.removeAll { acknowledged.contains($0.key) }
            if obligation.remaining.isEmpty, !result.failures.isEmpty {
                obligation.remaining = outstandingChanges // An unfulfilled result cannot discard its retry obligation.
            }
            obligation.contentAcknowledged = obligation.remaining.isEmpty && result.failures.isEmpty
            obligation.sentToken = result.token
            durable.pending = obligation
            try await persist(durable, context: context)
            if obligation.contentAcknowledged {
                report.publicationCompleted = try await completePublication(context: context)
                return
            }
        }
        try await transport.commitSentState(result.token)
        try await verify(context)
    }

    /// Durable retry obligation survives baseline adoption, token failure and receipt crash windows.
    private func completePublication(context: Context) async throws -> Bool {
        guard var next = envelope, var pending = next.pending, pending.contentAcknowledged else { return false }
        if pending.publishedAt == nil {
            try await verify(context)
            try await transport.commitSentState(pending.sentToken)
            try await verify(context)
            pending.publishedAt = clock()
            next.pending = pending
            envelope = next
        }
        try await persist(next, context: context)
        guard let receipt = try pending.receipt() else { return false }
        try await verify(context)
        try await transport.publishPublication(receipt)
        try await verify(context)
        next.pending = nil
        next.fulfilled = receipt
        try await persist(next, context: context)
        return true
    }

    private func persist(_ next: WiltedMacLibraryPublicationEnvelope, context: Context) async throws {
        guard let publicationStore else { return }
        try await verify(context)
        try await publicationStore.save(next)
        try await verify(context)
        envelope = next
    }

    /// A restarted publisher seeds from the server without treating that fetch as publication. It
    /// resumes from this account's saved baseline and fetches only the changes since its position;
    /// with none saved, a position the engine rejects, or a server reset, it reads the whole zone once.
    private func seededBaseline(context: Context) async throws -> LibrarySnapshot {
        if let published { return published }
        var saved: WiltedMacLibraryPublishedBaseline?
        if let publicationStore, let owner = context.owner {
            saved = await publicationStore.loadBaseline(owner: owner)
            try await verify(context)
        }
        let batch: LibraryChangeBatch
        do {
            batch = try await transport.fetchChanges(since: saved?.token)
        } catch CloudKitSyncError.stateCorrupt where saved != nil {
            librarySyncLog.warning("Saved library fetch position was rejected; reading the whole zone once")
            saved = nil
            batch = try await transport.fetchChanges(since: nil)
        }
        try await verify(context)
        let resumed = batch.provenance?.isFullBootstrap == true ? nil : saved
        // The pairs the whole-zone read would have taught the poller; a fresh seed learns them itself.
        if let resumed { await transport.track(pairs: Set(resumed.playbackPairs)) }
        var snapshot = resumed?.snapshot ?? LibrarySnapshot()
        var seededVersions = versions.merging(resumed?.versions ?? [:], uniquingKeysWith: max)
        for item in batch.changes.sorted(by: { $0.version < $1.version }) {
            snapshot = snapshot.applying(item.change)
            seededVersions[item.change.key] = max(seededVersions[item.change.key] ?? 0, item.version)
        }
        // The baseline and its position are saved together before the transport's position moves.
        baselineToken = batch.token
        await saveBaseline(snapshot, versions: seededVersions, context: context)
        try await transport.commitFetchedState(batch.token)
        try await verify(context)
        versions = seededVersions
        published = snapshot
        publishedBaselineGeneration &+= 1
        return snapshot
    }

    /// Saves what this Mac knows the server holds, with the position it was fetched at. Acknowledged
    /// pushes are saved too, in case a resumed fetch does not echo this Mac's own writes. A failed save
    /// leaves the older copy, which is still consistent with its own position, so it is only logged.
    /// A pair the poller learned mid-session (from a now-playing hint for an unchanged progress
    /// record) is not replayed by the next launch's fetch, so it is saved when the set changes. An
    /// idle pass compares sets in memory and writes nothing.
    private func saveBaselineIfPlaybackPairsChanged(context: Context) async {
        guard let published, baselineToken != nil, publicationStore != nil else { return }
        let pairs = Self.savablePairs(await transport.knownPlaybackPairs(), in: published)
        guard pairs != savedPlaybackPairs else { return }
        await saveBaseline(published, context: context)
    }

    /// Only pairs for entries in the library are kept: the Mac imports positions for its own
    /// entries, and an entry never leaves the snapshot (removal is a state), so the stored set is
    /// bounded by library entries times devices.
    static func savablePairs(_ pairs: Set<LibraryPlaybackPair>, in snapshot: LibrarySnapshot) -> Set<LibraryPlaybackPair> {
        pairs.filter { snapshot.entries[$0.entryID] != nil }
    }

    private func saveBaseline(_ snapshot: LibrarySnapshot, versions: [LibraryRecordKey: UInt64]? = nil,
                              context: Context) async {
        guard let publicationStore, let owner = context.owner, let baselineToken else { return }
        let pairs = Self.savablePairs(await transport.knownPlaybackPairs(), in: snapshot)
        guard (try? await verify(context)) != nil else { return }
        // Recorded even when the write fails, so a failing store is not retried on every pass.
        savedPlaybackPairs = pairs
        do {
            try await publicationStore.saveBaseline(.init(ownerToken: owner, token: baselineToken, snapshot: snapshot,
                                                          versions: versions ?? self.versions, playbackPairs: pairs))
        } catch {
            librarySyncLog.warning("Library baseline could not be saved; the next launch resumes from an older position")
        }
    }

    // MARK: - Statistics

    /// Publishes the lifetime statistics when a metric changed since the last acknowledged publish.
    /// A failure is counted and retried on the next pass; it never blocks state or intent relay.
    private func publishStats(context: Context, into report: inout LibraryPublishReport) async throws {
        guard let statsProvider, let lifetime = await statsProvider() else { return }
        try await verify(context)
        var next = LibraryStats(lifetime, updatedAt: clock())
        next.supportedIntentActions = transport.notebookCloudWriteMode == .development
            ? Self.supportedIntentActions
            : Self.supportedIntentActions.filter { $0 != "setNotebookEntry" }
        next.showStartOffsets = await showStartOffsetsProvider?()
        next.showPlaybackSpeeds = await showPlaybackSpeedsProvider?()
        try await verify(context)
        if let publishedStats {
            if publishedStats.hasSameMetrics(as: next) { return }
            // The listening clock moves on every round while audio plays; it goes up at most once
            // per `statsListeningPace`. Any other change (a new action, processed audio) goes at once.
            if Self.differsOnlyInListeningClock(publishedStats, next),
               let last = publishedStats.updatedAt, clock().timeIntervalSince(last) < Self.statsListeningPace {
                return
            }
        }
        do {
            try await transport.publishStats(next)
            try await verify(context)
            publishedStats = next
            report.statsPublished = true
        } catch {
            try await verify(context)
            report.statsFailures += 1
        }
    }

    /// The least time between two statistics writes that differ only in the listening clock.
    static let statsListeningPace: TimeInterval = 300

    /// True when `lhs` and `rhs` differ only in the totals that advance while audio plays: time
    /// saved by faster playback and confirmed ad time removed (both grow as the listener plays).
    static func differsOnlyInListeningClock(_ lhs: LibraryStats, _ rhs: LibraryStats) -> Bool {
        var a = lhs, b = rhs
        for field in [\LibraryStats.fasterPlaybackTimeSavedSeconds, \.confirmedAdTimeRemovedSeconds] {
            a[keyPath: field] = 0
            b[keyPath: field] = 0
        }
        return a.hasSameMetrics(as: b)
    }

    /// The phone intents this Mac answers beyond the media and decision actions, so a phone sends
    /// only what it sees listed. `addLink` lets the Mac classify a pasted address once.
    static let supportedIntentActions = [
        "subscribe", "addArticle", "addLink", "adFeedback", "setHeadlineSaved", "setHeadlinePublisherMuted",
        "setNotebookEntry", "setShowStartOffset", "setShowPlaybackSpeed", "decideNewEpisode", "requestBulletinAudio"
    ]

    // MARK: - Intents

    private func relayIntents(context: Context, into report: inout LibraryPublishReport) async throws {
        let intents = try await transport.listIntents()
        try await verify(context)
        for intent in intents where !deliveredIntentIDs.contains(intent.id) {
            do {
                try await sink.receive(intent)
                try await verify(context)
                deliveredIntentIDs.insert(intent.id)
                report.intentsDelivered += 1
            } catch {
                try await verify(context)
                report.intentFailures += 1
            }
        }
    }
}

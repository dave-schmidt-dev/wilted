import Combine
import Foundation
import WiltedCloudKitLibrary
import WiltedDomain
import WiltedLibrary

/// What a recovering account gives back: a fresh store for the new account, plus the
/// stream that announces an account change needing review.
struct LibraryAccountRecovery: Sendable {
    let quarantineEvents: AsyncStream<Void>
    /// Discards everything tied to the previous account and returns an empty store.
    let recover: @Sendable () async throws -> any LibraryStore
}

/// Owns the iPhone's library replica: fetches on launch, foreground, pull-to-refresh and
/// silent push, and exposes queue-ordered rows plus the Mac's last checkpoint per entry. The
/// phone lists only what the Mac has prepared; `visibleRows` is that Larder in the play order, after filter
/// and search.
/// The iPhone never writes library state; the Mac is the single writer.
@MainActor
final class LibraryAppModel: ObservableObject {
    /// Every entry the Mac has queued, in its order, prepared or not. The list shows `visibleRows`.
    @Published private(set) var queued: [LibraryRow] = [] {
        didSet { logicalEpisodeRowsDirty = true }
    }
    /// Entries whose media offer from the Mac says the audio is prepared: `ready` (fetchable now) or
    /// `available` (prepared on the Mac; asking for it starts the upload).
    @Published private(set) var readyOffers: Set<ItemID> = []
    private(set) var cachedDisplayIDs: Set<ItemID> = []
    var completedDisplayRows: [LibraryRow]?
    var completedDisplayContent: LibrarySnapshot? {
        didSet {
            completedDisplayGroupsByMember = LibraryRowBuilder.associationsByMember(in: completedDisplayContent)
        }
    }
    private(set) var completedDisplayGroupsByMember: [ItemID: LibraryEpisodeAssociation] = [:]
    private var displayContext: (generation: UInt64, admissionRevision: UInt64)?
    @Published var filter: LibraryFilter = .all
    /// Which kind the Larder shows; kept across launches. A stored value this build does not know reads as All.
    @Published var kindFilter: LibraryKindFilter = .all {
        didSet { if kindFilter != oldValue { preferences.set(kindFilter.rawValue, forKey: LibraryKindFilter.storageKey) } }
    }
    /// Whether rows are listed and continued in the phone's play order or the Mac's queue order.
    @Published var listOrder: LibraryListOrder = .playOrder
    @Published var searchText = ""
    /// The most authoritative record per entry from any device other than this one.
    @Published private(set) var checkpoints: [ItemID: ObservedPlayback] = [:] {
        didSet { logicalEpisodeRowsDirty = true }
    }
    /// In-progress episodes (position past the start, not completed) from this phone, the Mac and any
    /// other device, with when each was last played. Every listing puts these first.
    @Published private(set) var progress: [ItemID: EpisodeProgress] = [:]
    /// Episodes played to their end but not marked completed, with when; they list and auto-continue as completed.
    @Published private(set) var finished: [ItemID: Date] = [:]
    /// Episodes that played out on this phone since launch, with when. The feed's length can differ from
    /// the file's, so a position at the file's end is not always at the feed's end; this is exact.
    var playedOut: [ItemID: Date] = [:]
    @Published private(set) var isRefreshing = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var lastSynchronizedAt: Date?
    /// Successful local mirror installation, even if transport token acknowledgement later failed.
    @Published private(set) var lastCacheCommittedAt: Date?
    /// Account-associated author evidence; never describes exact displayed snapshot equality.
    @Published private(set) var lastObservedPublication: LibraryPublication?
    @Published private(set) var accountQuarantined = false {
        didSet { if accountQuarantined { resetListeningChoice() } }
    }
    /// On-demand audio state per entry; an entry with no value is `.available`. Written by
    /// `LibraryAppModel+Media`, which owns the request, download, verify and cache flow.
    @Published var media: [ItemID: LibraryMediaState] = [:]
    /// True once the Mac has linked this device (`LibraryAppModel+DeviceLink`): until then it has not
    /// read this device's requests, so the Larder offers no download. Kept across launches; never cleared
    /// by a failed read, only by an account change.
    @Published var deviceLinked = false
    /// This phone's own lifetime totals, shown in Settings. Never synced.
    let phoneStats: LibraryPhoneStatsStore
    @Published var continuationRequest: LibraryContinuationRequest?
    @Published var continuation: LibraryContinuation?
    @Published var preferredPhoneEntry: ItemID?
    /// Why the phone stopped or could not hand over, in words; nil when there is nothing to say.
    @Published var handoffMessage: String?
    /// Decisions sent to the Mac and not yet settled; written by `LibraryAppModel+Decisions`.
    /// They only shape the display; the phone never writes library state. Unsent ones are saved in the outbox.
    @Published var decisions: [PendingDecision] = [] {
        didSet { episodeProjectionDirty = true; persistOutbox() }
    }
    /// Why a decision was rolled back, per entry, in words.
    @Published var decisionNotices: [ItemID: String] = [:]
    /// Typed conflicts returned by the Mac for conditional New episode choices.
    @Published var newEpisodeConflictStates: [ItemID: LibraryNewEpisodeCurrentState] = [:]
    /// Dismissible, owner-session results remain visible after a row leaves the New projection.
    @Published var newEpisodeConflictNotices: [ItemID: LibraryNewEpisodeConflictNotice] = [:]
    /// Capability-read or send guidance shown in the New episodes section.
    @Published var newEpisodeNotice: String?
    /// Adds sent to the Mac (a podcast to follow, an article to add) and not yet cleared; written by
    /// `LibraryAppModel+Add`. Kept apart from `decisions`: an add names an item the Mac does not hold yet.
    /// Unsent ones are saved in the outbox.
    @Published var adds: [PendingAdd] = [] {
        didSet { persistOutbox() }
    }
    /// Ad-removal feedback not sent yet, oldest first; written by `LibraryAppModel+AdFeedback`. Each press
    /// waits out its undo window before it is sent. Saved in the outbox.
    @Published var adFeedback: [PendingAdFeedback] = [] {
        didSet { persistOutbox() }
    }
    /// What the full player says right after a feedback press, with its Undo; nil once it has gone.
    @Published var adFeedbackAcknowledgement: LibraryAdFeedbackAcknowledgement?
    /// The Mac-authored headline projection and this phone's durable Save/mute commands.
    let headlinePhoneState: LibraryHeadlinePhoneState
    /// This phone's durable, account-scoped Notebook catalog and pending writes.
    let notebookPhoneState: LibraryNotebookPhoneState
    /// Why the last add was not sent, in words; nil when it was.
    @Published var addNotice: String?
    /// The add actions the Mac says it applies (`supportedIntentActions`); nil until read.
    @Published var macAddActions: Set<String>?
    /// True when the last read of the Mac's published actions failed.
    @Published var macAddCheckFailed = false
    /// Mac-authoritative show offsets cached for offline settings and fresh playback starts.
    @Published var showStartOffsets: [String: LibraryShowStartOffset] = [:]
    @Published var showStartOffsetCommands: [String: LibraryShowStartOffsetOutbox.Command] = [:]
    @Published var showStartOffsetNotices: [String: String] = [:]
    @Published var macSupportsShowStartOffsets: Bool?
    let showStartOffsetOutbox: LibraryShowStartOffsetOutbox
    var showStartOffsetOutboxWritable = true
    var showStartOffsetOwnerVerified = false
    var showStartOffsetOwnerToken: String?
    var showStartOffsetRestoredOwner: String?
    /// Saved offset entries this build could not decode, kept for this owner and written back on every save.
    var showStartOffsetRawEntries: [String: LibraryRawJSON] = [:]
    /// Per-feed sends reserved before transport suspension, to reject concurrent edits and retries.
    var showStartOffsetSendsInFlight: Set<String> = []
    /// Mac-authoritative per-show rates and their durable phone-side edits.
    @Published var showPlaybackSpeeds: [String: LibraryShowPlaybackSpeed] = [:]
    @Published var showPlaybackSpeedCommands: [String: LibraryShowPlaybackSpeedOutbox.Command] = [:]
    @Published var showPlaybackSpeedNotices: [String: String] = [:]
    @Published var macSupportsShowPlaybackSpeeds: Bool?
    let showPlaybackSpeedOutbox: LibraryShowPlaybackSpeedOutbox
    var showPlaybackSpeedOutboxWritable = true
    var showPlaybackSpeedOwnerVerified = false
    var showPlaybackSpeedOwnerToken: String?
    var showPlaybackSpeedRestoredOwner: String?
    /// Saved speed entries this build could not decode, kept for this owner and written back on every save.
    var showPlaybackSpeedRawEntries: [String: LibraryRawJSON] = [:]
    var showPlaybackSpeedSendsInFlight: Set<String> = []
    /// What is typed in the Add sheet, kept so closing the sheet does not lose it.
    @Published var addDraft = ""

    /// Why iCloud calls are paused (rate limited, unavailable) and until when; nil while they run.
    /// Set by the shared `TransportGate`, cleared by the next call that succeeds. Written by
    /// `LibraryAppModel+Throttle`.
    @Published var throttleState: TransportGateState?

    /// True while a refresh runs after the gate's wait has passed: the banner shows "Retrying now…"
    /// with an activity indicator instead of the old time. Written by `LibraryAppModel+ThrottleRetry`.
    @Published var throttleRetrying = false
    /// When the next retry is scheduled, once the gate's own time has passed without the retry
    /// clearing it (a probe that failed for another reason). Nil while the gate's `retryAt` is the time.
    var throttleAttemptAt: Date?
    /// The scheduled retry; replaced whenever the gate closes again, cancelled when it reopens.
    var throttleRetryTask: Task<Void, Never>?
    /// Waits for the retry time; injected so tests run without waiting.
    let throttleSleep: @Sendable (TimeInterval) async throws -> Void

    /// The line for the Sync status when `throttleState` is set, in words: the time while waiting
    /// ("iCloud is rate limiting sync. Retrying at 11:26:30."), "Retrying now…" while retrying, and
    /// never a time that has passed. Nil while nothing is paused.
    var throttleNotice: String? {
        throttleState?.noticeWithResumeTime(now: now(), retrying: throttleRetrying, attemptAt: throttleAttemptAt)
    }

    /// Wraps the transport this model was given, so every call the phone makes (refresh, handoff,
    /// media, decisions) goes through one gate.
    let transport: any LibraryTransport
    /// Direct article-audio methods are retained beside the throttled library transport.
    let storyAudioTransport: (any LibraryStoryAudioTransport)?
    /// Per-operation CloudKit counters for diagnostics.
    let operationCounters: CloudKitOperationCounters?
    /// The durable record of commands, decisions and starts; nil in tests and previews.
    var journal: LibraryJournal?

    /// Reuses verified Mac-rendered audio for automatic bulletin interruptions.
    lazy var bulletinAudioManager = LibraryBulletinAudioManager(model: self)

    /// Current CloudKit operation summary snapshot, or nil when counters are unavailable.
    var operationSummary: CloudKitOperationSummary? {
        operationCounters?.summary(now: now())
    }

    /// Status line diagnostics string for Settings.
    var syncDiagnostics: String? {
        LibrarySettingsFormat.syncDiagnostics(operationSummary, timeZone: clockFormat.timeZone)
    }

    let throttleGate: TransportGate
    let deviceID: String
    /// "iPad" or "iPhone"; the model family only, which is all the Mac is told and the notice says.
    let deviceKind: String
    /// The newest device link and the announcement bookkeeping; owned by `LibraryAppModel+DeviceLink`.
    let deviceLinkState = LibraryDeviceLinkState()
    /// The direct (local network) download path; owned by `LibraryAppModel+Direct`. Off until given an environment.
    let directState = LibraryDirectState()
    let now: @Sendable () -> Date
    let mediaCache: any LibraryMediaCache
    /// A separately scoped cache and delivery facade for explicitly selected cloud episodes.
    /// Both stay nil in the default Local configuration.
    let cloudState: LibraryCloudState
    let mediaTiming: LibraryMediaTiming
    /// This device's side of live handoff; the only writer of its playback records.
    let coordinator: HandoffCoordinator
    let handoffTiming: LibraryHandoffTiming
    let decisionTiming: LibraryDecisionTiming
    /// The mirrored content as last fetched, before any optimistic overlay.
    var decisionContent = LibrarySnapshot() {
        didSet { episodeAssociationsDirty = true; episodeProjectionDirty = true }
    }
    var episodeAssociationsDirty = true
    var episodeProjectionDirty = true
    var episodeAssociationGroups: [LibraryEpisodeAssociation] = []
    var episodeGroupsByMember: [ItemID: LibraryEpisodeAssociation] = [:]
    var projectedEpisodeGroupsByMember: [ItemID: LibraryEpisodeAssociation] = [:]
    var projectedEpisodeContent = LibrarySnapshot()
    var logicalEpisodeRowsDirty = true
    var projectedLogicalEpisodeRows: [LibraryRow] = []
    var projectedLogicalRowsByID: [ItemID: LibraryRow] = [:]
    var episodeAssociationResolutionCount = 0

    /// Entries some device has started, from the last device-record fetch.
    var startedEntries: Set<ItemID> = [] {
        didSet { logicalEpisodeRowsDirty = true }
    }
    /// The phone's one sync tick and what its rounds track; owned by `LibraryAppModel+SyncTick`.
    let tickState = LibraryTickState()
    /// Mutable handoff bookkeeping, owned by `LibraryAppModel+Handoff`.
    let handoffState = LibraryHandoffState()
    /// Which start command owns playback right now, owned by `LibraryPlaybackCommand`.
    let commandState = LibraryStartCommandState()
    /// The start the listener is waiting on, or the one that just failed; nil when neither.
    @Published var playbackCommand: LibraryPlaybackCommandStatus?
    /// Entry durations from the last sync, to clamp a resumed position.
    var entryDurations: [ItemID: Double] = [:]
    /// One live request per entry; the run id lets a cancelled run detect that it was replaced.
    var mediaRuns: [ItemID: LibraryMediaRun] = [:]
    /// Verified files whose `mediaCached` acknowledgement the Mac does not have yet, with the one intent
    /// every retry sends. Saved in the outbox.
    var unacknowledgedMedia: [ItemID: LibraryIntent] = [:] {
        didSet { persistOutbox() }
    }
    /// The unsent intents on disk; owned by `LibraryAppModel+Outbox`.
    let outboxState: LibraryOutboxState
    /// Separate versioned phone story requests.
    let listenNextState: LibraryListenNextPhoneState
    @Published private(set) var listenNextRequests: [LibraryListenNextRequestSnapshot] = []
    @Published private(set) var listenNextDownloadProgress: [String: Int64] = [:]
    /// Episodes the listener finished on this phone; owned by `LibraryAppModel+FinishedHere`.
    let finishedHereState: LibraryFinishedHereState
    var mediaRevocations: Set<ItemID> = []
    @Published var undoableCompletion: ItemID?
    /// Transcripts for audio on the phone, keyed by entry; each is for the cached revision.
    @Published var transcripts: [ItemID: LibraryTranscript] = [:]
    /// One load per entry, so a cancelled or replaced load can never write for its successor.
    var transcriptRuns: [ItemID: LibraryTranscriptRun] = [:]
    /// When a revision's missing transcript was last re-requested this session, to space retries.
    var transcriptRetried: [ItemID: (revision: RevisionID, at: Date)] = [:]
    let clockFormat: LibraryClockFormat
    let preferences: UserDefaults
    private let recovery: LibraryAccountRecovery?
    var playbackStoreIdentity: ObjectIdentifier { ObjectIdentifier(store as AnyObject) }
    func mediaStoreState() async -> LibraryStoreState { await store.state() }
    func mediaAdmissionFailed(_ message: String) { errorMessage = message }
    func reportListenNextError(_ message: String) { errorMessage = message }
    func publishListenNextRows() {
        listenNextRequests = listenNextState.entries.map(\.snapshot).sorted {
            ($0.createdAt, $0.requestID) < ($1.createdAt, $1.requestID)
        }
        refreshStoryQueueSnapshots(listenNextRequests)
    }
    func setListenNextDownloadProgress(_ bytes: Int64?, requestID: String) {
        listenNextDownloadProgress[requestID] = bytes
    }
    var store: any LibraryStore
    private var reconciler: LibraryReconciler
    private var refreshTask: Task<Bool, Never>?
    var hasPendingRefresh: Bool { refreshTask != nil }
    private(set) var started = false
    @Published private(set) var localStateLoaded = false

    init(
        transport: any LibraryTransport,
        store: any LibraryStore = InMemoryLibraryStore(),
        deviceID: String,
        deviceKind: String? = nil,
        recovery: LibraryAccountRecovery? = nil,
        mediaCache: (any LibraryMediaCache)? = nil,
        cloudDelivery: CloudDelivery? = nil,
        cloudOwnerBinding: LibraryCloudOwnerBinding? = nil,
        cloudMediaCache: (any LibraryMediaCache)? = nil,
        cloudStateURL: URL? = nil,
        mediaTiming: LibraryMediaTiming = LibraryMediaTiming(),
        handoffTiming: LibraryHandoffTiming = LibraryHandoffTiming(),
        decisionTiming: LibraryDecisionTiming = LibraryDecisionTiming(),
        preferences: UserDefaults = .standard,
        ownPositionsURL: URL? = nil,
        outboxURL: URL? = nil,
        showStartOffsetOutboxURL: URL? = nil,
        showPlaybackSpeedOutboxURL: URL? = nil,
        listenNextURL: URL? = nil,
        finishedHereURL: URL? = nil,
        headlineStateURL: URL? = nil,
        notebookOutboxURL: URL? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        timeZone: TimeZone = .current,
        throttleSleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        operationCounters: CloudKitOperationCounters? = nil,
        journal: LibraryJournal? = nil
    ) {
        self.journal = journal
        self.throttleSleep = throttleSleep
        self.operationCounters = operationCounters ?? (transport as? CloudKitLibraryTransport)?.counters
        let relay = LibraryThrottleRelay()
        let gate = TransportGate(clock: now, onChange: { state in
            Task { @MainActor in relay.model?.throttleChanged(state) }
        })
        let throttledTransport = ThrottledLibraryTransport(wrapping: transport, gate: gate)
        self.throttleGate = gate
        self.transport = throttledTransport
        self.storyAudioTransport = throttledTransport as? any LibraryStoryAudioTransport
        self.mediaCache = mediaCache ?? FileMediaCache(rootURL: FileMediaCache.defaultRoot())
        let cloudCacheRoot = FileMediaCache.defaultRoot()
            .appendingPathComponent("Cloud", isDirectory: true)
            .appendingPathComponent(cloudDelivery?.cacheScopeKey ?? "disabled", isDirectory: true)
        let resolvedCloudCache = cloudDelivery.map { _ in
            cloudMediaCache ?? FileMediaCache(rootURL: cloudCacheRoot)
        }
        let cloudOwnerTag = cloudOwnerBinding.map {
            String(LibraryCloudDownloadStore.ownerFingerprint($0.libraryOwnerToken).prefix(16))
        } ?? "unbound"
        let cloudStateName = "cloud-delivery-v1-\(cloudDelivery?.cacheScopeKey ?? "disabled")-\(cloudOwnerTag).json"
        let resolvedCloudStateURL = cloudStateURL
            ?? outboxURL?.deletingLastPathComponent().appendingPathComponent(cloudStateName)
            ?? cloudCacheRoot.appendingPathComponent(cloudStateName)
        self.cloudState = LibraryCloudState(delivery: cloudDelivery, ownerBinding: cloudOwnerBinding,
                                            mediaCache: resolvedCloudCache, storeURL: resolvedCloudStateURL)
        self.mediaTiming = mediaTiming
        self.handoffTiming = handoffTiming
        self.decisionTiming = decisionTiming
        self.coordinator = HandoffCoordinator(
            transport: throttledTransport, deviceID: deviceID, clock: now, sleep: handoffTiming.settleSleep)
        self.preferences = preferences
        self.headlinePhoneState = LibraryHeadlinePhoneState(url: headlineStateURL)
        self.notebookPhoneState = LibraryNotebookPhoneState(url: notebookOutboxURL)
        handoffState.ownPositionStore = LibraryOwnPositionStore(url: ownPositionsURL)
        self.outboxState = LibraryOutboxState(outbox: LibraryIntentOutbox(url: outboxURL))
        let resolvedOffsetOutboxURL = showStartOffsetOutboxURL
            ?? outboxURL?.deletingLastPathComponent().appendingPathComponent("show-start-offset-outbox.json")
        self.showStartOffsetOutbox = LibraryShowStartOffsetOutbox(url: resolvedOffsetOutboxURL)
        let resolvedSpeedOutboxURL = showPlaybackSpeedOutboxURL
            ?? outboxURL?.deletingLastPathComponent().appendingPathComponent("show-playback-speed-outbox.json")
        self.showPlaybackSpeedOutbox = LibraryShowPlaybackSpeedOutbox(url: resolvedSpeedOutboxURL)
        let storyOutboxURL = listenNextURL ?? outboxURL?.deletingLastPathComponent()
            .appendingPathComponent("pending-listen-next-v1.json")
        self.listenNextState = LibraryListenNextPhoneState(outbox: LibraryListenNextPhoneOutbox(url: storyOutboxURL))
        self.finishedHereState = LibraryFinishedHereState(store: LibraryFinishedHereStore(url: finishedHereURL))
        self.phoneStats = LibraryPhoneStatsStore(defaults: preferences)
        self.store = store
        self.deviceID = deviceID
        self.deviceKind = deviceKind ?? Self.currentDeviceKind
        self.recovery = recovery
        self.now = now
        self.clockFormat = LibraryClockFormat(timeZone: timeZone)
        self.reconciler = LibraryReconciler(transport: throttledTransport, store: store)
        kindFilter = LibraryKindFilter.stored(preferences.string(forKey: LibraryKindFilter.storageKey))
        relay.model = self
        restoreOutbox()
        restoreShowStartOffsetOutbox()
        restoreShowPlaybackSpeedOutbox()
        restoreListenNextOutbox()
    }

    /// Launch entry point: watches for account changes once, then fetches.
    func start() async {
        if !started {
            started = true
            if let events = recovery?.quarantineEvents {
                Task { [weak self] in
                    for await _ in events {
                        guard let self else { return }
                        self.accountQuarantined = true
                        self.handoffState.player?.carResume?.cancel()
                        await self.loadLocalState()
                    }
                }
            }
        }
        await loadLocalState()
        // The first sync is a full one; with the tick running it also restarts the 30 s timer.
        tickState.forceFull = true
        await updateSyncTick()
        await pullToRefresh()
    }

    /// Shows the persisted library, then the audio already on the phone, with no network call: a launch with no
    /// signal still lists and plays what is downloaded (W-INV-040). `start()`'s sync then sends acknowledgements.
    func loadLocalState() async {
        let saved = await store.state()
        verifyOutboxOwner(saved.ownerToken)
        verifyListenNextOutboxOwner(saved.ownerToken)
        verifyShowStartOffsetOwner(saved.ownerToken)
        verifyShowPlaybackSpeedOwner(saved.ownerToken)
        restoreDeviceLink(owner: saved.ownerToken)
        applyStoreMetadata(saved)
        let generation = await transport.operationGeneration()
        headlinePhoneState.bindLocalOwner(
            saved.ownerToken,
            generation: generation,
            reviewHold: saved.reviewHold || accountQuarantined)
        notebookPhoneState.bind(
            ownerToken: saved.ownerToken, deviceID: deviceID, generation: generation,
            reviewHold: saved.reviewHold || accountQuarantined)
        _ = await bindMediaOwner()
        displayContext = (await transport.operationGeneration(), saved.displayAdmissionRevision)
        let content = saved.content
        notebookPhoneState.mergeRemote(content.notebookEntries, versions: saved.versions, generation: generation)
        entryDurations = content.entries.compactMapValues(\.durationSeconds)
        decisionContent = content
        pruneFinishedHere()
        // The phone's own last positions, so an offline launch resumes where it left off.
        if handoffState.ownPositions.isEmpty {
            let saved = handoffState.ownPositionStore.load()
            let own = saved.positions.filter { $0.value.record.deviceID == deviceID }
            handoffState.unpublished = saved.unpublished.filter { own[$0.key] != nil }
            handoffState.ownPositions = own
            handoffState.savedCheckpoints = saved.checkpoints.filter { $0.value.record.deviceID != deviceID }
            if checkpoints.isEmpty { checkpoints = handoffState.savedCheckpoints }
        }
        rebuildRows()
        await refreshMediaFromCache(acknowledging: false)
        localStateLoaded = true
        await restoreCloudLarderFromDisk()
    }

    /// Join a running full refresh or request a full pass after a partial read.
    func refresh(_ plan: LibraryRefreshPlan = .full) async {
        _ = await refreshAndReportResult(plan, ownedBy: nil)
    }

    /// Share the final pass result. A background wake can cancel only work it started
    /// and only until another caller needs it.
    func refreshAndReportResult(
        _ plan: LibraryRefreshPlan,
        ownedBy owner: LibraryBackgroundRefreshRun?
    ) async -> Bool {
        if let running = refreshTask {
            if running.isCancelled, plan.isFull, owner == nil {
                // An expired background owner may still be draining its transport call. A new
                // foreground full request waits for that work to unwind, then starts its own read.
                _ = await running.value
                guard !Task.isCancelled else { return false }
                if let throttle = await throttleGate.state, now() < throttle.retryAt { return false }
                return await refreshAndReportResult(plan, ownedBy: owner)
            }
            // Quiet and visible full plans share the same state-and-offers result. A full caller
            // that joins a partial pass records the request before the task can finish its first pass.
            if plan.isFull, tickState.refreshPlan?.isFull != true {
                let pending = tickState.refreshRequestedPlan
                if pending?.showsProgress != true || plan.showsProgress {
                    tickState.refreshRequestedPlan = plan
                }
            }
            // Once foreground work joins a task-owned round, task expiration may end the waiter but
            // must not cancel work the foreground now depends on.
            if owner == nil, tickState.refreshOwnerID != nil { tickState.refreshOwnerID = nil }
            return await running.value
        }
        tickState.refreshPlan = plan
        tickState.refreshRequestedPlan = nil
        tickState.refreshOwnerID = owner?.id
        let task = Task { [weak self] in
            var next = plan
            var succeeded = false
            guard let self else { return false }
            while true {
                self.tickState.refreshPlan = next
                let stateSyncsBeforePass = self.tickState.stateSyncs
                await self.performRefresh(next)
                succeeded = next.isFull && self.tickState.stateSyncs != stateSyncsBeforePass
                guard !Task.isCancelled, let requested = self.tickState.refreshRequestedPlan else { break }
                self.tickState.refreshRequestedPlan = nil
                next = requested
            }
            self.tickState.refreshRequestedPlan = nil
            self.tickState.refreshPlan = nil
            self.tickState.refreshOwnerID = nil
            self.objectWillChange.send()
            self.refreshTask = nil
            return succeeded
        }
        objectWillChange.send()
        refreshTask = task
        return await task.value
    }

    /// Ends the refresh round `run` owns at its next fence, committing nothing further. A round
    /// another caller started (a pull, a tick round, a foreground fetch) is never cancelled.
    func cancelRefresh(ownedBy run: LibraryBackgroundRefreshRun) {
        guard tickState.refreshOwnerID == run.id else { return }
        refreshTask?.cancel()
    }

    /// Discards the quarantined account's replica and starts from an empty one.
    func recoverFromAccountChange() async {
        guard let recovery else { return }
        let fresh: any LibraryStore
        do { fresh = try await recovery.recover() }
        catch {
            accountQuarantined = true
            handoffState.player?.carResume?.cancel()
            errorMessage = "Account recovery failed. The saved library is still held."
            return
        }
        store = fresh
        reconciler = LibraryReconciler(transport: transport, store: fresh)
        accountQuarantined = false
        handoffState.player?.carResume?.cancel()
        discardListenNextAfterAccountChange()
        let generation = await transport.operationGeneration()
        headlinePhoneState.reset(for: nil, generation: generation)
        notebookPhoneState.bind(ownerToken: nil, deviceID: deviceID, generation: generation, reviewHold: false)
        queued = []
        readyOffers = []
        cachedDisplayIDs = []
        displayContext = nil
        checkpoints = [:]
        handoffState.savedCheckpoints = [:]
        handoffState.ownPositions = [:]
        resetListeningChoice()
        completedDisplayRows = nil
        completedDisplayContent = nil
        discardDecisionsAfterAccountChange()
        discardAddsAfterAccountChange()
        discardAdFeedbackAfterAccountChange()
        discardShowStartOffsetsAfterAccountChange()
        discardShowPlaybackSpeedsAfterAccountChange()
        await discardMediaAfterAccountChange()
        discardDeviceLinkAfterAccountChange()
        await refresh()
    }

    private func performRefresh(_ plan: LibraryRefreshPlan) async {
        defer { Task { @MainActor [weak self] in await self?.refreshCloudLarder() } }
        if !localStateLoaded { await loadLocalState() }
        let priorQueue = Set(decisionContent.queue.map(\.entryID))
        let roundStore = store, roundReconciler = reconciler
        let generation = await transport.operationGeneration()
        // A relaunch restores the engine without an account event, so the saved library's owner is unverified
        // until something checks it; the first check below would otherwise stop every round of this launch.
        // A check that finds another account moves the generation, so this round still stops.
        if await roundStore.state().ownerToken != nil, await transport.verifiedOwnerToken() == nil {
            do { try await transport.verifyOwner() }
            catch { return } // A refusal cannot qualify the saved owner or continue this round.
        }
        var reportedStop = false
        func current() async -> Bool {
            let liveGeneration = await transport.operationGeneration()
            let state = await roundStore.state()
            let owner = await transport.verifiedOwnerToken()
            let finalGeneration = await transport.operationGeneration()
            let stop = LibraryRoundStop.check(
                cancelled: Task.isCancelled, generationMatches: liveGeneration == generation && finalGeneration == generation,
                savedOwner: state.ownerToken, verifiedOwner: owner, reviewHold: state.reviewHold, quarantined: accountQuarantined,
                sameStore: ObjectIdentifier(store as AnyObject) == ObjectIdentifier(roundStore as AnyObject))
            if let stop, !reportedStop { reportedStop = true; stop.log() }
            return stop == nil
        }
        guard await current() else { return }
        if plan.readsState && plan.readsOffers {
            do { try await roundStore.beginDisplayRefresh(transport: transport, expectedGeneration: generation) }
            catch {
                guard await current() else { return }
                errorMessage = Self.message(for: error)
                return
            }
        }
        guard await current() else { return }
        let startingState = await roundStore.state()
        guard await current() else { return }
        applyStoreMetadata(startingState)
        if plan.showsProgress { isRefreshing = true }
        let isRetry = throttleIsDue
        if isRetry { throttleRetrying = true }
        defer { if plan.showsProgress { isRefreshing = false }; if isRetry { throttleRetrying = false } }
        var failure: (any Error)?
        if plan.readsState {
            if case let .failure(error) = await roundReconciler.synchronize() { failure = error }
            guard await current() else { return }
        }
        var options: LibraryPollOptions = [.deviceRecords, .deviceLink]
        if plan.readsOffers { options.insert(.offers) }
        if plan.forcesOffers { options.insert(.forceOffers) }
        let headlineNeedsOutcome = headlinePhoneState.commands.contains { $0.delivery == .pending || $0.delivery == .sent }
        if !decisions.isEmpty || hasAddAwaitingAnswer || headlineNeedsOutcome
            || !showStartOffsetCommands.isEmpty || !showPlaybackSpeedCommands.isEmpty { options.insert(.outcomes) }
        let beforePoll = await roundStore.state()
        guard await current() else { return }
        await tellTransportKnownPeers(writer: beforePoll.ownerToken == nil ? nil : beforePoll.observedPublication?.writerDeviceID)
        var polled: LibraryPollResult?
        do {
            let result = try await transport.poll(options)
            let owner = await transport.verifiedOwnerToken()
            guard await current(), beforePoll.ownerToken == nil || beforePoll.ownerToken == owner else { return }
            // The link and the announcement come first: the offer steps below can end the round early,
            // and a phone whose link waited behind them stayed "Connecting to your Mac" for good.
            applyPolledDeviceLink(result, owner: beforePoll.ownerToken)
            await announceDeviceIfNeeded(linkRead: result.deviceLinkRead)
            guard await current() else { return }
            if let offers = result.offers {
                try await roundStore.recordDisplayOffers(offers, transport: transport,
                    expectedGeneration: generation, expectedRevision: beforePoll.revision)
                guard await current() else { return }
                if let context = await bindMediaOwner() {
                    guard await applyMediaOffers(offers, context: context) else { return }
                }
                noteOffers(offers); readyOffers = Set(offers.filter(\.isPrepared).map(\.entryID))
                for entryID in readyOffers where media[entryID] == .notPrepared { media[entryID] = nil }
            }
            polled = result
        } catch { if failure == nil { failure = error } }
        guard await current() else { return }
        if failure == nil, plan.readsState && plan.readsOffers {
            do {
                let revision = await roundStore.state().revision
                guard await current() else { return }
                try await roundStore.completeDisplayRefresh(transport: transport, expectedGeneration: generation, expectedRevision: revision)
            } catch { failure = error }
        }
        let saved = await roundStore.state()
        guard await current() else { return }
        applyStoreMetadata(saved)
        if let owner = saved.ownerToken {
            await refreshShowStartOffsetStats(
                owner: owner, generation: generation, storeIdentity: ObjectIdentifier(roundStore as AnyObject))
            guard await current() else { return }
            await refreshShowPlaybackSpeedStats(
                owner: owner, generation: generation, storeIdentity: ObjectIdentifier(roundStore as AnyObject))
            guard await current() else { return }
        }
        headlinePhoneState.bindLocalOwner(
            saved.ownerToken,
            generation: generation,
            reviewHold: saved.reviewHold || accountQuarantined)
        notebookPhoneState.bind(
            ownerToken: saved.ownerToken, deviceID: deviceID, generation: generation,
            reviewHold: saved.reviewHold || accountQuarantined)
        if let context = await bindMediaOwner() {
            guard await revokeRemovedQueueMedia(previous: priorQueue, current: Set(saved.content.queue.map(\.entryID)), content: saved.content, context: context) else { return }
        }
        displayContext = (generation, saved.displayAdmissionRevision)
        entryDurations = saved.content.entries.compactMapValues(\.durationSeconds)
        decisionContent = saved.content
        notebookPhoneState.mergeRemote(saved.content.notebookEntries, versions: saved.versions, generation: generation)
        pruneFinishedHere()
        if let records = polled?.records {
            checkpoints = Self.checkpoints(from: records, excluding: deviceID)
            handoffState.savedCheckpoints = checkpoints
            let own = Self.ownPositions(
                from: records, deviceID: deviceID, keeping: handoffState.ownPositions, unpublished: Set(handoffState.unpublished.keys))
            handoffState.ownPositions = own; startedEntries = Self.startedEntries(from: records)
        }
        rebuildRows(); await refreshMediaFromCache()
        guard await current() else { return }
        if let records = polled?.records {
            await updateContinuation(from: records)
            guard await current() else { return }
            await observeHandoff(records)
            guard await current() else { return }
        }
        await resolveDecisions(outcomes: polled?.outcomes ?? [])
        await resolveAdds(outcomes: polled?.outcomes ?? [])
        resolveShowStartOffsetOutcomes(polled?.outcomes ?? [])
        resolveShowPlaybackSpeedOutcomes(polled?.outcomes ?? [])
        await sendDueShowStartOffsetCommands()
        await sendDueShowPlaybackSpeedCommands()
        await reconcileHeadlineProjection(
            outcomes: polled?.outcomes ?? [], expectedOwner: saved.ownerToken,
            generation: generation, isCurrent: { await current() })
        await sendPendingHeadlineCommands()
        await reconcileNotebookCommands(outcomes: polled?.outcomes ?? [], expectedOwner: saved.ownerToken, generation: generation)
        await sendPendingNotebookCommands()
        await sendDueAdFeedback()
        guard await current() else { return }
        if let failure {
            if !(failure is TransportThrottled) { LibraryRoundStop.logFailure(failure) }
            errorMessage = failure is TransportThrottled ? nil : Self.message(for: failure)
        }
        else if plan.readsState {
            errorMessage = nil
            lastSynchronizedAt = now()
            if plan.readsOffers { tickState.stateSyncs += 1 }
        }
        // A quiet offer-only success cannot clear an unresolved library-state failure.
    }

    private func applyStoreMetadata(_ saved: LibraryStoreState) {
        outboxOwnerChanged(saved.ownerToken)
        verifyShowStartOffsetOwner(saved.ownerToken)
        verifyShowPlaybackSpeedOwner(saved.ownerToken)
        finishedHereOwnerSeen(saved.ownerToken)
        handoffState.player?.carResume?.invalidateOwner(saved.ownerToken)
        accountQuarantined = accountQuarantined || saved.reviewHold
        cachedDisplayIDs = saved.displayPreparedIDs ?? []
        if saved.ownerToken != nil, saved.displayRefreshPending, let content = saved.completedDisplay {
            completedDisplayContent = content
            let ids = saved.completedDisplayPreparedIDs ?? []
            completedDisplayRows = LibraryRowBuilder.rows(content: content, checkpoints: checkpoints, clock: clockFormat, started: startedEntries).filter { ids.contains($0.id) }
        } else { completedDisplayRows = nil; completedDisplayContent = nil }
        lastCacheCommittedAt = saved.cacheCommittedAt
        lastObservedPublication = saved.ownerToken == nil ? nil : saved.observedPublication
        if saved.reviewHoldPersistenceFailed {
            errorMessage = "Account review is required. The hold could not be saved; keep sync paused."
        }
    }

    /// Stops listing `entryID` until a refresh sees the Mac offer it again.
    func dropOffer(_ entryID: ItemID) {
        readyOffers.remove(entryID)
        cachedDisplayIDs.remove(entryID)
        guard let context = displayContext else { return }
        let store = store, transport = transport
        let identity = ObjectIdentifier(store as AnyObject)
        Task { [weak self] in
            do {
                try await store.removeDisplayOffer(entryID, transport: transport,
                    expectedGeneration: context.generation, expectedDisplayRevision: context.admissionRevision)
                guard let self, ObjectIdentifier(self.store as AnyObject) == identity,
                      self.displayContext?.generation == context.generation,
                      self.displayContext?.admissionRevision == context.admissionRevision else { return }
                self.cachedDisplayIDs.remove(entryID)
            } catch {
                guard let self, ObjectIdentifier(self.store as AnyObject) == identity,
                      self.displayContext?.generation == context.generation,
                      self.displayContext?.admissionRevision == context.admissionRevision else { return }
                self.errorMessage = Self.message(for: error)
            }
        }
    }

    /// The winning record per entry among every device except this one, across both
    /// playback channels, ranked by `HandoffResolver` (epoch, then server date).
    static func checkpoints(from records: LibraryDeviceRecords, excluding deviceID: String) -> [ItemID: ObservedPlayback] {
        let others = (records.nowPlaying + records.progress).filter { $0.record.deviceID != deviceID }
        return Dictionary(grouping: others, by: { $0.record.entryID }).compactMapValues(HandoffResolver.winner(among:))
    }

    func installProjectedRows(_ rows: [LibraryRow]) { queued = rows }
    func installProgressProjection(_ value: [ItemID: EpisodeProgress]) { progress = value }
    func installFinishedProjection(_ value: [ItemID: Date]) { finished = value }

    /// Lays a fresh read of `entries`' records over the checkpoints, keeping whichever record ranks
    /// higher: the read is narrower than a round's, so it never removes or downgrades one.
    func adoptFresherCheckpoints(from records: LibraryDeviceRecords, for entries: Set<ItemID>) {
        let fresh = Self.checkpoints(from: records, excluding: deviceID)
        var merged = checkpoints
        for id in entries {
            guard let read = fresh[id] else { continue }
            merged[id] = HandoffResolver.winner(among: [merged[id], read].compactMap { $0 })
        }
        guard merged != checkpoints else { return }
        checkpoints = merged
        handoffState.savedCheckpoints = merged
        rebuildRows()
    }

    /// This device's own progress record per entry, as the server last held it. A `local` position
    /// stays when it is `unpublished`, or when the polled copy was written before it at another
    /// position: only this device writes its own records, so that copy is an old read (a round that
    /// polled before a pause and applied after it), not news.
    static func ownPositions(
        from records: LibraryDeviceRecords, deviceID: String,
        keeping local: [ItemID: ObservedPlayback] = [:], unpublished: Set<ItemID> = []
    ) -> [ItemID: ObservedPlayback] {
        var own = Dictionary(
            records.progress.filter { $0.record.deviceID == deviceID }.map { ($0.record.entryID, $0) },
            uniquingKeysWith: { first, _ in first })
        for (entryID, kept) in local {
            if unpublished.contains(entryID) { own[entryID] = kept; continue }
            guard let polled = own[entryID], let polledAt = polled.record.publishedAt,
                  let keptAt = kept.record.publishedAt, polledAt < keptAt,
                  abs(polled.record.positionSeconds - kept.record.positionSeconds) >= 0.5 else { continue }
            own[entryID] = kept
        }
        return own
    }

    private static func message(for error: Error) -> String {
        switch error {
        case LibraryTransportError.transport(let text): return text
        case LibraryTransportError.superseded: return "iCloud account changed. Sync was cancelled."
        default: return "Sync failed: \(error.localizedDescription)"
        }
    }
}

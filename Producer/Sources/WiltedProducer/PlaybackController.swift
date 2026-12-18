import AVFoundation
import Foundation
import Observation
import WiltedDomain
import WiltedLibrary

/// The small audio surface needed by the controller.  Keeping AVFoundation
/// behind this protocol makes all playback state tests deterministic.
@MainActor
public protocol PlaybackBackend: AnyObject {
    var duration: TimeInterval { get }
    var currentTime: TimeInterval { get set }
    var isPlaying: Bool { get }
    var rate: Float { get set }
    var volume: Float { get set }
    var loadedGeneration: UInt64 { get }
    var completionHandler: (@MainActor @Sendable (UInt64, Bool) -> Void)? { get set }

    #if DEBUG
    /// A test backend can hold a revision load before its synchronous open.
    var beforeMediaOpenForTesting: (@MainActor () async -> Void)? { get }
    #endif
    func load(url: URL) throws
    @discardableResult func play() -> Bool
    func pause()
    func stop()
}

@MainActor
public protocol PlaybackRunAwareBackend: PlaybackBackend {
    var runCompletionHandler: (@MainActor @Sendable (UInt64, UInt64?, Bool) -> Void)? { get set }
    func setPlaybackRunID(_ runID: UInt64?)
}

#if DEBUG
extension PlaybackBackend {
    public var beforeMediaOpenForTesting: (@MainActor () async -> Void)? { nil }
}
#endif

private final class PlaybackBackendRunIdentity: @unchecked Sendable {
    private let lock = NSLock()
    private var playerID: ObjectIdentifier?
    private var generation: UInt64 = 0
    private var runID: UInt64?

    func install(player: AVAudioPlayer, generation: UInt64) {
        lock.withLock {
            playerID = ObjectIdentifier(player)
            self.generation = generation
            runID = nil
        }
    }

    func setRunID(_ runID: UInt64?) { lock.withLock { self.runID = runID } }

    /// Captures the run before the delegate callback is queued onto the main actor.
    func snapshot(for playerID: ObjectIdentifier) -> (generation: UInt64, runID: UInt64?)? {
        lock.withLock {
            guard self.playerID == playerID else { return nil }
            return (generation, runID)
        }
    }

    func clear(playerID: ObjectIdentifier) {
        lock.withLock {
            guard self.playerID == playerID else { return }
            self.playerID = nil
            runID = nil
        }
    }
}

/// AVFoundation implementation used by the Mac producer at runtime.
@MainActor
public final class AVAudioPlayerBackend: NSObject, PlaybackRunAwareBackend, AVAudioPlayerDelegate {
    private var player: AVAudioPlayer?
    private var playerGenerations: [ObjectIdentifier: UInt64] = [:]
    nonisolated private let runIdentity = PlaybackBackendRunIdentity()
    public private(set) var loadedGeneration: UInt64 = 0
    public var completionHandler: (@MainActor @Sendable (UInt64, Bool) -> Void)?
    public var runCompletionHandler: (@MainActor @Sendable (UInt64, UInt64?, Bool) -> Void)?
    public var rate: Float = 1 {
        didSet { player?.rate = rate }
    }
    public var volume: Float = 1 {
        didSet { player?.volume = volume }
    }

    public override init() {
        super.init()
    }

    public var duration: TimeInterval { player?.duration ?? 0 }
    public var currentTime: TimeInterval {
        get { player?.currentTime ?? 0 }
        set { player?.currentTime = max(0, newValue) }
    }
    public var isPlaying: Bool { player?.isPlaying ?? false }

    public func load(url: URL) throws {
        let next = try AVAudioPlayer(contentsOf: url)
        next.delegate = self
        next.enableRate = true
        next.rate = rate
        next.volume = volume
        // No `prepareToPlay()` here: the app restores the last episode at
        // launch, and priming the player wakes the output hardware, which on
        // external speakers and DACs is an audible click before anyone has
        // asked for sound. `play()` primes on demand.
        forgetCurrentPlayer()
        loadedGeneration &+= 1
        playerGenerations[ObjectIdentifier(next)] = loadedGeneration
        runIdentity.install(player: next, generation: loadedGeneration)
        player = next
    }

    @discardableResult
    public func play() -> Bool { player?.play() ?? false }
    public func pause() { player?.pause() }
    public func stop() {
        player?.stop()
        forgetCurrentPlayer()
        player = nil
    }

    /// The generation map is keyed on `ObjectIdentifier`, which is the player's
    /// address. An entry left behind for a released player can therefore be
    /// matched by a later `AVAudioPlayer` allocated at the same address, and the
    /// completion callback would then report a superseded generation. Drop the
    /// entry at every point this backend stops owning the player; the natural
    /// completion path already removes its own entry when it fires.
    private func forgetCurrentPlayer() {
        guard let player else { return }
        playerGenerations.removeValue(forKey: ObjectIdentifier(player))
        runIdentity.clear(playerID: ObjectIdentifier(player))
    }

    public func setPlaybackRunID(_ runID: UInt64?) {
        if runID != nil, let player {
            playerGenerations[ObjectIdentifier(player)] = loadedGeneration
        }
        runIdentity.setRunID(runID)
    }

    /// Test seam for the pruning above; the map itself stays private.
    var trackedGenerationCount: Int { playerGenerations.count }

    nonisolated public func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let playerID = ObjectIdentifier(player)
        let runSnapshot = runIdentity.snapshot(for: playerID)
        Task { @MainActor [weak self] in
            guard let self, let generation = self.playerGenerations[playerID],
                  let runSnapshot, runSnapshot.generation == generation,
                  let currentRun = self.runIdentity.snapshot(for: playerID),
                  currentRun.generation == generation else { return }
            guard runSnapshot.runID == currentRun.runID else {
                // This was an old run's delayed callback; keep the new run's EOF armed.
                return
            }
            self.playerGenerations.removeValue(forKey: playerID)
            if let runCompletionHandler = self.runCompletionHandler {
                runCompletionHandler(generation, runSnapshot.runID, flag)
            } else {
                self.completionHandler?(generation, flag)
            }
        }
    }
}

public enum PlaybackControllerError: Error, Equatable, Sendable {
    case revisionBelongsToDifferentItem
    case noLoadedRevision
    case invalidSeek(TimeInterval)
    case podcastMediaUnavailable(ItemID)
    case mediaDeletionInProgress(ItemID)
    case podcastMediaUnreadable(ItemID)
    /// The audio engine reported unsuccessful playback, including failure at
    /// the final frame. Recoverable: the listener can press play again.
    case playbackFailed(ItemID)
}

/// Main-actor playback orchestration and durable resume state.
@Observable
@MainActor
public final class PlaybackController {
    @ObservationIgnored let store: LocalLibraryStore
    @ObservationIgnored public let backend: any PlaybackBackend
    public let deviceID: String

    public internal(set) var itemID: ItemID?
    public internal(set) var revisionID: RevisionID?
    public internal(set) var mediaURL: URL?
    /// The rate every load starts at unless the episode has its own saved
    /// speed. The owner's last chosen speed, not 1: a listener who always
    /// plays at 1.25× should not have to re-select it for each article and
    /// each first play of an episode.
    public var defaultRate: Float {
        get { clampedDefaultRate }
        set { clampedDefaultRate = Self.clampRate(newValue) }
    }
    private var clampedDefaultRate: Float = 1
    public internal(set) var positionSeconds: TimeInterval = 0
    public internal(set) var durationSeconds: TimeInterval = 0
    public internal(set) var isPlaying = false {
        didSet { outputLossPlayingChanged() }
    }
    /// The playhead as the audio engine reports it right now.
    ///
    /// `positionSeconds` is checkpoint state: it moves only when something
    /// causal happens (load, seek, checkpoint), because that is the value
    /// that gets persisted and synced. A readout that polls it while audio
    /// runs therefore sees it frozen at the last checkpoint, which is why the
    /// producer's elapsed time only moved when a transport button was
    /// pressed. A failed backend may reset its clock, so that state displays
    /// the retained stop checkpoint. These display reads write nothing.
    public var livePositionSeconds: TimeInterval {
        if let itemID, recoverableFault == .playbackFailed(itemID) { return positionSeconds }
        if let retainedTransportPosition { return retainedTransportPosition }
        return clamp(backend.currentTime)
    }
    /// True while a spoken bulletin holds program audio: the hold is not a pause.
    public var liveIsPlaying: Bool { backend.isPlaying || speechHeld }
    public var playbackRate: Float { backend.rate }
    /// Counts the speeds the listener chose through `setListenerRate`. A load
    /// compares it across its own awaits, so a choice made while an episode
    /// loads outranks the saved speed that load read before it (PB-7).
    @ObservationIgnored public private(set) var listenerRateSerial: UInt64 = 0

    public internal(set) var sessionID: String?
    public internal(set) var sequence: Int64 = 1
    public internal(set) var intent: PlaybackIntent = .progress
    public internal(set) var completed = false
    public internal(set) var recoverableFault: PlaybackControllerError?
    /// Optional per-item policy for successful queue EOF. Nil preserves queue advancement;
    /// returning false lets a surface choose its successor through the stop callback.
    @ObservationIgnored public var automaticPodcastQueueAdvancePredicate: (@MainActor @Sendable (ItemID) -> Bool)?
    @ObservationIgnored public var podcastStateHandler: (@MainActor @Sendable (ItemID?, PlaybackControllerError?) -> Void)?
    /// Reports an automatic resume refusal to a surface that owns retry presentation.
    @ObservationIgnored public var transportFailureHandler:
        (@MainActor @Sendable (PlaybackTransportError) -> Void)?
    /// Fired when the backend stops unsuccessfully, or finishes an item with
    /// nothing advancing behind it: an article, or the last queued episode.
    /// `podcastStateHandler` carries queue advances and podcast faults; this
    /// handler also lets surfaces observe that playback stopped.
    @ObservationIgnored public var playbackDidFinishHandler: (@MainActor @Sendable () -> Void)?
    /// Captures a surface's natural-end intent synchronously, once per admitted backend generation.
    /// The returned handler runs after the durable podcast completion, before the stop observer.
    @ObservationIgnored public var podcastNaturalCompletionHandlerFactory:
        (@MainActor @Sendable (ItemID) -> (@MainActor @Sendable () -> Void)?)?

    /// Fired once the durable "finished" checkpoint for a podcast episode has
    /// been written, before any queue-advance logic runs. Never fired for
    /// articles. The caller must not touch the podcast queue from inside
    /// this handler: it runs mid-suspension inside `handleBackendCompletion`,
    /// before that function re-reads queue state, and a queue mutation here
    /// would race that read.
    @ObservationIgnored public var podcastCompletionHandler: (@MainActor @Sendable (ItemID) -> Void)?
    /// Request-owned playback stores progress outside podcast and article rows.
    @ObservationIgnored public var listenNextRequestID: String?
    @ObservationIgnored public var listenNextPositionHandler: (@MainActor @Sendable (String, Double) -> Void)?
    @ObservationIgnored public var listenNextCompletionHandler: (@MainActor @Sendable (String) async -> Void)?
    @ObservationIgnored public var listenNextFailureHandler: (@MainActor @Sendable (String) async -> Void)?
    @ObservationIgnored public var listenNextNaturalBoundaryHandler:
        (@MainActor @Sendable (ItemID, UInt64, UInt64) async -> Bool)?
    @ObservationIgnored public var listenNextHoldHandler: (@MainActor @Sendable (UInt64) -> Void)?
    @ObservationIgnored public var listenNextRearmHandler: (@MainActor @Sendable (UInt64) -> Void)?
    @ObservationIgnored public internal(set) var listenNextHoldEpoch: UInt64 = 0
    /// Increments at synchronous backend completion, giving delayed request work a stable boundary identity.
    @ObservationIgnored public private(set) var listenNextNaturalBoundarySerial: UInt64 = 0
    /// Predicate used to determine whether a queued podcast episode is eligible
    /// for playback (e.g. downloaded, prepared, and ready media available).
    @ObservationIgnored public var episodeEligibilityPredicate: (@MainActor @Sendable (ItemID) async -> Bool)?
    /// The Mac's owner-scoped per-show offset, queried only for a new queued episode start.
    /// Direct revision loads, including story playback, never consult this preference.
    @ObservationIgnored public var freshStartOffsetProvider: (@MainActor @Sendable (ItemID) async -> Double?)?
    /// The Mac's owner-scoped show rate, used only when the episode has no saved rate.
    @ObservationIgnored public var showPlaybackSpeedProvider: (@MainActor @Sendable (ItemID) async -> Double?)?

    var currentRevision: AudioRevision?
    var completionHandledGeneration: UInt64?
    var deferredBackendCompletion: (
        generation: UInt64, successfully: Bool, holdAtEnd: UInt64, storyHoldAtEnd: UInt64,
        boundarySerial: UInt64, naturalCompletion: (@MainActor @Sendable () -> Void)?,
        runToken: UInt64, isScheduled: Bool
    )?
    var naturalCompletionRunToken: UInt64 = 0
    /// The explicit-pause epoch when the currently armed decoder run began.
    /// EOF callbacks can reach the main actor after Pause; the event still
    /// belongs to this run, but its advance must observe the newer hold epoch.
    @ObservationIgnored var backendRunHoldSerial: UInt64 = 0
    /// Bumped by every explicit pause or stop. A queue advance compares it
    /// with the value at the end of file to tell whether one was issued since.
    @ObservationIgnored var explicitHoldSerial: UInt64 = 0 {
        didSet {
            interruptionUserPaused()
            if explicitHoldSerial != oldValue { holdListenNextQueue() }
        }
    }
    /// Output-route loss pause (`PlaybackController+OutputLoss.swift`). Off until
    /// the app enables it, so fixtures never register CoreAudio listeners.
    @ObservationIgnored public var onOutputLostPause: (@MainActor () -> Void)?
    @ObservationIgnored var outputLossSource: (any MacAudioRouteSource)?
    @ObservationIgnored var outputLossBaseline: MacAudioRoute?
    @ObservationIgnored var outputLossWatching = false
    @ObservationIgnored var loadedBackendGeneration: UInt64? {
        didSet {
            commandGeneration &+= 1
            invalidateSeamContinuity()
            naturalCompletionRunToken &+= 1
            (backend as? any PlaybackRunAwareBackend)?.setPlaybackRunID(nil)
            deferredBackendCompletion = nil
        }
    }
    /// Spoken-interruption state (`PlaybackController+Interruptions.swift`). A hold is not a pause:
    /// `speechHeld` keeps the published state playing and out of the listening meter.
    @ObservationIgnored var interruptions: PlaybackInterruptions?
    @ObservationIgnored var speechHeld = false
    @ObservationIgnored var commandGeneration: UInt64 = 0
    @ObservationIgnored var retainedTransportPosition: TimeInterval?
    @ObservationIgnored var retainedTransportResumeIntent = false
    /// Invalidates a scheduled seam observation after an explicit transport discontinuity.
    public private(set) var seamContinuityGeneration: UInt64 = 0
    /// The bulletin being spoken now, for the player's banner.
    public internal(set) var speakingBulletin: Bulletin?
    var loadedIsPodcastEpisode = false
    var pendingSpeedIntervals: [PendingSpeedInterval] = []
    /// Program position at the last accounting boundary. Forward seeks reset
    /// this baseline before persistence, so skipped audio is never playback.
    var speedSavingsBaselineSeconds: TimeInterval = 0
    var speedSavingsRate = 1.0
    /// The last state written for the loaded revision, so a checkpoint that changes nothing (paused,
    /// same position, session, intent and completion) keeps its original time. Otherwise every
    /// idle checkpoint, such as the one taken when the app goes to the background, would look
    /// newer than a position another device saved in the meantime.
    var lastWritten: (sessionID: String, position: TimeInterval, completed: Bool, intent: PlaybackIntent, at: Date)?
    /// Test seam: runs inside `checkpoint()` after its state is taken and before the store write.
    @ObservationIgnored public var checkpointWriteGateForTesting: (@MainActor () async throws -> Void)?
    /// Measured lifetime totals (played and manually skipped time) for the
    /// loaded attempt, plus amounts still waiting to be admitted to the store.
    @ObservationIgnored var lifetimeMeter = PlaybackLifetimeMeter()
    /// Episodes whose audio is being opened right now, counted from the first line of a load to its last.
    @ObservationIgnored var loadsInFlight: [ItemID: Int] = [:]
    /// Episodes whose audio a deletion is about to remove, by lease.
    @ObservationIgnored var mediaLeases: [UUID: Set<ItemID>] = [:]
    /// Monotonic seconds used to measure active listening. System uptime
    /// stops while the Mac sleeps, so sleep is never counted as listening.
    /// Tests replace it with a fake clock.
    @ObservationIgnored var listeningClock: @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    /// Natural-completion handlers started and not yet finished. Tests wait for zero to prove a
    /// callback did nothing, instead of waiting a fixed time.
    @ObservationIgnored var completionHandlersInFlightForTesting = 0

    public init(
        store: LocalLibraryStore,
        backend: any PlaybackBackend = AVAudioPlayerBackend(),
        deviceID: String = "mac"
    ) {
        self.store = store
        self.backend = backend
        self.deviceID = deviceID
        if let runAware = backend as? any PlaybackRunAwareBackend {
            runAware.runCompletionHandler = { [weak self] generation, runID, successfully in
                self?.receiveBackendCompletion(
                    generation: generation, runID: runID, successfully: successfully)
            }
        } else {
            backend.completionHandler = { [weak self] generation, successfully in
                self?.receiveBackendCompletion(
                    generation: generation, runID: nil, successfully: successfully)
            }
        }
    }

    func receiveBackendCompletion(generation: UInt64, runID: UInt64?, successfully: Bool) {
        guard generation == loadedBackendGeneration,
              completionHandledGeneration != generation, let itemID else { return }
        let runToken = naturalCompletionRunToken
        if backend is any PlaybackRunAwareBackend {
            guard let runID, runID == runToken else { return }
        }
        completionHandledGeneration = generation
        (backend as? any PlaybackRunAwareBackend)?.setPlaybackRunID(nil)
        listenNextNaturalBoundarySerial &+= 1
        let holdAtEnd = backendRunHoldSerial
        let storyHoldAtEnd = listenNextHoldEpoch
        let boundarySerial = listenNextNaturalBoundarySerial
        let completion = successfully && loadedIsPodcastEpisode
            ? podcastNaturalCompletionHandlerFactory?(itemID) : nil
        if successfully, speechHeld {
            deferredBackendCompletion = (
                generation, successfully, holdAtEnd, storyHoldAtEnd, boundarySerial,
                completion, runToken, false)
            return
        }
        if !successfully { cancelSpeechAfterFailedCompletion() }
        completionHandlersInFlightForTesting += 1
        scheduleBackendCompletion(
            generation: generation, successfully: successfully, holdAtEnd: holdAtEnd,
            storyHoldAtEnd: storyHoldAtEnd, boundarySerial: boundarySerial,
            naturalCompletion: completion, runToken: runToken)
    }

    func scheduleBackendCompletion(
        generation: UInt64, successfully: Bool, holdAtEnd: UInt64,
        storyHoldAtEnd: UInt64, boundarySerial: UInt64,
        naturalCompletion: (@MainActor @Sendable () -> Void)?, runToken: UInt64
    ) {
        Task { @MainActor [weak self] in
            await self?.handleBackendCompletion(
                generation: generation, successfully: successfully, holdAtEnd: holdAtEnd,
                storyHoldAtEnd: storyHoldAtEnd, boundarySerial: boundarySerial,
                naturalCompletion: naturalCompletion, runToken: runToken)
            self?.completionHandlersInFlightForTesting -= 1
        }
    }

    func finishDeferredBackendCompletion() {
        guard var deferred = deferredBackendCompletion, !deferred.isScheduled, !speechHeld else { return }
        deferred.isScheduled = true
        deferredBackendCompletion = deferred
        completionHandlersInFlightForTesting += 1
        scheduleBackendCompletion(
            generation: deferred.generation, successfully: deferred.successfully,
            holdAtEnd: deferred.holdAtEnd, storyHoldAtEnd: deferred.storyHoldAtEnd,
            boundarySerial: deferred.boundarySerial, naturalCompletion: deferred.naturalCompletion,
            runToken: deferred.runToken)
    }

    func beginBackendRun() {
        naturalCompletionRunToken &+= 1
        backendRunHoldSerial = explicitHoldSerial
        (backend as? any PlaybackRunAwareBackend)?.setPlaybackRunID(naturalCompletionRunToken)
    }

    func invalidateBackendRun() {
        naturalCompletionRunToken &+= 1
        (backend as? any PlaybackRunAwareBackend)?.setPlaybackRunID(nil)
    }

    @discardableResult
    func loadRevision(
        _ revision: AudioRevision, mediaURL: URL, expectedGeneration: UInt64? = nil,
        isPodcast: Bool = false, listenNextRequestID: String? = nil
    ) async throws -> UInt64 {
        let previousListenNextRequestID = self.listenNextRequestID
        var committedLoad = false
        self.listenNextRequestID = listenNextRequestID
        defer { if !committedLoad { self.listenNextRequestID = previousListenNextRequestID } }
        // Checked and recorded before the first suspension, so a deletion either sees this load or
        // is seen by it, never neither (see `leaseMediaForDeletion`).
        try checkMediaLease(revision.itemID)
        loadsInFlight[revision.itemID, default: 0] += 1
        defer { endLoadInFlight(revision.itemID) }
        #if DEBUG
        if let beforeOpen = backend.beforeMediaOpenForTesting { await beforeOpen() }
        #endif
        endOutputLossWatch()
        // Admit the outgoing attempt's measured time before it is replaced, so
        // switching items never leaves more than the crash-tail bound unsaved.
        // A statistics failure must not block loading; the amount stays pending.
        try? await flushLifetimeMeasures()
        let persisted: PlaybackState?
        if listenNextRequestID == nil {
            persisted = try await store.playbackState(for: revision.itemID, revisionID: revision.revisionID)
        } else {
            persisted = nil
        }
        if let expectedGeneration, loadedBackendGeneration != expectedGeneration {
            throw CancellationError()
        }
        try backend.load(url: mediaURL)
        invalidateBackendRun()
        deferredBackendCompletion = nil
        committedLoad = true
        if listenNextRequestID == nil { beginLifetimeAttempt(itemID: revision.itemID, revisionID: revision.revisionID) }
        pendingSpeedIntervals.removeAll()
        loadedBackendGeneration = backend.loadedGeneration
        setRate(defaultRate)

        currentRevision = revision
        itemID = revision.itemID
        revisionID = revision.revisionID
        interruptionItemChanged()
        loadedIsPodcastEpisode = isPodcast
        self.mediaURL = mediaURL
        durationSeconds = revision.durationSeconds
        if backend.duration > 0 { durationSeconds = backend.duration }

        if let persisted {
            sessionID = persisted.sessionID
            sequence = persisted.sequence
            intent = persisted.intent
            completed = persisted.completed
            positionSeconds = clamp(persisted.positionSeconds)
            lastWritten = (persisted.sessionID, persisted.positionSeconds, persisted.completed, persisted.intent, persisted.updatedAt.date)
        } else {
            lastWritten = nil
            sessionID = Self.newSessionID()
            sequence = 1
            intent = .progress
            completed = false
            positionSeconds = 0
        }
        backend.currentTime = positionSeconds
        speedSavingsBaselineSeconds = positionSeconds
        speedSavingsRate = Double(backend.rate)
        isPlaying = false
        recoverableFault = nil
        retainedTransportPosition = nil
        retainedTransportResumeIntent = false
        completionHandledGeneration = nil
        return backend.loadedGeneration
    }

    public func setRate(_ value: Float) {
        if currentRevision != nil {
            stageSpeedInterval(endingAt: livePositionSeconds)
        }
        let rate = Self.clampRate(value)
        if backend.rate != rate { invalidateSeamContinuity() }
        backend.rate = rate
        speedSavingsRate = Double(rate)
    }

    func invalidateSeamContinuity() { seamContinuityGeneration &+= 1 }

    /// A speed the listener chose. Unlike `setRate`, it also wins over the
    /// saved speed of an episode whose load is already in flight.
    public func setListenerRate(_ value: Float) {
        listenerRateSerial &+= 1
        setRate(value)
    }

    private static func clampRate(_ value: Float) -> Float {
        min(max(value.isFinite ? value : 1, 0.5), 2)
    }

    public func setVolume(_ value: Float) {
        backend.volume = min(max(value.isFinite ? value : 1, 0), 1)
    }

    /// Retires the loaded revision without playing the rest of it.
    ///
    /// Progress is written from where the audio actually is, so an episode the
    /// listener is finished with at 91% stays at 91% for good: nothing else
    /// writes the completed flag except audio reaching the end on its own. The
    /// same terminal checkpoint is written here, so a manually finished episode
    /// and a naturally finished one are the same durable record.
    ///
    /// Nothing advances. The queue moving on is what happens when audio ends
    /// while someone is listening; pressing this says they are done, not that
    /// they want the next thing. The backend's generation is marked handled for
    /// the same reason — its clock now sits at the end of the file, so a later
    /// resume would otherwise fire a natural completion and pull in the next
    /// episode unasked.
    public func markCompleted() async throws {
        guard currentRevision != nil else { throw PlaybackControllerError.noLoadedRevision }
        backend.pause()
        isPlaying = false
        meterListening()
        completionHandledGeneration = loadedBackendGeneration
        recoverableFault = nil
        try await checkpointCompletedRevision(accountPlaybackToEnd: false)
    }

    /// Adopts a position another device saved for this exact revision (the Mac adopting the
    /// phone's), unless it is not newer than the stored one, the episode is finished here, or it
    /// is playing here. Never starts playback and never touches a playing episode.
    ///
    /// Not loaded: only the stored state changes, so a later load resumes there. Loaded and
    /// paused: the playhead and the checkpoint state move too, so the next checkpoint keeps the
    /// position instead of overwriting it. The stored state is stamped with when the other
    /// device saved it, which makes a repeat of the same request `.notNewer`.
    public func applyRemotePosition(_ request: RemotePositionRequest) async throws -> RemotePositionOutcome {
        func loadedHere() -> Bool { itemID == request.itemID && revisionID == request.revisionID }
        func playingHere() -> Bool { loadedHere() && (backend.isPlaying || isPlaying) }
        if playingHere() { return .playing }
        let persisted = try await store.playbackState(for: request.itemID, revisionID: request.revisionID)
        if playingHere() { return .playing }
        let duration = loadedHere() && durationSeconds > 0 ? durationSeconds : request.durationSeconds
        if let refusal = RemotePositionRules.refusal(
            persisted: persisted, positionSeconds: request.positionSeconds, durationSeconds: duration,
            observedAt: request.observedAt) { return refusal }
        let state = try RemotePositionRules.state(
            persisted: persisted, request: request, deviceID: deviceID, now: Date(), newSessionID: Self.newSessionID)
        try await store.save(playback: state)
        // Loaded (possibly while the write was in flight): bring the in-memory state to the stored one.
        if loadedHere(), !playingHere() {
            lastWritten = (state.sessionID, state.positionSeconds, false, state.intent, state.updatedAt.date)
            stageSpeedInterval(endingAt: livePositionSeconds)
            sessionID = state.sessionID
            sequence = state.sequence
            intent = state.intent
            completed = false
            positionSeconds = clamp(state.positionSeconds)
            backend.currentTime = positionSeconds
            speedSavingsBaselineSeconds = positionSeconds
            recoverableFault = nil
        }
        return .applied
    }

    private func handleBackendCompletion(
        generation: UInt64, successfully: Bool, holdAtEnd: UInt64,
        storyHoldAtEnd: UInt64, boundarySerial: UInt64,
        naturalCompletion: (@MainActor @Sendable () -> Void)?, runToken: UInt64
    ) async {
        guard generation == loadedBackendGeneration,
              runToken == naturalCompletionRunToken,
              completionHandledGeneration == generation,
              let completedItemID = itemID else { return }
        if deferredBackendCompletion?.runToken == runToken { deferredBackendCompletion = nil }
        if successfully {
            backend.pause()
            isPlaying = false
            meterListening()
            if let requestID = listenNextRequestID {
                positionSeconds = durationSeconds
                completed = true
                listenNextPositionHandler?(requestID, durationSeconds)
                await listenNextCompletionHandler?(requestID)
                guard generation == loadedBackendGeneration, runToken == naturalCompletionRunToken,
                      itemID == completedItemID else { return }
                playbackDidFinishHandler?()
                return
            }
            let completedIsPodcastEpisode = loadedIsPodcastEpisode
            do { try await checkpointCompletedRevision(accountPlaybackToEnd: true) }
            catch {
                guard generation == loadedBackendGeneration, runToken == naturalCompletionRunToken,
                      itemID == completedItemID else { return }
                playbackDidFinishHandler?()
                return
            }
            if completedIsPodcastEpisode {
                podcastCompletionHandler?(completedItemID)
            }
            guard generation == loadedBackendGeneration, runToken == naturalCompletionRunToken,
                  itemID == completedItemID else { return }
            let storyHandled = await listenNextNaturalBoundaryHandler?(
                completedItemID, storyHoldAtEnd, boundarySerial) ?? false
            guard generation == loadedBackendGeneration, runToken == naturalCompletionRunToken,
                  itemID == completedItemID else { return }
            if storyHandled { return }
            let state = try? await store.podcastQueueState()
            guard generation == loadedBackendGeneration, runToken == naturalCompletionRunToken,
                  itemID == completedItemID else { return }
            guard completedIsPodcastEpisode, let state, state.currentEpisodeID == completedItemID else {
                // An article, or an episode played outside the queue (loaded with `load`, even when
                // it is also the queue's current item). Nothing advances, so this is the only
                // notice that the audio stopped. A finished report played this way still
                // leaves the queue.
                naturalCompletion?()
                playbackDidFinishHandler?()
                _ = try? await store.dequeueFinishedMorningReport(completedItemID)
                return
            }
            guard automaticPodcastQueueAdvancePredicate?(completedItemID) ?? true else {
                naturalCompletion?()
                playbackDidFinishHandler?()
                return
            }
            await advanceQueue(after: completedItemID, in: state, generation: generation, holdAtEnd: holdAtEnd)
        } else {
            // Both callback outcomes consume the same generation. Only an
            // explicit retry or reload can allow another completion.
            backend.pause()
            isPlaying = false
            meterListening()
            if let requestID = listenNextRequestID {
                if let itemID { recoverableFault = .playbackFailed(itemID) }
                listenNextPositionHandler?(requestID, clamp(backend.currentTime))
                await listenNextFailureHandler?(requestID)
                guard generation == loadedBackendGeneration, runToken == naturalCompletionRunToken,
                      itemID == completedItemID else { return }
                playbackDidFinishHandler?()
                return
            }
            if let itemID { recoverableFault = .playbackFailed(itemID) }
            // Keep the interrupted playhead, including failure at the final
            // frame, without turning it into a completed revision. A store
            // failure must not suppress the playback fault or stop signal.
            try? await checkpoint()
            let state = try? await store.podcastQueueState()
            guard generation == loadedBackendGeneration,
                  runToken == naturalCompletionRunToken,
                  completionHandledGeneration == generation,
                  itemID == completedItemID else { return }
            if state?.currentEpisodeID == completedItemID {
                podcastStateHandler?(completedItemID, .playbackFailed(completedItemID))
            }
            playbackDidFinishHandler?()
        }
    }

    /// Immutable details of an outgoing podcast eligible for manual-Next
    /// completion. The controller captures these before loading a successor,
    /// because the successor replaces the mutable current-revision fields.
    struct ManualNextCompletion {
        let itemID: ItemID
        let revisionID: RevisionID
        let sessionID: String
        let sequence: Int64
        let durationSeconds: TimeInterval
        let intent: PlaybackIntent
    }

    /// A manual Next completes only a loaded current podcast whose *live*
    /// playhead has reached the owner-selected 95% threshold. Saved row
    /// position is intentionally not consulted here.
    func manualNextCompletionCandidate(currentQueueItem: ItemID?) -> ManualNextCompletion? {
        guard loadedIsPodcastEpisode, currentRevision != nil,
              let itemID, let revisionID, let sessionID,
              itemID == currentQueueItem,
              durationSeconds.isFinite, durationSeconds > 0,
              livePositionSeconds >= durationSeconds * 0.95 else { return nil }
        return ManualNextCompletion(
            itemID: itemID, revisionID: revisionID, sessionID: sessionID,
            sequence: sequence, durationSeconds: durationSeconds, intent: intent
        )
    }

    /// Persists the terminal playback and listening records only after the
    /// successor has loaded and become the queue's durable current item.
    func persistManualNextCompletion(_ completion: ManualNextCompletion) async throws {
        let now = Timestamp(Date())
        let playbackState = try PlaybackState(
            itemID: completion.itemID, revisionID: completion.revisionID,
            sessionID: completion.sessionID, sequence: max(1, completion.sequence + 1),
            positionSeconds: completion.durationSeconds, durationSeconds: completion.durationSeconds,
            completed: true, intent: completion.intent, deviceID: deviceID, updatedAt: now
        )
        try await store.save(playback: playbackState, listening: PodcastListeningState(
            episodeID: completion.itemID, completedAt: now,
            lastRevisionID: completion.revisionID, updatedAt: now
        ))
    }

    func clamp(_ value: TimeInterval) -> TimeInterval {
        min(max(value.isFinite ? value : 0, 0), max(durationSeconds, 0))
    }

    static func newSessionID() -> String {
        "session-\(UUID().uuidString.lowercased())"
    }
}

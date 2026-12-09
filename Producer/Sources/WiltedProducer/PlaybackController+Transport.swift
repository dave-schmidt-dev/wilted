import Foundation
import WiltedDomain
import WiltedLibrary

/// Why an explicit request for audio did not produce it, typed at the one
/// seam that asks the backend to start. A caller can therefore tell a
/// refusal apart from a broken route. Missing or unreadable media keeps its
/// own `PlaybackControllerError` cases, so neither is mistaken for a route
/// fault either.
public enum PlaybackTransportError: Error, Equatable, Sendable {
    /// The backend was asked to start the loaded revision and declined.
    /// Nothing about the route failed and the playhead is unchanged, so an
    /// explicit retry may succeed and no route recovery is warranted.
    case backendRefused(ItemID)
    /// The backend could not be rebuilt for the loaded revision: its output
    /// route is unavailable. This is the only start failure that warrants an
    /// automatic route recovery.
    case routeUnavailable(ItemID)
    /// The loaded media could not be decoded when rebuilding the backend.
    case decodeFailed(ItemID)
}

/// What an explicit start actually did. Playing is reported only from the
/// backend's answer, never inferred from the request.
public enum PlaybackStartOutcome: Equatable, Sendable {
    case started
    case alreadyPlaying
    /// A genuine EOF is already scheduled for completion on the main actor.
    case completionPending
}

/// Transport, start and route-recovery operations: loading a revision or a
/// queued episode, play/pause/toggle, seeking, restart, the pause-or-quit
/// checkpoints, and rebuilding the backend after an audio route change.
/// Every call that asks the backend to start audio lives here, so start
/// outcomes have one seam. Durable checkpoint writing, completion handling
/// and speed accounting stay in `PlaybackController.swift`.
@MainActor
extension PlaybackController {
    /// Whether Pause or Stop arrived after the active decoder run began.
    /// Mac uses this when the backend's real EOF callback reaches the model
    /// after that transport command.
    public var hasExplicitHoldSinceCurrentRun: Bool {
        backendRunHoldSerial != explicitHoldSerial
    }

    /// A seek owns its deferred resume independently of the speech checkpoint it cancels.
    struct SeekOwnership {
        let generation: UInt64
        let holdSerial: UInt64
        let item: ItemID?
        let revision: RevisionID?
        let wasPlaying: Bool
        let engine: PlaybackInterruptions?
        let route: MacAudioRoute?
        let routeInvalidations: UInt64
    }

    func ownsSeek(_ owner: SeekOwnership, generation: UInt64) -> Bool {
        commandGeneration == generation && explicitHoldSerial == owner.holdSerial
            && itemID == owner.item && revisionID == owner.revision
    }

    func endSeek(_ owner: SeekOwnership) {
        guard let engine = owner.engine, engine.seekOwner == owner.generation else { return }
        engine.seekRoute = nil
        engine.seekOwner = nil
        engine.seekIntent = nil
    }

    @discardableResult
    func resumeSeek(_ owner: SeekOwnership, generation: UInt64) -> Bool {
        guard owner.wasPlaying, ownsSeek(owner, generation: generation) else { return true }
        if let engine = owner.engine {
            guard interruptions === engine, engine.seekOwner == owner.generation,
                  engine.seekRouteInvalidations == owner.routeInvalidations else { return true }
            if let source = engine.routeSource {
                guard let route = owner.route, route.isAvailable,
                      source.monitoringAvailable, source.currentRoute() == route else { return true }
            }
            // A route read can invoke a newer command synchronously.
            guard ownsSeek(owner, generation: generation), interruptions === engine,
                  engine.seekRouteInvalidations == owner.routeInvalidations else { return true }
        }
        var started = true
        if !backend.isPlaying {
            beginBackendRun()
            started = backend.play()
            isPlaying = started
            if !started {
                invalidateBackendRun()
                retainedTransportPosition = livePositionSeconds
                retainedTransportResumeIntent = true
            }
        }
        meterListening()
        return started
    }

    func updateSeekIntent(_ owner: SeekOwnership, generation: UInt64) {
        guard let engine = owner.engine, engine.seekOwner == owner.generation else { return }
        engine.seekIntent = (generation, owner.holdSerial, owner.wasPlaying,
                             owner.item, owner.revision, owner.routeInvalidations)
    }

    /// Loads one immutable revision and only resumes a persisted state with
    /// the exact same item and revision identifiers.
    public func load(_ storedRevision: StoredAudioRevision) async throws {
        try await load(revision: storedRevision.revision, mediaURL: storedRevision.mediaURL)
    }

    public func load(revision: AudioRevision, mediaURL: URL) async throws {
        try await loadRevision(revision, mediaURL: mediaURL)
    }

    @discardableResult
    func loadQueuedEpisode(
        _ episodeID: ItemID, playAfterLoad: Bool, expectedGeneration: UInt64? = nil,
        listenerRateSince: UInt64? = nil, startsIf shouldStart: () -> Bool = { true }
    ) async throws -> UInt64 {
        if let expectedGeneration, loadedBackendGeneration != expectedGeneration {
            throw CancellationError()
        }
        // A speed the listener picks after the caller's baseline (by default,
        // from here on) is newer than the saved speed read below, so the load
        // keeps it (PB-7).
        let listenerRateBaseline = listenerRateSince ?? listenerRateSerial
        guard try await isEpisodeEligible(episodeID) else {
            try checkMediaLease(episodeID)
            recoverableFault = .podcastMediaUnavailable(episodeID)
            throw PlaybackControllerError.podcastMediaUnavailable(episodeID)
        }
        let ready = try await store.readyRevision(for: episodeID)
        if let expectedGeneration, loadedBackendGeneration != expectedGeneration {
            throw CancellationError()
        }
        guard let stored = ready,
              FileManager.default.fileExists(atPath: stored.mediaURL.path) else {
            try checkMediaLease(episodeID)
            recoverableFault = .podcastMediaUnavailable(episodeID)
            throw PlaybackControllerError.podcastMediaUnavailable(episodeID)
        }
        let episodeRate = try await store.playbackSpeed(for: episodeID)?.speed
        let feedID = try await store.podcastEpisode(for: episodeID)?.feedID
        var showRate: Double?
        if episodeRate == nil, let feedID { showRate = await showPlaybackSpeedProvider?(feedID) }
        let savedRate = Float(episodeRate ?? showRate ?? Double(defaultRate))
        if let expectedGeneration, loadedBackendGeneration != expectedGeneration {
            throw CancellationError()
        }
        let loadedGeneration: UInt64
        do {
            loadedGeneration = try await loadRevision(
                stored.revision, mediaURL: stored.mediaURL, expectedGeneration: expectedGeneration, isPodcast: true
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch PlaybackControllerError.mediaDeletionInProgress(let id) {
            throw PlaybackControllerError.mediaDeletionInProgress(id)
        } catch {
            recoverableFault = .podcastMediaUnreadable(episodeID)
            throw PlaybackControllerError.podcastMediaUnreadable(episodeID)
        }
        guard loadedBackendGeneration == loadedGeneration, itemID == episodeID else {
            throw CancellationError()
        }
        if lastWritten == nil, let offsetProvider = freshStartOffsetProvider,
           let feedID = try? await store.podcastEpisode(for: episodeID)?.feedID,
           let configuredOffset = await offsetProvider(feedID),
           loadedBackendGeneration == loadedGeneration, itemID == episodeID, lastWritten == nil {
            let startPosition = LibraryShowStartOffsetRules.freshStartPosition(
                configuredSeconds: configuredOffset,
                playableDurationSeconds: durationSeconds,
                hasSavedPlayback: false
            )
            if startPosition > 0 {
                positionSeconds = startPosition
                backend.currentTime = startPosition
                speedSavingsBaselineSeconds = startPosition
            }
        }
        if listenerRateSerial == listenerRateBaseline { setRate(savedRate) }
        // Queue operations keep their silent autoplay: the queue move must
        // complete whether or not the backend agreed to start. A caller that
        // needs a typed answer follows the operation with `start()`.
        if playAfterLoad, shouldStart() {
            beginBackendRun()
            isPlaying = backend.play()
            if !isPlaying { invalidateBackendRun() }
            meterListening()
        }
        return loadedGeneration
    }

    /// Starts the loaded revision. Throws `PlaybackTransportError` when the
    /// backend declines (`backendRefused`) or cannot be rebuilt after an
    /// engine failure (`routeUnavailable`); the playhead is kept either way.
    public func play() throws {
        guard currentRevision != nil, let loadedItemID = itemID else {
            throw PlaybackControllerError.noLoadedRevision
        }
        // Once deferred EOF is scheduled, it owns completion. A same-stack
        // Play must not replace its decoder before the handoff can run.
        if deferredBackendCompletion?.isScheduled == true { return }
        if case .some = deferredBackendCompletion {
            guard let mediaURL else { throw PlaybackControllerError.noLoadedRevision }
            let heldPosition = interruptions?.heldCheckpoint?.positionSeconds
                ?? interruptions?.holdPosition
            let position = clamp(speechHeld ? heldPosition ?? positionSeconds : positionSeconds)
            let speechCommandGeneration = speechHeld ? commandGeneration : nil
            backend.stop()
            try reloadBackend(from: mediaURL, itemID: loadedItemID)
            if let speechCommandGeneration {
                // Reloading swaps the decoder under the active held speech command.
                // Keep its reducer checkpoint valid until the speech callback settles.
                commandGeneration = speechCommandGeneration
            }
            completionHandledGeneration = nil
            backend.currentTime = position
            positionSeconds = position
            if speechHeld { return }
        }
        if recoverableFault == .playbackFailed(loadedItemID) {
            // A finished AVAudioPlayer no longer has a registered completion
            // callback. Reload to give an explicit retry its own generation.
            guard let mediaURL else { throw PlaybackControllerError.noLoadedRevision }
            let position = clamp(positionSeconds)
            try reloadBackend(from: mediaURL, itemID: loadedItemID)
            completionHandledGeneration = nil
            backend.currentTime = position
            positionSeconds = position
        }
        beginBackendRun()
        isPlaying = backend.play()
        meterListening()
        guard isPlaying else {
            invalidateBackendRun()
            retainedTransportPosition = clamp(backend.currentTime)
            retainedTransportResumeIntent = true
            throw PlaybackTransportError.backendRefused(loadedItemID)
        }
        retainedTransportPosition = nil
        retainedTransportResumeIntent = false
        recoverableFault = nil
    }

    /// The typed explicit start: reports `.alreadyPlaying` without asking the
    /// backend again, otherwise behaves exactly like `play()`.
    @discardableResult
    public func start() throws -> PlaybackStartOutcome {
        guard currentRevision != nil else { throw PlaybackControllerError.noLoadedRevision }
        if backend.isPlaying {
            isPlaying = true
            meterListening()
            return .alreadyPlaying
        }
        if deferredBackendCompletion?.isScheduled == true { return .completionPending }
        rearmListenNextQueueForExplicitStart()
        try play()
        return .started
    }

    /// Fences queued story audio when Pause is pressed after the backend already ended.
    public func fenceListenNextQueueForExplicitPause() { holdListenNextQueue() }

    /// Stops the audio now and touches nothing durable: no store write, no
    /// speed or lifetime-statistics flush. A caller that must answer Pause at
    /// once, whatever the store is busy with, calls this and checkpoints
    /// later; `pause()` is the two together.
    public func pauseAudio() throws {
        // Recorded before anything can fail: a Pause pressed in the gap after
        // an episode ends still means "do not start the next one".
        explicitHoldSerial &+= 1
        invalidateSeamContinuity()
        guard currentRevision != nil else { throw PlaybackControllerError.noLoadedRevision }
        // Keep the run identity alive until its delegate callback is admitted.
        // A Pause after genuine EOF still records completion; the run-start
        // hold serial prevents that callback from starting the next episode.
        backend.pause()
        isPlaying = false
        meterListening()
    }

    public func pause() async throws {
        try pauseAudio()
        try await checkpoint()
    }

    public func toggle() async throws {
        if backend.isPlaying || isPlaying { try await pause() } else { try play() }
    }

    /// Moves the playhead while preserving the current session for ordinary
    /// forward movement. Any backward movement is an explicit rewind intent.
    public func seek(by offset: TimeInterval) async throws {
        guard currentRevision != nil else { throw PlaybackControllerError.noLoadedRevision }
        guard offset.isFinite else { throw PlaybackControllerError.invalidSeek(offset) }
        try await seek(to: livePositionSeconds + offset)
    }

    /// Moves directly to a bounded media time. Backward movement starts a new
    /// causal playback run so a delayed completion from the old run is stale.
    /// With `checkpointing: false` the move makes no store write, so a caller
    /// that answers a person first can write the checkpoint behind it.
    public func seek(to value: TimeInterval, checkpointing: Bool = true) async throws {
        guard currentRevision != nil else { throw PlaybackControllerError.noLoadedRevision }
        guard value.isFinite else { throw PlaybackControllerError.invalidSeek(value) }
        invalidateSeamContinuity()
        let current = livePositionSeconds
        let target = clamp(value)
        let cancelledDeferredEOF: Bool
        if case .some = deferredBackendCompletion {
            cancelledDeferredEOF = true
        } else {
            cancelledDeferredEOF = loadedBackendGeneration.map {
                completionHandledGeneration == $0
            } ?? false
        }
        let owner = beginSeek()
        var generation = owner.generation
        var targetApplied = false
        var shouldResumeOnExit = owner.engine != nil
        defer {
            // A failed save must still preserve transport intent at the applied target.
            if targetApplied, shouldResumeOnExit { _ = resumeSeek(owner, generation: generation) }
            endSeek(owner)
        }
        guard ownsSeek(owner, generation: generation) else { return }
        stageSpeedInterval(endingAt: current)
        do {
            if target < current || cancelledDeferredEOF {
                generation = try await beginNewSession(
                    intent: target < current ? .rewind : .progress,
                    position: target, reloadBackend: true,
                    seekOwner: owner, checkpointing: checkpointing)
            } else {
                backend.currentTime = target
                guard ownsSeek(owner, generation: generation) else { return }
                positionSeconds = target
                speedSavingsBaselineSeconds = target
                completed = target >= durationSeconds
                intent = .progress
                // Explicit listener forward movement is skipped audio, never listening.
                recordManualSkip(seconds: target - current)
                generation = commandGeneration
            }
            targetApplied = true
            updateSeekIntent(owner, generation: generation)
            if checkpointing { try await checkpoint() }
            if owner.engine != nil, owner.wasPlaying {
                shouldResumeOnExit = false
                guard resumeSeek(owner, generation: generation) else {
                    if let itemID { throw PlaybackTransportError.backendRefused(itemID) }
                    return
                }
            }
        } catch is CancellationError where !ownsSeek(owner, generation: generation) {
            // A newer transport command supersedes forward and backward seeks alike.
            return
        }
    }

    public func seekForward(seconds: TimeInterval = 30) async throws { try await seek(by: abs(seconds)) }
    public func seekBackward(seconds: TimeInterval = 15) async throws { try await seek(by: -abs(seconds)) }
    public func rewind(seconds: TimeInterval = 15) async throws { try await seekBackward(seconds: seconds) }

    /// Explicit restart is causally distinct from progress and starts a new
    /// session even when the playhead is already at zero.
    public func restart() async throws {
        guard currentRevision != nil else { throw PlaybackControllerError.noLoadedRevision }
        try await restart(resuming: takeRestartAudioOwnership())
    }

    /// Takes restart ownership at command admission, before a queued Mac
    /// command can wait behind other work.
    @discardableResult
    public func takeRestartAudioOwnership() -> Bool {
        let wasPlaying = backend.isPlaying || isPlaying || speechHeld
        completionHandledGeneration = loadedBackendGeneration
        deferredBackendCompletion = nil
        invalidateBackendRun()
        let generation = commandGeneration
        stopSpeechForTransport()
        if commandGeneration == generation { commandGeneration &+= 1 }
        return wasPlaying
    }

    public func restart(resuming wasPlaying: Bool) async throws {
        guard currentRevision != nil else { throw PlaybackControllerError.noLoadedRevision }
        _ = try await beginNewSession(
            intent: .restart, position: 0, reloadBackend: true, wasPlaying: wasPlaying)
    }

    public func manualCheckpoint() async throws { try await checkpoint() }
    public func pauseAndCheckpoint() async throws { try await pause() }
    public func handlePauseOrQuit() async throws {
        explicitHoldSerial &+= 1
        // A callback already produced by this run remains valid after Pause;
        // the run-start hold serial keeps its completion from auto-advancing.
        backend.pause()
        isPlaying = false
        meterListening()
        try await checkpoint()
    }

    /// Rebuilds the backend after an audio route/configuration change. The
    /// exact playhead and whether it was playing are captured before reload.
    public func recoverFromRouteChange() async throws {
        guard let mediaURL, let loadedItemID = itemID else { throw PlaybackControllerError.noLoadedRevision }
        endOutputLossWatch()
        let wasPlaying = backend.isPlaying || isPlaying || retainedTransportResumeIntent
        let position = livePositionSeconds
        retainedTransportPosition = position
        retainedTransportResumeIntent = wasPlaying
        completionHandledGeneration = loadedBackendGeneration
        backend.stop()
        isPlaying = false
        try reloadBackend(from: mediaURL, itemID: loadedItemID)
        completionHandledGeneration = nil
        recoverableFault = nil
        backend.currentTime = position
        positionSeconds = position
        if wasPlaying {
            beginBackendRun()
            isPlaying = backend.play()
            guard isPlaying else {
                invalidateBackendRun()
                retainedTransportPosition = position
                retainedTransportResumeIntent = true
                throw PlaybackTransportError.backendRefused(loadedItemID)
            }
        } else {
            isPlaying = false
        }
        retainedTransportPosition = nil
        retainedTransportResumeIntent = false
        meterListening()
    }

    private func beginNewSession(
        intent: PlaybackIntent,
        position: TimeInterval,
        reloadBackend: Bool = false,
        seekOwner: SeekOwnership? = nil,
        wasPlaying restartWasPlaying: Bool? = nil,
        checkpointing: Bool = true
    ) async throws -> UInt64 {
        guard currentRevision != nil else { throw PlaybackControllerError.noLoadedRevision }
        endOutputLossWatch()
        stageSpeedInterval(endingAt: livePositionSeconds)
        let wasPlaying = restartWasPlaying ?? (backend.isPlaying || isPlaying)
        let target = clamp(position)
        sessionID = Self.newSessionID()
        sequence = 0
        self.intent = intent
        completed = false
        recoverableFault = nil
        positionSeconds = target
        speedSavingsBaselineSeconds = target
        retainedTransportPosition = target
        retainedTransportResumeIntent = wasPlaying
        if reloadBackend {
            guard let mediaURL, let loadedItemID = itemID else { throw PlaybackControllerError.noLoadedRevision }
            let generation = commandGeneration
            completionHandledGeneration = loadedBackendGeneration
            backend.stop()
            isPlaying = false
            if let seekOwner, !ownsSeek(seekOwner, generation: generation) { throw CancellationError() }
            do {
                try self.reloadBackend(from: mediaURL, itemID: loadedItemID)
            } catch is CancellationError {
                meterListening()
                throw CancellationError()
            } catch {
                if seekOwner == nil || checkpointing { try? await checkpoint() }
                if let seekOwner {
                    guard ownsSeek(seekOwner, generation: generation) else { throw CancellationError() }
                } else {
                    guard commandGeneration == generation else { throw CancellationError() }
                }
                meterListening()
                throw error
            }
            // loadedBackendGeneration.didSet advances commandGeneration exactly once per reload.
            if let seekOwner, !ownsSeek(seekOwner, generation: generation &+ 1) { throw CancellationError() }
            completionHandledGeneration = nil
        }
        let generation = commandGeneration
        // The loaded backend is usable again. Clear the retained stop target
        // before its clock setter can invoke a newer reentrant command.
        retainedTransportPosition = nil
        backend.currentTime = target
        if let seekOwner, !ownsSeek(seekOwner, generation: generation) { throw CancellationError() }
        var startFailure: PlaybackTransportError?
        if seekOwner?.engine == nil, wasPlaying {
            beginBackendRun()
            isPlaying = backend.play()
            if !isPlaying, let loadedItemID = itemID {
                invalidateBackendRun()
                retainedTransportPosition = target
                retainedTransportResumeIntent = true
                startFailure = .backendRefused(loadedItemID)
            }
        } else {
            isPlaying = false
        }
        if isPlaying {
            retainedTransportPosition = nil
            retainedTransportResumeIntent = false
        } else if !wasPlaying {
            retainedTransportResumeIntent = false
        }
        if seekOwner == nil || (startFailure != nil && checkpointing) {
            do {
                try await checkpoint()
            } catch {
                if let startFailure { throw startFailure }
                throw error
            }
        }
        if let seekOwner {
            guard ownsSeek(seekOwner, generation: generation) else { throw CancellationError() }
        } else {
            guard commandGeneration == generation else { throw CancellationError() }
        }
        if let startFailure { throw startFailure }
        meterListening()
        return generation
    }

    /// Rebuilds the backend for loaded media and distinguishes a live route
    /// loss from media that the AV decoder can no longer open.
    private func reloadBackend(from mediaURL: URL, itemID loadedItemID: ItemID) throws {
        do {
            try backend.load(url: mediaURL)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if outputRouteIsUnsafe() {
                throw PlaybackTransportError.routeUnavailable(loadedItemID)
            }
            throw PlaybackTransportError.decodeFailed(loadedItemID)
        }
        loadedBackendGeneration = backend.loadedGeneration
    }

    private func outputRouteIsUnsafe() -> Bool {
        if let source = outputLossSource {
            guard source.monitoringAvailable,
                  let route = source.currentRoute(), route.isAvailable else { return true }
        }
        if let source = interruptions?.routeSource {
            guard source.monitoringAvailable,
                  let route = source.currentRoute(), route.isAvailable else { return true }
        }
        return false
    }
}

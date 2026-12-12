import Foundation
import OSLog
import WiltedDomain

enum LibraryDecoderFinishDisposition: String, Sendable {
    case accepted
    case premature
    case failed
    case stale
}

struct LibraryDecoderFinishEvent: Sendable, Equatable {
    let generation: UInt64
    let playbackRunID: UInt64?
    let disposition: LibraryDecoderFinishDisposition
    let lastCrediblePosition: TimeInterval
    let duration: TimeInterval
}

/// Live decoder adapter that validates natural EOF against monotonic run-local playback evidence.
protocol LibraryDecoderGuardedAudioEngine: LibraryRunAwareCompletingAudioEngine {
    var lastCredibleTime: TimeInterval { get }
    func noteObservedStop()
    func installDecoderFinishHandler(_ handler: @escaping @Sendable (LibraryDecoderFinishEvent) -> Void)
}

extension LibraryPlayer {
    /// Reads a credible playhead without trusting a stopped or reset decoder cursor.
    var crediblePlayhead: TimeInterval {
        guard status == .playing, speechHold == nil, !isRemoteSeeking else { return position }
        if let guarded = engine as? any LibraryDecoderGuardedAudioEngine {
            return clampPosition(guarded.lastCredibleTime)
        }
        let liveTime = engine.currentTime
        guard engine.isPlaying else { return position }
        return clampPosition(liveTime)
    }

    func clampPosition(_ seconds: TimeInterval) -> TimeInterval {
        guard seconds.isFinite else { return position }
        return duration > 0 ? min(max(0, seconds), duration) : max(0, seconds)
    }

    /// Syncs the readout with the engine; the timer calls this while playing.
    func refreshPosition() {
        // A spoken bulletin holds the position as the checkpoint and its time is not listening time.
        guard item != nil, !isRemoteSeeking, speechHold == nil, !holdsOwnPosition else { return }
        guard status == .playing else { return }
        let liveTime = engine.currentTime
        if !engine.isPlaying {
            if engineStoppedAt == nil {
                (engine as? any LibraryDecoderGuardedAudioEngine)?.noteObservedStop()
                engineStoppedAt = ContinuousClock.now
                accrueListening()
                lastAccrual = nil
            }
            // Do not copy a stopped engine's stale or reset playhead into the saved checkpoint.
            guard let stoppedAt = engineStoppedAt,
                  stoppedAt.duration(to: .now) >= engineStopGrace else { return }
            pauseAfterEngineStopGrace()
            return
        }
        if engineStoppedAt != nil { lastAccrual = .now }
        engineStoppedAt = nil
        accrueListening()
        position = clampPosition(liveTime)
    }

    /// Reports listening time and caps gaps caused by a suspended app.
    func accrueListening() {
        guard status == .playing, let last = lastAccrual else { return }
        let now = ContinuousClock.now
        lastAccrual = now
        let gap = last.duration(to: now).components
        let wall = min(Double(gap.seconds) + Double(gap.attoseconds) / 1e18, Self.maxAccrual)
        onListened?(wall, rate)
    }

    func handleDecoderFinish(_ event: LibraryDecoderFinishEvent) {
        processDecoderFinish(event, requiresRunID: true, diagnostics: true, pauseEngineOnFailure: true)
    }

    private func processDecoderFinish(
        _ event: LibraryDecoderFinishEvent,
        requiresRunID: Bool,
        diagnostics: Bool,
        pauseEngineOnFailure: Bool
    ) {
        if let consumed = consumedSpeechEOFRun,
           consumed.generation == event.generation,
           consumed.runID == event.playbackRunID,
           event.disposition == .accepted {
            consumedSpeechEOFRun = nil
            return
        }
        let matchesGeneration = event.generation == loadGeneration && item != nil
        let isCurrentRun = matchesGeneration && (requiresRunID
            ? event.playbackRunID != nil && event.playbackRunID == playbackRunID
            : true)
        let isSpeechHeldRun = matchesGeneration
            && (!requiresRunID || event.playbackRunID != nil)
            && event.playbackRunID == speechHeldRunID
            && speechHeldRunTransportCount == transportCount
        guard isCurrentRun || isSpeechHeldRun else {
            if diagnostics {
                logDecoderFinish(
                    result: .stale,
                    generation: event.generation,
                    position: event.lastCrediblePosition,
                    duration: event.duration)
            }
            return
        }
        switch event.disposition {
        case .stale:
            if diagnostics {
                logDecoderFinish(
                    result: .stale,
                    generation: event.generation,
                    position: event.lastCrediblePosition,
                    duration: event.duration)
            }
        case .failed:
            let credible = speechHold != nil ? position : clampPosition(event.lastCrediblePosition)
            if diagnostics {
                logDecoderFinish(
                    result: .failed,
                    generation: event.generation,
                    position: credible,
                    duration: event.duration)
            }
            playerLog.error("Engine completion reported failure for generation \(event.generation, privacy: .public)")
            if status == .playing {
                pauseForStoppedDecoder(
                    at: speechHold != nil ? nil : credible,
                    pauseEngine: pauseEngineOnFailure)
            }
        case .premature:
            let credible = speechHold != nil ? position : clampPosition(event.lastCrediblePosition)
            if diagnostics {
                logDecoderFinish(
                    result: .premature,
                    generation: event.generation,
                    position: credible,
                    duration: event.duration)
            }
            if speechHold != nil {
                // Keep the speech hold intact, but retire the held decoder run so it cannot claim EOF.
                invalidatePlaybackRun()
                return
            }
            guard isCurrentRun, status == .playing, !isRemoteSeeking, !engine.isPlaying else { return }
            accrueListening()
            pauseForStoppedDecoder(at: credible, pauseEngine: false)
        case .accepted:
            if let runID = event.playbackRunID {
                _ = (engine as? any LibraryRunAwareCompletingAudioEngine)?.consumeSuccessfulCompletion(for: runID)
            }
            let isAutoPaused = status == .paused
                && autoPausedAt?.generation == event.generation
                && autoPausedAt?.transportCount == transportCount
            if speechHold == nil && !isSpeechHeldRun && status != .playing && !isAutoPaused {
                if diagnostics {
                    logDecoderFinish(
                        result: .stale,
                        generation: event.generation,
                        position: event.lastCrediblePosition,
                        duration: event.duration)
                }
                return
            }
            let preEndPosition = speechHold != nil ? position : clampPosition(event.lastCrediblePosition)
            if diagnostics {
                logDecoderFinish(
                    result: .accepted,
                    generation: event.generation,
                    position: preEndPosition,
                    duration: event.duration)
            }
            completeAcceptedRun(
                generation: event.generation,
                callbackRunID: event.playbackRunID,
                isSpeechHeldRun: isSpeechHeldRun)
        }
    }

    func engineFinished(generation: UInt64, playbackRunID callbackRunID: UInt64? = nil, successfully: Bool) {
        let requiresRunID = engine is any LibraryRunAwareCompletingAudioEngine
        if requiresRunID, callbackRunID == nil { return }
        processDecoderFinish(
            LibraryDecoderFinishEvent(
                generation: generation,
                playbackRunID: callbackRunID,
                disposition: successfully ? .accepted : .failed,
                lastCrediblePosition: position,
                duration: duration),
            requiresRunID: requiresRunID,
            diagnostics: false,
            pauseEngineOnFailure: false)
    }

    private func completeAcceptedRun(generation: UInt64, callbackRunID: UInt64?, isSpeechHeldRun: Bool) {
        let completionRunID = callbackRunID ?? speechHeldRunID
        let completionTransportCount = isSpeechHeldRun
            ? speechHeldRunTransportCount ?? transportCount
            : transportCount
        let shouldAutoPlayNext = autoPlayNext && !stopsAfterCurrentItem
        if speechHold != nil {
            guard deferredSpeechEOF == nil else { return }
            deferredSpeechEOF = DeferredSpeechEOF(
                generation: generation, playbackRunID: completionRunID,
                transportCount: completionTransportCount, shouldAutoPlayNext: shouldAutoPlayNext)
            invalidatePlaybackRun()
            return
        }
        if isSpeechHeldRun {
            let deferred = DeferredSpeechEOF(
                generation: generation, playbackRunID: completionRunID,
                transportCount: completionTransportCount, shouldAutoPlayNext: shouldAutoPlayNext)
            finishNaturalCompletion(deferred: deferred)
            return
        }
        autoPausedAt = nil
        if isRemoteSeeking {
            position = crediblePlayhead
            _ = cancelRemoteSeeking()
            return
        }
        finishNaturalCompletion()
    }

    func logDecoderFinish(
        result: LibraryDecoderFinishDisposition,
        generation: UInt64,
        position: TimeInterval,
        duration: TimeInterval
    ) {
        guard let journal else { return }
        var tokens = [
            "decoder-finish",
            "method=audioPlayerDidFinishPlaying",
            "result=\(result.rawValue)"
        ]
        let knownEntryID: ItemID? = if generation == loadGeneration, let current = item?.entryID {
            current
        } else if let previous = previousGenerationEntry, previous.generation == generation {
            previous.entryID
        } else {
            nil
        }
        if let knownEntryID {
            tokens.append("entry=\(knownEntryID.rawValue)")
        }
        if position.isFinite, position >= 0 {
            tokens.append("position=\(String(format: "%.1f", position))")
        }
        if duration.isFinite, duration >= 0 {
            tokens.append("duration=\(String(format: "%.1f", duration))")
        }
        journal.note(tokens.joined(separator: " "))
    }
}

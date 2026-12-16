import AVFoundation
import Foundation
import MediaPlayer
import ObjectiveC
import WiltedLibrary
import WiltedPlayback

// MARK: - Production adapters

private final class LibraryAudioPlaybackToken: NSObject {
    let generation: UInt64
    let runID: UInt64?

    init(generation: UInt64, runID: UInt64?) {
        self.generation = generation
        self.runID = runID
    }
}

nonisolated(unsafe) private var libraryAudioPlaybackTokenKey: UInt8 = 0

/// `AVAudioPlayer` with speed control and completion identity per playback run.
///
/// A separate class from `AVFoundationAudioEngine` because speed needs `enableRate` set before
/// the player prepares, and that engine's player is private to its package.
nonisolated final class LibraryAudioEngine: NSObject, ListenerAudioEngine, LibraryRateAdjustable, LibraryAudioUnloading, LibraryDecoderGuardedAudioEngine, AVAudioPlayerDelegate, @unchecked Sendable {
    /// Bounded scheduling and buffer drain slack for a natural end.
    static let completionToleranceSeconds: TimeInterval = 0.25

    private struct PlaybackRun {
        let generation: UInt64
        let runID: UInt64?
        var startPosition: TimeInterval
        var duration: TimeInterval
        var durationWasRevised = false
        var lastCrediblePosition: TimeInterval
        var mediaSecondsAtLastSample: TimeInterval
        var accruedMediaSeconds: TimeInterval
        var activeSegmentStart: ContinuousClock.Instant?
        var activeRate: Double
        var acceptedCompletion = false

        func playedMediaSeconds(at now: ContinuousClock.Instant) -> TimeInterval {
            guard let start = activeSegmentStart else { return accruedMediaSeconds }
            return accruedMediaSeconds + LibraryAudioEngine.seconds(start.duration(to: now)) * activeRate
        }

        /// Both new samples and the final callback must be reachable from the last trusted point.
        /// Otherwise a cursor jump after a stall can undo the tighter bound just before the end.
        func maxCrediblePosition(at now: ContinuousClock.Instant) -> TimeInterval {
            let elapsedMedia = playedMediaSeconds(at: now)
            let elapsedLimit = startPosition + elapsedMedia
            let mediaSinceSample = max(0, elapsedMedia - mediaSecondsAtLastSample)
            let observedLimit = lastCrediblePosition + mediaSinceSample
            return min(elapsedLimit, observedLimit) + LibraryAudioEngine.completionToleranceSeconds
        }

        mutating func pause(at now: ContinuousClock.Instant) {
            accruedMediaSeconds = playedMediaSeconds(at: now)
            activeSegmentStart = nil
        }

        mutating func resume(at now: ContinuousClock.Instant, rate: Double) {
            accruedMediaSeconds = playedMediaSeconds(at: now)
            activeRate = rate
            activeSegmentStart = now
        }

        mutating func setRate(_ rate: Double, at now: ContinuousClock.Instant) {
            accruedMediaSeconds = playedMediaSeconds(at: now)
            if activeSegmentStart != nil { activeSegmentStart = now }
            activeRate = rate
        }

        /// A direct seek moves the baseline even when the same decoder keeps playing.
        mutating func seek(to target: TimeInterval, at now: ContinuousClock.Instant) {
            startPosition = target
            accruedMediaSeconds = 0
            if activeSegmentStart != nil { activeSegmentStart = now }
            recordPosition(target, at: now)
        }

        private mutating func recordPosition(_ sample: TimeInterval, at now: ContinuousClock.Instant) {
            lastCrediblePosition = sample
            mediaSecondsAtLastSample = playedMediaSeconds(at: now)
        }

        mutating func observeCredibleSample(
            _ sample: TimeInterval, reportedDuration: TimeInterval, at now: ContinuousClock.Instant
        ) {
            guard sample.isFinite, sample > 0, sample < reportedDuration else { return }
            guard sample >= lastCrediblePosition, sample <= maxCrediblePosition(at: now) else { return }
            // A variable-rate file's estimate can change substantially as the decoder reads it.
            if reportedDuration.isFinite, reportedDuration != duration {
                duration = reportedDuration
                durationWasRevised = true
            }
            recordPosition(sample, at: now)
        }

        mutating func canCompleteNaturally(
            at now: ContinuousClock.Instant, stopped: Bool, reportedDuration: TimeInterval
        ) -> Bool {
            guard duration.isFinite, duration > 0 else { return true }
            let progressed = lastCrediblePosition - startPosition > LibraryAudioEngine.completionToleranceSeconds
            // A stopped decoder alone cannot replace a long episode with a much shorter estimate.
            if stopped, progressed, reportedDuration >= lastCrediblePosition,
               reportedDuration < duration, duration - reportedDuration <= 3 {
                duration = reportedDuration
                durationWasRevised = true
            }
            if maxCrediblePosition(at: now) >= duration { return true }
            // A revised estimate can still run slightly long. Require actual observed progress
            // right at the end as well as a successful stop. Elapsed time alone never earns this margin.
            let margin = min(3, max(0.5, duration * 0.01))
            return stopped && progressed && durationWasRevised && duration - lastCrediblePosition <= margin
        }
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        let parts = duration.components
        return max(0, Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
    }

    private let lock = NSLock()
    private let decoderFactory: (URL) throws -> AVAudioPlayer
    private let monotonicNow: @Sendable () -> ContinuousClock.Instant
    private var player: AVAudioPlayer?
    private var generation: UInt64 = 0
    private var sourceURL: URL?
    private var lastCrediblePosition: TimeInterval = 0
    private var currentDecoderNeedsReplacement = false
    private var activePlaybackRunID: UInt64?
    private var untaggedRunActive = false
    private var activeRun: PlaybackRun?
    private var lastFinishedRun: LibraryDecoderFinishEvent?
    private var successfulCompletionRunID: UInt64?
    private var decoderFinishHandler: (@Sendable (LibraryDecoderFinishEvent) -> Void)?
    private var completion: (@Sendable (UInt64, Bool) -> Void)?
    private var runCompletion: (@Sendable (UInt64, UInt64?, Bool) -> Void)?
    private var legacyCompletion: (@Sendable (UInt64) -> Void)?
    private var desiredRate: Float = 1

    init(
        decoderFactory: @escaping (URL) throws -> AVAudioPlayer = { try AVAudioPlayer(contentsOf: $0) },
        monotonicNow: (@Sendable () -> ContinuousClock.Instant)? = nil
    ) {
        self.decoderFactory = decoderFactory
        let clock = ContinuousClock()
        self.monotonicNow = monotonicNow ?? { clock.now }
        super.init()
    }

    var duration: Double {
        lock.withLock {
            if let run = activeRun, run.acceptedCompletion { return run.duration }
            return player?.duration ?? 0
        }
    }
    var isPlaying: Bool { lock.withLock { player?.isPlaying ?? false } }
    var lastCredibleTime: TimeInterval {
        lock.withLock {
            sampleCredibleProgressLocked(at: monotonicNow())
            return lastCrediblePosition
        }
    }
    var currentTime: Double {
        get { lastCredibleTime }
        set {
            lock.withLock {
                guard let currentPlayer = player else {
                    lastCrediblePosition = 0
                    return
                }
                let clamped = clampTimeLocked(newValue, duration: currentPlayer.duration)
                currentPlayer.currentTime = clamped
                lastCrediblePosition = clamped
                let now = monotonicNow()
                if var run = activeRun, isActive(run) {
                    run.seek(to: clamped, at: now)
                    activeRun = run
                }
            }
        }
    }
    var rate: Float {
        get { lock.withLock { desiredRate } }
        set {
            lock.withLock {
                let now = monotonicNow()
                sampleCredibleProgressLocked(at: now)
                let range = PlaybackSpeeds.range
                desiredRate = newValue.isFinite
                    ? min(max(newValue, Float(range.lowerBound)), Float(range.upperBound)) : 1
                player?.rate = desiredRate
                if var run = activeRun, isActive(run) {
                    run.setRate(Double(desiredRate), at: now)
                    activeRun = run
                }
            }
        }
    }

    func load(url: URL) throws { try load(url: url, completionGeneration: 0) }

    func load(url: URL, completionGeneration: UInt64) throws {
        let loaded = try decoderFactory(url)
        configure(loaded, generation: completionGeneration, runID: nil)
        loaded.prepareToPlay()
        lock.withLock {
            let now = monotonicNow()
            sampleCredibleProgressLocked(at: now)
            pauseActiveRunLocked(at: now)
            player?.stop()
            loaded.rate = desiredRate
            player = loaded
            sourceURL = url
            generation = completionGeneration
            lastCrediblePosition = 0
            currentDecoderNeedsReplacement = false
            activePlaybackRunID = nil
            untaggedRunActive = false
            activeRun = nil
            successfulCompletionRunID = nil
        }
    }

    func play() -> Bool {
        lock.withLock {
            guard let currentPlayer = player else { return false }
            currentPlayer.rate = desiredRate
            guard currentPlayer.play() else { return false }
            let now = monotonicNow()
            let rate = Double(desiredRate)
            if var run = activeRun, isActive(run) {
                run.resume(at: now, rate: rate)
                activeRun = run
            } else if activePlaybackRunID == nil {
                let start = clampTimeLocked(lastCrediblePosition, duration: currentPlayer.duration)
                activeRun = makeRun(
                    generation: generation, runID: nil, start: start,
                    duration: currentPlayer.duration, rate: rate, now: now, playing: true)
                untaggedRunActive = true
            }
            // An untagged legacy play can still deliver a late delegate callback.
            currentDecoderNeedsReplacement = true
            return true
        }
    }

    func pause() {
        lock.withLock {
            let now = monotonicNow()
            sampleCredibleProgressLocked(at: now)
            player?.pause()
            pauseActiveRunLocked(at: now)
        }
    }

    func noteObservedStop() {
        lock.withLock {
            guard player?.isPlaying != true else { return }
            pauseActiveRunLocked(at: monotonicNow())
        }
    }

    func clearAudio() {
        lock.withLock {
            let now = monotonicNow()
            sampleCredibleProgressLocked(at: now)
            pauseActiveRunLocked(at: now)
            player?.stop()
            player?.delegate = nil
            player = nil
            sourceURL = nil
            generation &+= 1
            lastCrediblePosition = 0
            currentDecoderNeedsReplacement = false
            activePlaybackRunID = nil
            untaggedRunActive = false
            activeRun = nil
            successfulCompletionRunID = nil
        }
    }

    func installCompletionHandler(_ handler: @escaping @Sendable (UInt64) -> Void) {
        lock.withLock { legacyCompletion = handler }
    }

    func installCompletionHandler(_ handler: @escaping @Sendable (UInt64, Bool) -> Void) {
        lock.withLock { completion = handler }
    }

    @discardableResult
    func setPlaybackRunID(_ runID: UInt64?) -> Bool {
        guard let runID else {
            lock.withLock {
                let now = monotonicNow()
                sampleCredibleProgressLocked(at: now)
                pauseActiveRunLocked(at: now)
                activePlaybackRunID = nil
                untaggedRunActive = false
                successfulCompletionRunID = nil
            }
            return true
        }
        return lock.withLock {
            guard let oldPlayer = player, let sourceURL else { return false }
            let now = monotonicNow()
            sampleCredibleProgressLocked(at: now)
            pauseActiveRunLocked(at: now)
            untaggedRunActive = false
            successfulCompletionRunID = nil
            let startPos = clampTimeLocked(lastCrediblePosition, duration: oldPlayer.duration)
            let rate = Double(desiredRate)
            if !currentDecoderNeedsReplacement {
                attachToken(oldPlayer, generation: generation, runID: runID)
                activePlaybackRunID = runID
                currentDecoderNeedsReplacement = true
                activeRun = makeRun(
                    generation: generation, runID: runID, start: startPos,
                    duration: oldPlayer.duration, rate: rate, now: now, playing: oldPlayer.isPlaying)
                return true
            }
            let resume = oldPlayer.isPlaying
            oldPlayer.pause()
            activePlaybackRunID = nil
            do {
                // A finished callback only identifies its AVAudioPlayer, so each run needs a new decoder.
                let nextPlayer = try decoderFactory(sourceURL)
                configure(nextPlayer, generation: generation, runID: runID)
                nextPlayer.currentTime = startPos
                nextPlayer.rate = desiredRate
                guard nextPlayer.prepareToPlay() else { return false }
                player = nextPlayer
                if resume, !nextPlayer.play() { return false }
                activePlaybackRunID = runID
                lastCrediblePosition = startPos
                activeRun = makeRun(
                    generation: generation, runID: runID, start: startPos,
                    duration: nextPlayer.duration, rate: rate, now: now, playing: resume)
                return true
            } catch {
                return false
            }
        }
    }

    func consumeSuccessfulCompletion(for runID: UInt64) -> Bool {
        lock.withLock {
            guard successfulCompletionRunID == runID else { return false }
            successfulCompletionRunID = nil
            return true
        }
    }

    func installCompletionHandler(_ handler: @escaping @Sendable (UInt64, UInt64?, Bool) -> Void) {
        lock.withLock { runCompletion = handler }
    }

    func installDecoderFinishHandler(_ handler: @escaping @Sendable (LibraryDecoderFinishEvent) -> Void) {
        lock.withLock { decoderFinishHandler = handler }
    }

    func audioPlayerDidFinishPlaying(_ finished: AVAudioPlayer, successfully flag: Bool) {
        guard let token = objc_getAssociatedObject(finished, &libraryAudioPlaybackTokenKey) as? LibraryAudioPlaybackToken else { return }
        let outcome = lock.withLock { () -> (
            event: LibraryDecoderFinishEvent,
            decoderHandler: (@Sendable (LibraryDecoderFinishEvent) -> Void)?,
            runHandler: (@Sendable (UInt64, UInt64?, Bool) -> Void)?,
            handler: (@Sendable (UInt64, Bool) -> Void)?,
            legacy: (@Sendable (UInt64) -> Void)?
        ) in
            let now = monotonicNow()
            if finished === player, finished.isPlaying {
                sampleCredibleProgressLocked(at: now)
            }
            let isCurrentGeneration = token.generation == generation
            guard var run = activeRun,
                  run.generation == token.generation,
                  run.runID == token.runID else {
                let previous: LibraryDecoderFinishEvent? = if let previous = lastFinishedRun,
                    previous.generation == token.generation,
                    previous.playbackRunID == token.runID {
                    previous
                } else {
                    nil
                }
                let event = LibraryDecoderFinishEvent(
                    generation: token.generation,
                    playbackRunID: token.runID,
                    disposition: .stale,
                    lastCrediblePosition: previous?.lastCrediblePosition ?? 0,
                    duration: previous?.duration ?? 0)
                return (event, decoderFinishHandler, runCompletion, completion, legacyCompletion)
            }
            let isActiveRun = isCurrentGeneration
                && finished === player
                && isActive(run)
            let disposition: LibraryDecoderFinishDisposition
            if !isActiveRun || run.acceptedCompletion {
                disposition = .stale
            } else if !flag {
                run.pause(at: now)
                disposition = .failed
            } else if run.canCompleteNaturally(
                at: now, stopped: !finished.isPlaying, reportedDuration: finished.duration
            ) {
                run.pause(at: now)
                run.acceptedCompletion = true
                disposition = .accepted
                if isActiveRun, let runID = token.runID {
                    successfulCompletionRunID = runID
                }
            } else {
                if !finished.isPlaying {
                    run.pause(at: now)
                }
                disposition = .premature
            }
            activeRun = run
            if isActiveRun {
                lastCrediblePosition = run.lastCrediblePosition
            }
            let event = LibraryDecoderFinishEvent(
                generation: token.generation,
                playbackRunID: token.runID,
                disposition: disposition,
                lastCrediblePosition: run.lastCrediblePosition,
                duration: run.duration)
            if disposition == .accepted { lastFinishedRun = event }
            return (event, decoderFinishHandler, runCompletion, completion, legacyCompletion)
        }
        if let decoderHandler = outcome.decoderHandler {
            decoderHandler(outcome.event)
            return
        }
        switch outcome.event.disposition {
        case .accepted:
            if let runHandler = outcome.runHandler {
                runHandler(token.generation, token.runID, true)
            } else if let handler = outcome.handler {
                handler(token.generation, true)
            } else {
                outcome.legacy?(token.generation)
            }
        case .failed:
            if let runHandler = outcome.runHandler {
                runHandler(token.generation, token.runID, false)
            } else {
                outcome.handler?(token.generation, false)
            }
        case .premature, .stale:
            break
        }
    }

    private func clampTimeLocked(_ value: Double, duration: Double) -> Double {
        guard value.isFinite else { return lastCrediblePosition }
        guard duration.isFinite, duration > 0 else { return max(0, value) }
        return min(max(0, value), duration)
    }

    private func pauseActiveRunLocked(at now: ContinuousClock.Instant) {
        if var run = activeRun, isActive(run) {
            run.pause(at: now)
            activeRun = run
            lastCrediblePosition = run.lastCrediblePosition
        }
    }

    private func sampleCredibleProgressLocked(at now: ContinuousClock.Instant) {
        guard let currentPlayer = player else { return }
        guard currentPlayer.isPlaying else {
            pauseActiveRunLocked(at: now)
            return
        }
        let raw = currentPlayer.currentTime
        guard raw.isFinite, raw >= 0 else { return }
        if var run = activeRun, run.generation == generation, isActive(run) {
            if run.activeSegmentStart == nil { run.resume(at: now, rate: Double(desiredRate)) }
            run.observeCredibleSample(raw, reportedDuration: currentPlayer.duration, at: now)
            activeRun = run
            lastCrediblePosition = run.lastCrediblePosition
        }
    }

    private func isActive(_ run: PlaybackRun) -> Bool {
        if let runID = run.runID { return activePlaybackRunID == runID }
        return activePlaybackRunID == nil && untaggedRunActive
    }

    private func makeRun(
        generation: UInt64,
        runID: UInt64?,
        start: TimeInterval,
        duration: TimeInterval,
        rate: Double,
        now: ContinuousClock.Instant,
        playing: Bool
    ) -> PlaybackRun {
        PlaybackRun(
            generation: generation,
            runID: runID,
            startPosition: start,
            duration: duration,
            lastCrediblePosition: start,
            mediaSecondsAtLastSample: 0,
            accruedMediaSeconds: 0,
            activeSegmentStart: playing ? now : nil,
            activeRate: rate)
    }

    private func configure(_ player: AVAudioPlayer, generation: UInt64, runID: UInt64?) {
        player.delegate = self
        player.enableRate = true
        attachToken(player, generation: generation, runID: runID)
    }

    private func attachToken(_ player: AVAudioPlayer, generation: UInt64, runID: UInt64?) {
        objc_setAssociatedObject(player, &libraryAudioPlaybackTokenKey,
                                 LibraryAudioPlaybackToken(generation: generation, runID: runID), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    var decoderForTesting: AVAudioPlayer? { lock.withLock { player } }
}

/// Lock-screen, headset and Control Center transport controls.
@MainActor
final class MediaPlayerLibraryRemoteCommands: LibraryRemoteCommands {
    private let center: MPRemoteCommandCenter
    private var installed: [(command: MPRemoteCommand, token: Any)] = []
    private var skipBack = LibraryPlayer.skipBackSeconds
    private var skipForward = LibraryPlayer.skipForwardSeconds

    init(center: MPRemoteCommandCenter = .shared()) { self.center = center }

    func install(handler: @escaping @MainActor (LibraryRemoteCommand) -> Bool) {
        uninstall()
        publishSkipIntervals()
        add(center.playCommand) { _ in .play }
        add(center.pauseCommand) { _ in .pause }
        add(center.togglePlayPauseCommand) { _ in .togglePlayPause }
        add(center.nextTrackCommand) { _ in Self.transportCommand(forward: true, phase: nil) }
        add(center.previousTrackCommand) { _ in Self.transportCommand(forward: false, phase: nil) }
        add(center.seekForwardCommand) { event in
            guard let phase = (event as? MPSeekCommandEvent)?.type else { return nil }
            return Self.transportCommand(forward: true, phase: phase)
        }
        add(center.seekBackwardCommand) { event in
            guard let phase = (event as? MPSeekCommandEvent)?.type else { return nil }
            return Self.transportCommand(forward: false, phase: phase)
        }
        add(center.skipForwardCommand) { event in
            .skipForward((event as? MPSkipIntervalCommandEvent)?.interval ?? LibraryPlayer.skipForwardSeconds)
        }
        add(center.skipBackwardCommand) { event in
            .skipBackward((event as? MPSkipIntervalCommandEvent)?.interval ?? LibraryPlayer.skipBackSeconds)
        }
        add(center.changePlaybackPositionCommand) { event in
            (event as? MPChangePlaybackPositionCommandEvent).map { .seek(to: $0.positionTime) }
        }
        // CarPlay's speed button follows this command (Apple: CPNowPlayingPlaybackRateButton "uses
        // MPRemoteCommandCenter to observe changes to the playback rate"). Without it enabled and
        // advertising rates, the button reads 0x even while the episode plays.
        center.changePlaybackRateCommand.supportedPlaybackRates = PlaybackSpeeds.all.map { NSNumber(value: $0) }
        add(center.changePlaybackRateCommand) { event in
            (event as? MPChangePlaybackRateCommandEvent).map { .setRate(Double($0.playbackRate)) }
        }
        self.handler = handler
    }

    func setSkipIntervals(back: TimeInterval, forward: TimeInterval) {
        skipBack = back
        skipForward = forward
        publishSkipIntervals()
    }

    private func publishSkipIntervals() {
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: skipForward)]
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: skipBack)]
    }

    func uninstall() {
        for (command, token) in installed { command.removeTarget(token) }
        installed = []
        handler = nil
    }

    /// The actual public command objects whose targets this adapter currently owns.
    var registeredCommands: [MPRemoteCommand] { installed.map(\.command) }

    /// Shared public phase mapping; MPSeekCommandEvent has no public event constructor.
    nonisolated static func transportCommand(forward: Bool, phase: MPSeekCommandEventType?) -> LibraryRemoteCommand? {
        guard let phase else { return forward ? .skipForward(30) : .skipBackward(15) }
        switch phase {
        case .beginSeeking: return .beginSeeking(forward ? .forward : .backward)
        case .endSeeking: return .endSeeking(forward ? .forward : .backward)
        @unknown default: return nil
        }
    }

    /// Dispatches the same semantic mapping as the installed steering/seek targets.
    func dispatchTransport(_ command: MPRemoteCommand, phase: MPSeekCommandEventType? = nil) -> Bool {
        guard registeredCommands.contains(where: { $0 === command }) else { return false }
        if command === center.seekForwardCommand || command === center.seekBackwardCommand {
            guard phase != nil else { return false }
        }
        let forward: Bool
        if command === center.nextTrackCommand || command === center.seekForwardCommand { forward = true }
        else if command === center.previousTrackCommand || command === center.seekBackwardCommand { forward = false }
        else { return false }
        guard let translated = Self.transportCommand(forward: forward, phase: phase) else { return false }
        return handler?(translated) ?? false
    }

    private var handler: (@MainActor (LibraryRemoteCommand) -> Bool)?

    /// The system may call from any thread; the command is delivered on the main actor in order.
    private func add(_ command: MPRemoteCommand, translate: @escaping @Sendable (MPRemoteCommandEvent) -> LibraryRemoteCommand?) {
        command.isEnabled = true
        let token = command.addTarget { [weak self] event in
            guard let translated = translate(event) else { return .commandFailed }
            Task { @MainActor in _ = self?.handler?(translated) }
            return .success
        }
        installed.append((command, token))
    }
}

/// Forwards `AVAudioSession` interruption and route-change notifications.
@MainActor
final class AVAudioSessionEvents: LibrarySessionEvents {
    private var tokens: [NSObjectProtocol] = []
    private var routeReducer = LibraryCarAudioRouteReducer()

    func observe(_ handler: @escaping @MainActor (LibrarySessionEvent) -> Void) {
        #if os(iOS)
        let center = NotificationCenter.default
        routeReducer.observe(currentCarPortUID: Self.singleCarPortUID(AVAudioSession.sharedInstance().currentRoute))
        tokens.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt).map(AVAudioSession.InterruptionOptions.init(rawValue:))
            let interruptionReason = note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt
            let routeDisconnected = interruptionReason == AVAudioSession.InterruptionReason.routeDisconnected.rawValue
            let began = type == .began
            let shouldResume = options?.contains(.shouldResume) ?? false
            MainActor.assumeIsolated {
                guard let self else { return }
                let route = AVAudioSession.sharedInstance()
                let currentUID = Self.singleCarPortUID(route.currentRoute)
                let event: LibrarySessionEvent
                if began {
                    event = self.routeReducer.interruptionEvent(
                        currentCarPortUID: currentUID, routeDisconnected: routeDisconnected,
                        competingAudio: route.isOtherAudioPlaying)
                } else {
                    event = .interruptionEnded(shouldResume: shouldResume)
                }
                handler(event)
            }
        })
        tokens.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt else { return }
            let previous = note.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
            let previousCarPortUID = previous.flatMap(Self.singleCarPortUID)
            MainActor.assumeIsolated {
                guard let self,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
                let session = AVAudioSession.sharedInstance()
                let currentUID = Self.singleCarPortUID(session.currentRoute)
                let oldDeviceUnavailable = reason == .oldDeviceUnavailable
                if oldDeviceUnavailable {
                    let event = self.routeReducer.oldDeviceEvent(
                        previousCarPortUID: previousCarPortUID,
                        competingAudio: session.isOtherAudioPlaying)
                    handler(event)
                }
                self.routeReducer.observe(
                    currentCarPortUID: currentUID,
                    preservingPairedDisconnect: oldDeviceUnavailable && previousCarPortUID != nil && currentUID == nil)
            }
        })
        #endif
    }

    nonisolated private static func singleCarPortUID(_ route: AVAudioSessionRouteDescription) -> String? {
        guard route.outputs.count == 1, let output = route.outputs.first, output.portType == .carAudio else { return nil }
        return output.uid.isEmpty ? nil : output.uid
    }
}

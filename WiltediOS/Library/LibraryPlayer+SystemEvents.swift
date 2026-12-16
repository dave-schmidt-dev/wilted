import Foundation

extension LibraryPlayer {
    func handle(_ event: LibrarySessionEvent) {
        switch event {
        case .interruptionBegan:
            carResume?.noteInterruption(player: self)
            interruptedCarPortUID = nil
            let wasPlaying = isPlaying
            journal?.note("audio-session event=interruption-began playback-intended=\(wasPlaying) engine-playing=\(engine.isPlaying) speech-hold=\(speechHold != nil)")
            pause(reason: "interruption", preservingCarResume: true)
            resumeAfterInterruption = resumeAfterInterruption || wasPlaying
        case let .carInterruptionBegan(portUID):
            carResume?.noteInterruption(player: self, carPortUID: portUID)
            interruptedCarPortUID = portUID
            let wasPlaying = isPlaying
            journal?.note("audio-session event=interruption-began playback-intended=\(wasPlaying) engine-playing=\(engine.isPlaying) speech-hold=\(speechHold != nil)")
            pause(reason: "interruption", preservingCarResume: true)
            resumeAfterInterruption = resumeAfterInterruption || wasPlaying
        case let .interruptionEnded(shouldResume):
            let eligibleHint = carResume?.handleInterruptionEnd(
                shouldResume: shouldResume, interruptedCarPortUID: interruptedCarPortUID) ?? shouldResume
            let resume = resumeAfterInterruption && eligibleHint && item != nil
            journal?.note("audio-session event=interruption-ended should-resume=\(shouldResume) resume-requested=\(resume) item-loaded=\(item != nil)")
            resumeAfterInterruption = false
            interruptedCarPortUID = nil
            if resume { handle(LibraryRemoteCommand.play) }
        case .routeLost:
            // Never resumes on its own: audio must not jump to the speaker when headphones leave.
            carResume?.cancelAttemptForLostRoute()
            journal?.note("audio-session event=route-lost playback-intended=\(isPlaying) speech-hold=\(speechHold != nil)")
            pause(reason: "routeLost", preservingCarResume: true)
        case let .carRouteLost(portUID):
            carResume?.routeDisconnected(portUID: portUID, player: self)
            journal?.note("audio-session event=route-lost playback-intended=\(isPlaying) speech-hold=\(speechHold != nil)")
            pause(reason: "routeLost", preservingCarResume: true)
        }
    }
}

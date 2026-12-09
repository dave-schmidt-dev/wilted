import Foundation

extension LibraryPlayer {
    func handle(_ event: LibrarySessionEvent) {
        switch event {
        case .interruptionBegan:
            let wasPlaying = isPlaying
            journal?.note("audio-session event=interruption-began playback-intended=\(wasPlaying) engine-playing=\(engine.isPlaying) speech-hold=\(speechHold != nil)")
            pause(reason: "interruption")
            resumeAfterInterruption = resumeAfterInterruption || wasPlaying
        case let .interruptionEnded(shouldResume):
            let resume = resumeAfterInterruption && shouldResume && item != nil
            journal?.note("audio-session event=interruption-ended should-resume=\(shouldResume) resume-requested=\(resume) item-loaded=\(item != nil)")
            resumeAfterInterruption = false
            if resume { handle(LibraryRemoteCommand.play) }
        case .routeLost:
            // Never resumes on its own: audio must not jump to the speaker when headphones leave.
            journal?.note("audio-session event=route-lost playback-intended=\(isPlaying) speech-hold=\(speechHold != nil)")
            pause(reason: "routeLost")
        }
    }
}

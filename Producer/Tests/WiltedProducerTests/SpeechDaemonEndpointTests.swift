import Foundation
import Testing
@testable import WiltedProducer

/// One resolver names the speech daemon socket for the capability probe, the narration
/// coordinator and the transcription worker (which inherits the same environment).
struct SpeechDaemonEndpointTests {
    private let home = URL(fileURLWithPath: "/Users/someone", isDirectory: true)

    @Test func theDefaultSocketLivesUnderTheProjectStateDirectoryOfTheHome() {
        let url = SpeechDaemonEndpoint.socketURL(home: home, environment: [:])
        #expect(url.path == "/Users/someone/Developer/Projects/speech-stack/.state/speechd.sock")
        #expect(SpeechDaemonEndpoint.socketURL(home: home, environment: ["SPEECH_STACK_STATE_DIR": ""]) == url,
                "an empty override is not an override")
    }

    @Test func theStateDirectoryVariableMovesTheSocketForEveryCaller() {
        let env = ["SPEECH_STACK_STATE_DIR": "/tmp/alt-state"]
        #expect(SpeechDaemonEndpoint.socketURL(home: home, environment: env).path == "/tmp/alt-state/speechd.sock")
        #expect(SpeechDaemonEndpoint.stateDirectoryVariable == "SPEECH_STACK_STATE_DIR")
    }
}

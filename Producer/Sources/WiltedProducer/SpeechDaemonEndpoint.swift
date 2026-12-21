import Foundation

/// The one place that decides which speech daemon socket Wilted talks to.
///
/// The transcription worker is a child process that inherits Wilted's environment and dials the
/// socket under `SPEECH_STACK_STATE_DIR` when that variable is set. Settings' capability probe,
/// the narration coordinator and the inventory check resolve the same path here, so none of them
/// can read a different daemon from the one a preparation will use.
public enum SpeechDaemonEndpoint {
    public static let stateDirectoryVariable = "SPEECH_STACK_STATE_DIR"
    public static let socketName = "speechd.sock"

    /// `SPEECH_STACK_STATE_DIR/speechd.sock` when the variable is set and non-empty, otherwise
    /// the default project state directory under `home`.
    public static func socketURL(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let override = environment[stateDirectoryVariable], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true).appending(path: socketName)
        }
        return home.appending(path: "Developer/Projects/speech-stack/.state/\(socketName)")
    }
}

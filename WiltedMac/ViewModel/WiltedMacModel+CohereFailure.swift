import Foundation
import WiltedProducer

extension WiltedMacModel {
    /// Fixed, actionable text for a preparation that failed inside the Cohere 2B Q4 path.
    ///
    /// Chosen from the worker's typed `cohere-*` code only; the worker's own message never
    /// reaches a row. Every sentence names what the owner can do next. `nil` for any other error,
    /// so Parakeet and unrelated failures keep their existing wording.
    /// `hasPreparedCopy` is true only for an explicit re-preparation of an episode already prepared.
    nonisolated static func cohereFailureGuidance(for error: any Error, hasPreparedCopy: Bool = false) -> String? {
        guard case let PodcastPreparationError.workerFailed(code, _) = error, code.hasPrefix("cohere-") || code == "transcription-model-unsupported" else {
            return nil
        }
        switch code {
        case "transcription-model-unsupported":
            // A job saved by a newer build names a model this one lacks; it never ran as Parakeet.
            return hasPreparedCopy
                ? "A newer Wilted queued this with another speech model. Update Wilted or use Prepare Again"
                : "A newer Wilted queued this with another speech model. Update Wilted or Retry it"
        case "cohere-assets-missing", "cohere-assets-invalid":
            return "Install Cohere 2B Q4 with \(WiltedManagedAssets.cohereInstallCommand)"
        case "cohere-unknown-model":
            return "Reopen Wilted to update the speech worker"
        case "cohere-provenance-mismatch", "cohere-revision-mismatch":
            // The speech service serves another revision than this build expects. Retrying or
            // preparing again hits the same mismatch, so the fix is on the speech service side.
            return "The speech service has a different Cohere 2B Q4 revision. "
                + "Update the speech service or install the expected one with \(WiltedManagedAssets.cohereInstallCommand)"
        case "cohere-revision-changed":
            // Prepare Again needs an earlier successful preparation; a first-time job retries.
            return hasPreparedCopy ? "Cohere 2B Q4 changed. Use Prepare Again" : "Cohere 2B Q4 changed. Retry it"
        case "cohere-untimed-transcript":
            return "Cohere timing failed. Retry or use Parakeet"
        default:
            return "Cohere 2B Q4 failed. Retry, or check Cohere in Tools & Models"
        }
    }
}

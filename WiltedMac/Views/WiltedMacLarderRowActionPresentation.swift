import Foundation

/// What a Larder row's preparation action button and status line say for a queued job.
///
/// The button names what pressing it does, and the status line names the state, so the two
/// never repeat each other. A deferred (off-peak) row offers "Prepare now"; a plain queued row
/// offers "Cancel". Kept pure so the wording is unit-testable without a view.
struct WiltedMacLarderRowActionPresentation: Equatable {
    /// Which queued kind the row is in.
    enum Kind: Equatable {
        /// Admitted under an off-peak policy and waiting for the window.
        case deferredForOffPeak
        /// Waiting for the preparation slot, not deferred.
        case queued
    }

    let kind: Kind
    /// The button title, which keeps the 64-point action slot.
    let buttonTitle: String
    /// The status line beside the date, naming the state and where it will run.
    let statusLine: String
    /// The hover tooltip for the button.
    let help: String
    /// The VoiceOver label for the button.
    func accessibilityLabel(episodeTitle: String) -> String {
        switch kind {
        case .deferredForOffPeak: "Prepare \(episodeTitle) now"
        case .queued: "Cancel preparing \(episodeTitle)"
        }
    }

    /// - Parameters:
    ///   - kind: The queued kind of the row.
    ///   - location: Where the episode will transcribe, for example "Google Cloud".
    init(kind: Kind, location: String) {
        self.kind = kind
        switch kind {
        case .deferredForOffPeak:
            buttonTitle = "Prepare now"
            statusLine = "Waiting for off-peak · \(location)"
            help = "Waiting for off-peak. Prepare now instead of waiting"
        case .queued:
            buttonTitle = "Cancel"
            statusLine = "Queued · \(location)"
            help = "Queued. Cancel preparing this episode"
        }
    }
}

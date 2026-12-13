import Foundation

/// A user-facing projection of podcast preparation ownership.
/// It deliberately omits URLs, scope identifiers, and journal details.
public struct CloudPreparationSettingsSummary: Equatable, Sendable {
    /// The verified or pending owner state shown in Settings.
    public enum Phase: Equatable, Sendable {
        case checking
        case local
        case activationPending
        case cloudUnverified
        case cloudConnected
        case returnPending
        case applyingLocal
        case blocked
        case unavailable
    }

    /// The user-facing state category.
    public let phase: Phase
    /// The selected feed's display name, when the current owner is safe to show.
    public let feedName: String?
    /// A blocker or next step, without exposing internal transfer details.
    public let reason: String?

    /// Creates a sanitized Settings projection.
    public init(phase: Phase, feedName: String? = nil, reason: String? = nil) {
        self.phase = phase
        self.feedName = feedName
        self.reason = reason
    }

    /// A concise statement of who prepares episodes or whether ownership is pending.
    public var statusLine: String {
        switch phase {
        case .checking: "Checking saved preparation status…"
        case .local: "Your Mac prepares episodes locally."
        case .activationPending: "Cloud preparation is waiting to finish activation."
        case .cloudUnverified: "Current preparation ownership is not verified."
        case .cloudConnected: "Cloud preparation is active for this feed."
        case .returnPending: "The Mac is waiting for cloud preparation to return."
        case .applyingLocal: "The Mac is applying the returned preparation data."
        case .blocked: "Preparation ownership needs review."
        case .unavailable: "Your Mac prepares episodes locally."
        }
    }

    /// The selected feed label, or nil when no feed may be shown.
    public var feedLine: String? {
        guard let feedName, !feedName.isEmpty else { return nil }
        return "Feed: \(feedName)"
    }
}

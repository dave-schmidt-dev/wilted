import Foundation
import WiltedDomain

/// The scrubber's two end labels. Pure, so the sign and rounding are a test.
enum WiltedMacScrubberLabels {
    static func elapsed(_ position: TimeInterval) -> String {
        WiltedDuration.clock(position)
    }

    /// Time left with a leading minus, never negative: a position past the
    /// end reads `-0:00` rather than a negative clock.
    static func remaining(position: TimeInterval, duration: TimeInterval) -> String {
        "-" + WiltedDuration.clock(max(0, duration - position))
    }
}

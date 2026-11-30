import Foundation
import WiltedLibrary

/// The follow-along rules for the transcript view, kept pure so they do not depend on SwiftUI.
enum LibraryTranscriptFollow {
    /// Index of the cue covering `seconds`: the last one whose start has passed, the same rule as
    /// `LibraryTranscript.cue(at:)`. Nil before the first cue, for no position, or for a
    /// non-finite one.
    static func currentIndex(in cues: [LibraryTranscriptCue], at seconds: Double?) -> Int? {
        guard let seconds, seconds.isFinite else { return nil }
        var low = 0, high = cues.count - 1
        var found: Int?
        while low <= high {
            let mid = (low + high) / 2
            if cues[mid].start <= seconds { found = mid; low = mid + 1 } else { high = mid - 1 }
        }
        return found
    }

    /// Whether a cue change may animate its way into view. Reduce Motion still moves the list to
    /// the new line; it just arrives without the travel.
    static func shouldAnimateAutoScroll(reduceMotion: Bool) -> Bool { !reduceMotion }

    /// The position to seek to for a tapped cue, only when this transcript's entry is playing.
    static func seekTarget(for cue: LibraryTranscriptCue, isPlayingItem: Bool) -> Double? {
        isPlayingItem ? cue.start : nil
    }

    /// "12:03" or "1:02:03" label for a cue's start.
    static func timecode(_ seconds: Double) -> String { LibraryClockFormat.duration(seconds) }
}

/// The reader's follow-along choice for one timed transcript.
///
/// Following starts on. Scrolling by hand or moving VoiceOver focus to a line is the reader
/// taking the list over: playback then never moves it, however far it advances, until the
/// Follow playback switch hands control back.
struct LibraryTranscriptFollowState: Equatable {
    /// Whether playback may keep the current cue in view.
    private(set) var isFollowing = true

    /// Whether a cue change may scroll the list now.
    var shouldAutoScroll: Bool { isFollowing }

    /// The reader scrolled or moved focus: the list is theirs from the first movement, and stays
    /// theirs after the gesture ends.
    mutating func readerTookOver() { isFollowing = false }

    /// A focus change to another cue is a reading position. Restored focus on the current cue
    /// alone does not count as the reader taking over.
    mutating func accessibilityFocusChanged(to cue: Int?, currentCue: Int?) {
        guard let cue, cue != currentCue else { return }
        readerTookOver()
    }

    /// If playback moves away from a cue VoiceOver is still reading, keep that line in place.
    mutating func playbackAdvanced(to currentCue: Int?, focusedCue: Int?) {
        guard isFollowing, let focusedCue, focusedCue != currentCue else { return }
        readerTookOver()
    }

    /// The Follow playback switch, the explicit way back to following.
    mutating func setFollowing(_ following: Bool) { isFollowing = following }

    /// A new transcript starts by following its own line.
    mutating func reset() { isFollowing = true }
}

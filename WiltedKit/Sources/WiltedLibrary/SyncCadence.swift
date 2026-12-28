import Foundation

/// Every steady-state interval of the library sync, in one place, so the request rate of both
/// devices is read and changed here and pinned by tests.
///
/// Each device has ONE sync tick (`SyncTick`) every `tickInterval`, and everything periodic batches
/// into it: polls, publishes, position checkpoints, the intent index, pending-decision checks.
/// Nothing runs faster. A user action (a decision, a media request, a play start) may send its own
/// write at once as a single operation, but the read that confirms it waits for the next round.
/// After a rate limit the whole tick waits out the server's Retry-After (see `TransportGate`).
/// Real use is pausing on one device, walking away, then starting on the other, so 30 s is enough.
public enum SyncCadence {
    /// The one sync round of a device: the Mac while it runs, the phone while it is in front, playing,
    /// or has a pending request.
    public static let tickInterval: TimeInterval = 30
    /// The phone's idle timer while backgrounded, not playing and no car is connected: one round an hour.
    /// iOS may delay or skip the separate background refresh request, so this is a budget, not a guarantee.
    public static let phoneIdleInterval: TimeInterval = 3600
    /// Minimum spacing for purely idle push-prompted rounds, separate from the periodic idle timer.
    public static let phoneIdlePushInterval: TimeInterval = 300
    /// Live check for a connected, paused car while the phone UI is inactive.
    public static let phoneCarPlayPausedInterval: TimeInterval = 300
    /// Minimum spacing between phone wake records, so many Mac writes wake the phone at most once per 20 minutes.
    public static let phoneWakeMinimumSpacing: TimeInterval = 1200
    /// Pinned maximum phone wake records per hour from the Mac.
    public static let phoneWakesPerHour: Int = 3
    /// How long one phone wake record read or save may run before it is abandoned.
    public static let phoneWakeRequestTimeout: TimeInterval = 10
    /// How long one wake-subscription pass (an owner lookup and up to five subscription requests) may
    /// run before it is abandoned and tried again on a later round. It never holds a round.
    public static let phoneWakeSubscriptionTimeout: TimeInterval = 30
    /// The Mac reads intents and every device's playback records this often, playing or not.
    public static let pollInterval: TimeInterval = tickInterval
    /// Pinned requests per idle hour for the Mac (one request per 30 s tick).
    public static let macIdleRequestsPerHour: Int = 120
    /// Explicit maximum hourly rate for purely idle push-prompted rounds.
    public static let phoneIdlePushRoundsPerHour: Int = 12
    /// One periodic idle timer round per phone idle hour.
    public static let phoneIdleTimerRoundsPerHour: Int = 1
    /// A playing device republishes its position this often (one NowPlaying and one Progress write).
    public static let playingPublishInterval: TimeInterval = tickInterval
    /// The phone looks at the other devices this often while it plays.
    public static let phoneObserveInterval: TimeInterval = tickInterval
    /// The Mac rereads its stored positions for publishing this often while nothing plays.
    public static let storedPositionRefreshInterval: TimeInterval = 60
    /// The phone fetches the library state (the Mac's published Larder) every this many active rounds
    /// (every 5 min at 30 s), and on every hourly idle-timer round. A silent push, pull, foreground or
    /// pending decision fetches it at once. Playback records and media offers ride every batched read.
    public static let phoneStateEveryRounds = 10
    /// The Mac's whole-zone peer scan runs every this many polls (every `pollInterval` times this)
    /// while it knows no other device. The scan is the costliest read there is.
    public static let rediscoverEveryCycles = 4
    /// The same once another device is known: a second phone is rare, so the scan is rare (every 20 min).
    public static let rediscoverEveryCyclesWithPeers = 40
    /// A playing record older than this is presumed dead (three publish cadences).
    public static let staleAfter: TimeInterval = playingPublishInterval * 3
    /// A device reading a playing record advances its position by the record's age at most this
    /// far: a live device republishes within `playingPublishInterval`, so more is a dead one.
    public static let maxPlayingAdvance: TimeInterval = playingPublishInterval * 1.5
    /// The pause before the one confirming fetch after a takeover.
    public static let takeoverSettleDelay: TimeInterval = 1
    /// The Mac handoff tick. It performs no request by itself; publishes are paced by
    /// `playingPublishInterval` and reads by the poller.
    public static let macTickInterval: TimeInterval = 2
    /// First wait after a rate limit or service-unavailable reply, doubling per consecutive one.
    public static let backoffBase: TimeInterval = 5
    /// The longest a shared gate stays closed.
    public static let backoffCap: TimeInterval = 300
}

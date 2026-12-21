import Foundation
import os

/// An error `withRetries` must never retry and `drain` must not treat as the
/// whole automation pass stopping -- only this one claim is done, for reasons
/// bounded retry cannot fix (the user cancelled it, or it needs a person).
protocol WiltedAutomationNonRetryable: Error {}

/// What prompted an automation evaluation.
///
/// Wilted automates only while it is open, so these are the two moments it can
/// notice: the window opening, and a timer inside a window that is already
/// open. A closed app and a sleeping Mac do no work, and a missed interval
/// becomes eligible at the next one of these rather than being made up.
enum WiltedAutomationTrigger: Equatable, Sendable {
    case launch
    case openWindowTick
}

/// One evaluation's decision, as data.
///
/// Separating the decision from the work is what makes the schedule testable
/// without a store, a network, or a clock that moves on its own.
struct WiltedAutomationPlan: Equatable, Sendable {
    let shouldRefresh: Bool
    /// How many of one feed's newly admitted episodes this refresh may claim.
    let perFeedDownloadLimit: Int
    /// The ceiling across the whole refresh. `nil` means the per-feed limit is
    /// the only bound, which is what the per-feed policies ask for.
    let refreshDownloadBudget: Int?

    static let idle = WiltedAutomationPlan(shouldRefresh: false, perFeedDownloadLimit: 0,
                                           refreshDownloadBudget: nil)

    /// What one feed may claim given what earlier feeds in the same refresh took.
    func limit(remainingBudget: Int?) -> Int {
        guard let remainingBudget else { return perFeedDownloadLimit }
        return max(0, min(perFeedDownloadLimit, remainingBudget))
    }
}

/// The disposition of one completed automatic download.
enum WiltedAutomationPreparationPlan: Equatable, Sendable {
    case prepareNow
    case deferUntilOffPeak
    case skip
}

/// What automation is doing, for a surface to show and a listener to stop.
enum WiltedAutomationStatus: Equatable, Sendable {
    case idle
    case refreshing(feedsRemaining: Int)
    case downloading(episode: String, remaining: Int)
    case retrying(afterSeconds: TimeInterval, attempt: Int)
    case failed(String)
    case cancelled
    /// `failed` counts feeds whose refresh failed plus claimed episodes whose
    /// download failed to start. Both stay eligible for a later pass.
    case finished(refreshed: Int, downloaded: Int, failed: Int)
}

/// A fault automation raises rather than reporting work it did not do.
enum WiltedAutomationFault: Error, Equatable, WiltedAutomationNonRetryable {
    /// A durable claim whose episode is not in the loaded library. The claim
    /// stays, so a later launch can retry it once the library is whole.
    case claimedEpisodeMissing(String)
    /// `downloadEpisode` guard-returned without inserting a task (coordinator
    /// nil, or the episode ID failed to parse), so there is nothing to await.
    /// Without this the claim would count as downloaded rather than as a
    /// download automation never actually started.
    case downloadNotStarted(String)
    /// A possible-duplicate flag (or an unreadable flag list) held the episode after its claim was
    /// listed. Nothing was started and nothing failed: the claim stays for the owner's answer, so
    /// the pass counts it as neither downloaded nor failed.
    case downloadHeld(String)
}

/// What stopped some or all of a pass's feed refreshes.
struct WiltedAutomationRefreshFailure: Sendable {
    /// The first error the pass met.
    let error: Error
    /// The feed that raised it. `nil` when the feed list itself could not be read.
    var feed: URL?
    /// How many feeds failed.
    var failedFeeds = 0
}

/// Policy evaluation, scheduling metadata, serialised admission, retry, and
/// cancellation for app-open automation.
///
/// It deliberately owns none of the truth it acts on. Whether an episode is
/// downloaded, preparing, or failed is `LocalLibraryStore`'s answer and the
/// preparation journal's; duplicating it here would create a second version of
/// the same fact that can disagree after a crash. What this owns is the
/// decision to start work and the claim that stops two callers starting it
/// twice.
actor WiltedAutomationCoordinator {
    /// The work automation performs, injected so scheduling can be tested
    /// without a network, a store, or real time passing.
    struct Operations: Sendable {
        /// Feeds eligible for automatic refresh, in a stable order.
        var enabledFeedURLs: @Sendable () async throws -> [URL]
        /// Refreshes one feed and claims up to `limit` of the episodes that
        /// exact refresh admitted, in the same store save. Returns the claimed
        /// episode IDs.
        var refreshFeed: @Sendable (URL, Int) async throws -> [String]
        /// Starts one claimed episode's download. Idempotent per episode.
        var startDownload: @Sendable (String) async throws -> Void
        /// Claims that outlived the process that made them.
        var unfinishedClaims: @Sendable () async throws -> [String]
    }

    /// Brackets the feed-refresh loop, and only that loop, so Feeds can show
    /// an automatic refresh the way it shows a manual one. `begin` returns
    /// `false` when a refresh it does not own is already running; the pass
    /// then skips its refresh rather than fetching every feed twice.
    struct RefreshActivity: Sendable {
        var begin: @Sendable () async -> Bool
        var end: @Sendable () async -> Void

        static let untracked = RefreshActivity(begin: { true }, end: {})
    }

    /// How many times a transient failure is retried, and how long the waits
    /// grow. Bounded because an automatic loop that never gives up is a way to
    /// hammer a feed host from a machine nobody is watching.
    static let maximumRetries = 3
    static let baseRetryDelay: TimeInterval = 2

    private static let automationLog = Logger(subsystem: "com.zerodelta.wilted.mac", category: "Automation")
    private let operations: Operations
    private let now: @Sendable () -> Date
    private let settings: @Sendable () async -> WiltedAutomationSettings
    private let lastRefreshSuccess: @Sendable () async -> Date?
    private let recordRefreshSuccess: @Sendable (Date) async -> Void
    private let refreshFailure: @Sendable (WiltedAutomationRefreshFailure) async -> Void
    private let report: @Sendable (WiltedAutomationStatus) async -> Void
    private let refreshActivity: RefreshActivity
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    private var running: Task<Void, Never>?
    /// Whether the last feed loop ended in `.failed`. `launch` re-reports it
    /// after reconcile, whose own terminal status would otherwise replace it.
    private var lastRefreshFailed = false

    init(
        operations: Operations,
        settings: @escaping @Sendable () async -> WiltedAutomationSettings,
        lastRefreshSuccess: @escaping @Sendable () async -> Date?,
        recordRefreshSuccess: @escaping @Sendable (Date) async -> Void,
        report: @escaping @Sendable (WiltedAutomationStatus) async -> Void,
        refreshFailure: @escaping @Sendable (WiltedAutomationRefreshFailure) async -> Void = { _ in },
        refreshActivity: RefreshActivity = .untracked,
        now: @escaping @Sendable () -> Date = Date.init,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
    ) {
        self.operations = operations
        self.settings = settings
        self.lastRefreshSuccess = lastRefreshSuccess
        self.recordRefreshSuccess = recordRefreshSuccess
        self.refreshFailure = refreshFailure
        self.report = report
        self.refreshActivity = refreshActivity
        self.now = now
        self.sleep = sleep
    }

    // MARK: - Decision

    /// Whether this trigger should refresh. Refresh only admits feed metadata;
    /// an undecided Feeds episode cannot be claimed, downloaded, or prepared.
    ///
    /// `onLaunch` refreshes on each launch, which is what the setting says. The
    /// persisted timestamp is what stops an interval tick repeating work the
    /// launch already did, and what makes a missed interval eligible at the next
    /// open rather than immediately overdue forever.
    static func plan(
        settings: WiltedAutomationSettings,
        trigger: WiltedAutomationTrigger,
        lastRefreshSuccess: Date?,
        now: Date
    ) -> WiltedAutomationPlan {
        let shouldRefresh: Bool
        switch settings.refreshPolicy {
        case .manual:
            shouldRefresh = false
        case .onLaunch:
            shouldRefresh = trigger == .launch
        case let .whileOpen(everyHours: hours):
            guard let last = lastRefreshSuccess else {
                shouldRefresh = true
                break
            }
            shouldRefresh = now.timeIntervalSince(last) >= Double(hours) * 3_600
        }
        guard shouldRefresh else { return .idle }
        return WiltedAutomationPlan(
            shouldRefresh: true,
            perFeedDownloadLimit: 0,
            refreshDownloadBudget: nil
        )
    }

    /// Decides whether a completed automatic download may enter preparation.
    ///
    /// The caller supplies time so an off-peak boundary is deterministic in
    /// tests and never needs a timer or a sleep. The end is exclusive: a
    /// 22:00–06:00 window accepts 05:59 but not 06:00.
    static func preparationPlan(
        processingPolicy: WiltedAutomationProcessingPolicy,
        at date: Date,
        calendar: Calendar = .current
    ) -> WiltedAutomationPreparationPlan {
        switch processingPolicy {
        case .immediate:
            return .prepareNow
        case .manual:
            return .skip
        case let .offPeak(window):
            let components = calendar.dateComponents([.hour, .minute], from: date)
            let minute = (components.hour ?? 0) * 60 + (components.minute ?? 0)
            let start = window.start.hour * 60 + window.start.minute
            let end = window.end.hour * 60 + window.end.minute
            let eligible = start < end
                ? minute >= start && minute < end
                : minute >= start || minute < end
            return eligible ? .prepareNow : .deferUntilOffPeak
        }
    }

    // MARK: - Running

    /// Evaluates and, if the policy allows, runs one refresh-and-download pass.
    ///
    /// At most one pass runs at a time. A second call while a pass is in flight
    /// is a no-op rather than a queue, because the pass it would duplicate is
    /// already claiming the episodes it would claim.
    func run(trigger: WiltedAutomationTrigger) async {
        guard running == nil else { return }
        let task = Task { await self.performPass(trigger: trigger) }
        running = task
        await Self.awaitForwardingCancellation(task)
        running = nil
    }

    /// This launch's refresh, then last session's claims.
    ///
    /// Resuming first held a due refresh behind every stranded transfer, and
    /// Feeds said "Last refreshed 23 hours ago" for as long as they took. The
    /// cost is the other way round now: episodes the refresh admits with Auto
    /// download (`automaticRefresh` returns their claims) download before the
    /// stranded ones resume. Both finish; only their order changes.
    func launch() async {
        lastRefreshFailed = false
        await run(trigger: .launch)
        await reconcile()
        if lastRefreshFailed, !Task.isCancelled { await report(.failed(Self.failureLabel)) }
    }

    /// Stops the pass in flight. The claims it already made stay durable, and
    /// the next launch reconciles them.
    func cancel() {
        running?.cancel()
    }

    /// Resumes the eligible claims supplied by the model. The model filters
    /// this list to episodes the listener has kept in Larder, so a legacy
    /// automatic claim cannot turn an undecided Feeds row into work.
    ///
    /// A claim is durable and a running download is not, so a crash mid-transfer
    /// leaves a `queued` or `downloading` record with nothing behind it. The
    /// store is the only thing that knows which episodes those are.
    ///
    /// Takes the same single-pass slot as `run`, because a reconcile and a pass
    /// would otherwise drain the same claims concurrently.
    func reconcile() async {
        guard running == nil else { return }
        let task = Task { await self.performReconcile() }
        running = task
        await Self.awaitForwardingCancellation(task)
        running = nil
    }

    /// The pass runs in its own unstructured task, which does not inherit the
    /// caller's cancellation; without this, cancelling the caller (closing the
    /// window) left the pass running until it finished on its own.
    private static func awaitForwardingCancellation(_ task: Task<Void, Never>) async {
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func performReconcile() async {
        let claims: [String]
        do {
            claims = try await operations.unfinishedClaims()
        } catch {
            await report(.failed(Self.failureLabel))
            return
        }
        guard !claims.isEmpty else { return }
        let outcome = await drain(claims)
        // Terminal, because the launch pass now runs before this rather than
        // after it, and nothing else would replace the last `.downloading`.
        await report(Task.isCancelled
            ? .cancelled
            : .finished(refreshed: 0, downloaded: outcome.downloaded, failed: outcome.failed))
    }

    private enum RefreshOutcome {
        /// Failed or cancelled; the status is already reported.
        case stopped
        case refreshed(Int, claimed: [String], failed: Int)
    }

    private func performPass(trigger: WiltedAutomationTrigger) async {
        let plan = Self.plan(settings: await settings(), trigger: trigger,
                             lastRefreshSuccess: await lastRefreshSuccess(), now: now())
        guard plan.shouldRefresh else {
            await report(.idle)
            return
        }
        // A manual refresh owns Feeds. Skipping writes no timestamp, so the
        // next tick re-evaluates.
        guard await refreshActivity.begin() else {
            await report(.idle)
            return
        }
        let outcome = await refreshFeeds(plan)
        // One exit for every outcome, and before any download, so Feeds shows
        // the feed loop and nothing else.
        await refreshActivity.end()
        guard case let .refreshed(refreshed, claimed, feedsFailed) = outcome else { return }
        let downloads = await drain(claimed)
        if Task.isCancelled {
            await report(.cancelled)
        } else {
            await report(.finished(refreshed: refreshed, downloaded: downloads.downloaded,
                                   failed: feedsFailed + downloads.failed))
        }
    }

    /// The feed loop alone, so `performPass` can end the refresh activity in
    /// one place whatever the outcome.
    private func refreshFeeds(_ plan: WiltedAutomationPlan) async -> RefreshOutcome {
        lastRefreshFailed = false
        let feeds: [URL]
        do {
            feeds = try await withRetries { try await self.operations.enabledFeedURLs() }
        } catch is CancellationError {
            await report(.cancelled)
            return .stopped
        } catch {
            await refreshFailure(.init(error: error))
            lastRefreshFailed = true
            Self.automationLog.error(
                "Enabled feed list failed: \(Self.loggableFailure(error), privacy: .public)")
            await report(.failed(Self.failureLabel))
            return .stopped
        }

        var firstFailure: (error: Error, feed: URL)?
        var remaining = plan.refreshDownloadBudget
        var claimed: [String] = []
        var refreshed = 0
        var failed = 0
        for (index, feed) in feeds.enumerated() {
            if Task.isCancelled {
                await report(.cancelled)
                return .stopped
            }
            await report(.refreshing(feedsRemaining: feeds.count - index))
            let limit = plan.limit(remainingBudget: remaining)
            do {
                let feedClaims = try await withRetries { try await self.operations.refreshFeed(feed, limit) }
                refreshed += 1
                claimed.append(contentsOf: feedClaims)
                if let budget = remaining { remaining = max(0, budget - feedClaims.count) }
            } catch is CancellationError {
                await report(.cancelled)
                return .stopped
            } catch {
                // One unreachable feed is not a reason to abandon the others.
                // The refresh timestamp below still moves only if something
                // succeeded, so a total outage stays eligible next time.
                firstFailure = firstFailure ?? (error, feed)
                failed += 1
                Self.automationLog.error(
                    "Feed refresh failed: \(Self.loggableFailure(error), privacy: .private)")
                continue
            }
        }
        if refreshed > 0 { await recordRefreshSuccess(now()) }
        if let firstFailure {
            await refreshFailure(.init(error: firstFailure.error, feed: firstFailure.feed, failedFeeds: failed))
        }
        return .refreshed(refreshed, claimed: claimed, failed: failed)
    }

    /// Starts each claimed episode in turn.
    ///
    /// Serial on purpose. The claims are already durable, so nothing is lost by
    /// taking them one at a time, and a listener on a domestic connection would
    /// rather have one episode finish than six crawl.
    @discardableResult
    private func drain(_ claims: [String]) async -> (downloaded: Int, failed: Int) {
        var completed = 0
        var failed = 0
        for (index, episodeID) in claims.enumerated() {
            if Task.isCancelled { return (completed, failed) }
            await report(.downloading(episode: episodeID, remaining: claims.count - index))
            do {
                try await withRetries { try await self.operations.startDownload(episodeID) }
                completed += 1
            } catch is CancellationError {
                return (completed, failed)
            } catch WiltedAutomationFault.downloadHeld {
                continue
            } catch {
                // The claim stays. A later launch reconciles it rather than
                // this pass blocking on one episode.
                failed += 1
                Self.automationLog.error(
                    "Download failed to start for \(episodeID, privacy: .public): \(Self.loggableFailure(error), privacy: .public)")
                continue
            }
        }
        return (completed, failed)
    }

    static func logSkippedFeed(_ error: Error) {
        automationLog.error("Skipping unreadable feed: \(loggableFailure(error), privacy: .private)")
    }

    /// The error text a log line may carry. A description that spells out a URL
    /// is reduced to its type name rather than logged, because a feed URL may
    /// carry a token in its query; the caller decides the surrounding context.
    private static func loggableFailure(_ error: Error) -> String {
        let description = String(describing: error)
        return description.contains("://") ? String(describing: type(of: error)) : description
    }

    /// Bounded exponential backoff.
    ///
    /// Cancellation is not a transient failure and is rethrown immediately, so a
    /// stop request does not wait out a backoff first.
    private func withRetries<T>(_ work: @Sendable () async throws -> T) async throws -> T {
        var attempt = 0
        while true {
            do {
                return try await work()
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as WiltedAutomationNonRetryable {
                throw error
            } catch {
                attempt += 1
                guard attempt <= Self.maximumRetries, !Task.isCancelled else { throw error }
                let delay = Self.baseRetryDelay * pow(2, Double(attempt - 1))
                await report(.retrying(afterSeconds: delay, attempt: attempt))
                try await sleep(delay)
            }
        }
    }

    /// What a surface says when automation could not finish. The cause belongs
    /// in the log and on Prep, not in a banner the listener cannot act on.
    static let failureLabel = "Automatic updates could not finish. They will try again."
}

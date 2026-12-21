import SwiftUI
import XCTest
import WiltedProducer
@testable import WiltedMac

/// Records what automation asked for, so a test can assert the schedule without
/// a network, a store, or real time passing.
private actor AutomationSpy {
    var refreshedFeeds: [(url: URL, limit: Int)] = []
    var startedDownloads: [String] = []
    var statuses: [WiltedAutomationStatus] = []
    var sleeps: [TimeInterval] = []
    var recordedSuccesses: [Date] = []

    /// Claims each feed hands back, keyed by host. A feed absent from this map
    /// claims nothing.
    var claimsByFeed: [String: [String]] = [:]
    var unfinished: [String] = []
    /// Feeds that fail before succeeding, so backoff has something to retry.
    var transientFailures: [String: Int] = [:]
    /// Feeds that always fail with a `WiltedAutomationNonRetryable` error, the
    /// shape an unrecoverable per-feed failure takes. `withRetries` must never
    /// retry these, and the pass must count them instead of reporting success.
    var nonRetryableRefreshFailures: Set<String> = []
    var downloadFailures: Set<String> = []
    /// Downloads that fail a bounded number of times before succeeding, so a
    /// test can distinguish "retried and recovered" from "retried forever."
    var transientDownloadFailures: [String: Int] = [:]
    var downloadAttempts: [String: Int] = [:]
    /// Episodes that fail with a `WiltedAutomationNonRetryable` error every
    /// time -- the shape a claim-lost or user-cancel outcome takes once it
    /// reaches `startClaimedDownload`. `withRetries` must never retry these.
    var nonRetryableDownloadFailures: Set<String> = []
    /// Episodes a possible-duplicate flag holds after their claim was listed.
    var heldDownloads: Set<String> = []
    /// The refresh activity Feeds shows: every open and close, and what each
    /// refresh attempt and download start saw of it.
    var refreshActive = false
    var activity: [Bool] = []
    var activeDuringRefresh: [Bool] = []
    var activeDuringDownload: [Bool] = []

    init(claimsByFeed: [String: [String]] = [:], unfinished: [String] = [],
         transientFailures: [String: Int] = [:], downloadFailures: Set<String> = [],
         transientDownloadFailures: [String: Int] = [:], nonRetryableDownloadFailures: Set<String> = [],
         nonRetryableRefreshFailures: Set<String> = [], heldDownloads: Set<String> = []) {
        self.heldDownloads = heldDownloads
        self.claimsByFeed = claimsByFeed
        self.unfinished = unfinished
        self.transientFailures = transientFailures
        self.downloadFailures = downloadFailures
        self.transientDownloadFailures = transientDownloadFailures
        self.nonRetryableDownloadFailures = nonRetryableDownloadFailures
        self.nonRetryableRefreshFailures = nonRetryableRefreshFailures
    }

    struct Transient: Error {}
    /// Stands in for a claim-lost (`PodcastClaimAlreadyHeld`) or user-cancel
    /// (`WiltedAutomationNonRetryableDownloadFailure`) outcome without needing
    /// the real download coordinator to produce one.
    struct NonRetryable: Error, WiltedAutomationNonRetryable {}

    func refreshFeed(_ url: URL, limit: Int) throws -> [String] {
        activeDuringRefresh.append(refreshActive)
        let host = url.host ?? url.absoluteString
        if nonRetryableRefreshFailures.contains(host) { throw NonRetryable() }
        if let remaining = transientFailures[host], remaining > 0 {
            transientFailures[host] = remaining - 1
            throw Transient()
        }
        refreshedFeeds.append((url, limit))
        return Array((claimsByFeed[host] ?? []).prefix(limit))
    }

    func startDownload(_ episodeID: String) throws {
        activeDuringDownload.append(refreshActive)
        downloadAttempts[episodeID, default: 0] += 1
        if heldDownloads.contains(episodeID) { throw WiltedAutomationFault.downloadHeld(episodeID) }
        if nonRetryableDownloadFailures.contains(episodeID) { throw NonRetryable() }
        if downloadFailures.contains(episodeID) { throw Transient() }
        if let remaining = transientDownloadFailures[episodeID], remaining > 0 {
            transientDownloadFailures[episodeID] = remaining - 1
            throw Transient()
        }
        startedDownloads.append(episodeID)
    }

    func unfinishedClaims() -> [String] { unfinished }
    func attempts(for episodeID: String) -> Int { downloadAttempts[episodeID] ?? 0 }
    func record(_ status: WiltedAutomationStatus) { statuses.append(status) }
    func record(sleep seconds: TimeInterval) { sleeps.append(seconds) }
    func record(success date: Date) { recordedSuccesses.append(date) }
    func setRefreshActive(_ active: Bool) { refreshActive = active; activity.append(active) }
}

final class WiltedAutomationCoordinatorTests: XCTestCase {
    private let origin = Date(timeIntervalSince1970: 1_700_000_000)

    private func settings(
        refresh: WiltedAutomationRefreshPolicy, download: WiltedAutomationDownloadPolicy = .manual
    ) -> WiltedAutomationSettings {
        WiltedAutomationSettings(refreshPolicy: refresh, downloadPolicy: download,
                                 processingPolicy: .immediate, transcriptPolicy: .bestAvailable,
                                 removeAds: true)
    }

    private func coordinator(
        spy: AutomationSpy,
        settings: WiltedAutomationSettings,
        lastSuccess: Date? = nil,
        now: Date? = nil,
        slowRefresh: (@Sendable () async -> Void)? = nil,
        slowDownload: (@Sendable () async -> Void)? = nil,
        feedListFails: Bool = false
    ) -> WiltedAutomationCoordinator {
        let clock = now ?? origin
        return WiltedAutomationCoordinator(
            operations: .init(
                enabledFeedURLs: {
                    if feedListFails { throw AutomationSpy.Transient() }
                    return [URL(string: "https://one.example.test/feed.xml")!,
                     URL(string: "https://two.example.test/feed.xml")!,
                     URL(string: "https://three.example.test/feed.xml")!]
                },
                refreshFeed: { url, limit in
                    await slowRefresh?()
                    return try await spy.refreshFeed(url, limit: limit)
                },
                startDownload: { id in
                    try await spy.startDownload(id)
                    await slowDownload?()
                },
                unfinishedClaims: { await spy.unfinishedClaims() }
            ),
            settings: { settings },
            lastRefreshSuccess: { lastSuccess },
            recordRefreshSuccess: { await spy.record(success: $0) },
            report: { await spy.record($0) },
            refreshActivity: .init(begin: { await spy.setRefreshActive(true); return true },
                                   end: { await spy.setRefreshActive(false) }),
            now: { clock },
            sleep: { await spy.record(sleep: $0) }
        )
    }

    @MainActor
    func testFailedRefreshExplainsTheCauseUntilASuccess() async throws {
        let model = WiltedMacModel(arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("refresh-cause"),
                                   preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        let policy = settings(refresh: .onLaunch)
        let url = URL(string: "https://example.test/feed.xml")!
        for (failure, expected): (URLError?, String?) in [
            (URLError(.notConnectedToInternet), "Automatic refresh could not finish (no internet connection)"),
            (URLError(.badServerResponse), "example.test could not be read"),
            (nil, nil)
        ] {
            let coordinator = WiltedAutomationCoordinator(
                operations: .init(enabledFeedURLs: { [url] }, refreshFeed: { _, _ in
                    if let failure { throw PodcastFeedClientError.transportFailure(failure) }
                    return []
                }, startDownload: { _ in }, unfinishedClaims: { [] }),
                settings: { policy }, lastRefreshSuccess: { nil },
                recordRefreshSuccess: { date in await model.setLastAutomationRefresh(date) },
                report: { _ in }, refreshFailure: { failure in await model.recordAutomaticRefreshFailure(failure) },
                sleep: { _ in }
            )
            await coordinator.run(trigger: .launch)
            XCTAssertEqual(model.automaticRefreshProblem, expected)
            XCTAssertEqual(model.lastPodcastRefreshAt == nil, failure != nil)
            let label = WiltedMacLastRefreshedLabel(model: model, identifier: "refresh-test")
            let shown = try WiltedMacHeadless.recognizedText(label).joined(separator: " ")
            XCTAssertEqual(shown.contains("Try again"), failure != nil, shown)
            if let expected { XCTAssertTrue(shown.contains(expected), shown) }
        }
    }

    /// One refused feed used to read as the whole refresh not finishing, and never said which feed.
    @MainActor
    func testPartialRefreshFailureNamesTheFeedAndNeverItsAddress() async throws {
        let model = WiltedMacModel(arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("refresh-names"),
                                   preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        let policy = settings(refresh: .onLaunch)
        let good = URL(string: "https://good.example.test/feed.xml")!
        let refused = URL(string: "https://refused.example.test/feed.xml?token=secret")!
        let broken = URL(string: "https://broken.example.test/feed.xml?token=secret")!
        model.subscriptions = [WiltedMacSubscription(id: "refused", title: "Refused Feed", feedURL: refused,
                                                     episodeCount: 0, subscribedAt: origin, enabled: true)]
        for (feeds, expected): ([URL]?, String) in [
            ([refused, good], "Refused Feed could not be read (the site refused access)"),
            ([good, broken], "broken.example.test could not be read"),
            ([refused, good, broken], "Refused Feed and 1 other feed could not be read"),
            ([refused, broken, broken], "Refused Feed and 2 other feeds could not be read"),
            (nil, "Automatic refresh could not finish (the feed list could not be read)")
        ] {
            let coordinator = WiltedAutomationCoordinator(
                operations: .init(enabledFeedURLs: {
                    guard let feeds else { throw AutomationSpy.Transient() }
                    return feeds
                }, refreshFeed: { url, _ in
                    if url == refused { throw PodcastFeedClientError.invalidResponse(403) }
                    if url == broken { throw PodcastFeedClientError.malformedXML }
                    return []
                }, startDownload: { _ in }, unfinishedClaims: { [] }),
                settings: { policy }, lastRefreshSuccess: { nil },
                recordRefreshSuccess: { date in await model.setLastAutomationRefresh(date) },
                report: { _ in }, refreshFailure: { failure in await model.recordAutomaticRefreshFailure(failure) },
                sleep: { _ in }
            )
            await coordinator.run(trigger: .launch)
            XCTAssertEqual(model.automaticRefreshProblem, expected)
        }
    }

    // MARK: - Scheduling

    /// The schedule is a function of the policy, the trigger, and the persisted
    /// last success. Nothing here touches a network or a real clock.
    func testRefreshEligibilityComesFromThePolicyAndTheLastSuccess() {
        func plan(_ policy: WiltedAutomationRefreshPolicy, _ trigger: WiltedAutomationTrigger,
                  last: Date?, at offset: TimeInterval = 0) -> WiltedAutomationPlan {
            WiltedAutomationCoordinator.plan(settings: settings(refresh: policy), trigger: trigger,
                                             lastRefreshSuccess: last, now: origin.addingTimeInterval(offset))
        }

        XCTAssertFalse(plan(.manual, .launch, last: nil).shouldRefresh)
        XCTAssertFalse(plan(.manual, .openWindowTick, last: nil).shouldRefresh)

        XCTAssertTrue(plan(.onLaunch, .launch, last: nil).shouldRefresh)
        XCTAssertFalse(plan(.onLaunch, .openWindowTick, last: nil).shouldRefresh,
                       "a tick inside an open window is not a launch")

        // A first run has nothing to space itself from.
        XCTAssertTrue(plan(.whileOpen(everyHours: 6), .launch, last: nil).shouldRefresh)
        // One second short of the interval is not the interval.
        XCTAssertFalse(plan(.whileOpen(everyHours: 6), .openWindowTick,
                            last: origin, at: 6 * 3_600 - 1).shouldRefresh)
        XCTAssertTrue(plan(.whileOpen(everyHours: 6), .openWindowTick,
                           last: origin, at: 6 * 3_600).shouldRefresh)
        // A Mac that was closed for a week is eligible at the next open, once.
        XCTAssertTrue(plan(.whileOpen(everyHours: 24), .launch,
                           last: origin, at: 7 * 24 * 3_600).shouldRefresh)
        XCTAssertFalse(plan(.whileOpen(everyHours: 24), .launch,
                            last: origin, at: 23 * 3_600).shouldRefresh)
    }

    /// Legacy download policy values remain decodable, but every automatic
    /// refresh is inert until a person keeps an episode in Larder.
    func testDownloadLimitsComeFromTheDownloadPolicy() {
        func plan(_ download: WiltedAutomationDownloadPolicy) -> WiltedAutomationPlan {
            WiltedAutomationCoordinator.plan(settings: settings(refresh: .onLaunch, download: download),
                                             trigger: .launch, lastRefreshSuccess: nil, now: origin)
        }
        XCTAssertEqual(plan(.manual).perFeedDownloadLimit, 0)
        XCTAssertNil(plan(.manual).refreshDownloadBudget)
        for legacy in [WiltedAutomationDownloadPolicy.newestOnePerEnabledFeed,
                       .newestThreePerEnabledFeed, .allNewlyAdmittedUpToTwenty] {
            XCTAssertEqual(plan(legacy).perFeedDownloadLimit, 0)
            XCTAssertNil(plan(legacy).refreshDownloadBudget)
        }

        XCTAssertEqual(WiltedAutomationPlan.idle.perFeedDownloadLimit, 0)
        XCTAssertFalse(WiltedAutomationPlan.idle.shouldRefresh)

        // No persisted legacy budget can claim an undecided episode.
        let capped = plan(.allNewlyAdmittedUpToTwenty)
        XCTAssertEqual(capped.limit(remainingBudget: 5), 0)
        XCTAssertEqual(capped.limit(remainingBudget: 0), 0)
        XCTAssertEqual(capped.limit(remainingBudget: nil), 0)
        XCTAssertEqual(plan(.newestOnePerEnabledFeed).limit(remainingBudget: nil), 0)
    }

    func testPreparationEligibilityUsesTheProcessingPolicyAndInjectedLocalTime() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        func date(hour: Int, minute: Int) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: 9, day: 6, hour: hour, minute: minute))!
        }
        func window(_ startHour: Int, _ endHour: Int) throws -> WiltedAutomationOffPeakWindow {
            let start = try XCTUnwrap(WiltedAutomationLocalTime(hour: startHour, minute: 0))
            let end = try XCTUnwrap(WiltedAutomationLocalTime(hour: endHour, minute: 0))
            return try XCTUnwrap(WiltedAutomationOffPeakWindow(start: start, end: end))
        }
        func plan(_ policy: WiltedAutomationProcessingPolicy, hour: Int, minute: Int = 0) -> WiltedAutomationPreparationPlan {
            WiltedAutomationCoordinator.preparationPlan(processingPolicy: policy, at: date(hour: hour, minute: minute), calendar: calendar)
        }

        XCTAssertEqual(plan(.immediate, hour: 12), .prepareNow)
        XCTAssertEqual(plan(.manual, hour: 12), .skip)

        let sameDay = try window(2, 5)
        XCTAssertEqual(plan(.offPeak(sameDay), hour: 1, minute: 59), .deferUntilOffPeak)
        XCTAssertEqual(plan(.offPeak(sameDay), hour: 2), .prepareNow)
        XCTAssertEqual(plan(.offPeak(sameDay), hour: 4, minute: 59), .prepareNow)
        XCTAssertEqual(plan(.offPeak(sameDay), hour: 5), .deferUntilOffPeak)

        let overnight = try window(22, 6)
        XCTAssertEqual(plan(.offPeak(overnight), hour: 21, minute: 59), .deferUntilOffPeak)
        XCTAssertEqual(plan(.offPeak(overnight), hour: 22), .prepareNow)
        XCTAssertEqual(plan(.offPeak(overnight), hour: 2), .prepareNow)
        XCTAssertEqual(plan(.offPeak(overnight), hour: 6), .deferUntilOffPeak)
    }

    // MARK: - Running

    /// Refresh may admit metadata from every enabled feed but cannot claim it. Every legacy or manual
    /// download policy, and every download failure, ends in the same empty-download outcome.
    func testAPerFeedPolicyClaimsFromEveryEnabledFeed() async {
        struct Case {
            let label: String
            let spy: AutomationSpy
            let download: WiltedAutomationDownloadPolicy
            /// Every feed is refreshed with a claim limit of zero.
            var checksLimits = false
            /// No backoff sleeps and no start attempt for episode "a".
            var checksNoBackoff = false
            var finalStatus: WiltedAutomationStatus?
        }
        let cases = [
            Case(label: "newest-one policy over three feeds",
                 spy: AutomationSpy(claimsByFeed: [
                    "one.example.test": ["a", "b", "c"], "two.example.test": ["d"], "three.example.test": []]),
                 download: .newestOnePerEnabledFeed, checksLimits: true),
            Case(label: "up-to-twenty policy spends nothing across feeds",
                 spy: AutomationSpy(claimsByFeed: [
                    "one.example.test": (1...18).map { "one-\($0)" },
                    "two.example.test": (1...5).map { "two-\($0)" },
                    "three.example.test": (1...5).map { "three-\($0)" }]),
                 download: .allNewlyAdmittedUpToTwenty, checksLimits: true),
            Case(label: "manual policy refreshes without downloading",
                 spy: AutomationSpy(claimsByFeed: ["one.example.test": ["a"]]),
                 download: .manual, checksLimits: true),
            Case(label: "non-retryable download failure",
                 spy: AutomationSpy(claimsByFeed: ["one.example.test": ["a", "b"]],
                                    nonRetryableDownloadFailures: ["a"]),
                 download: .newestThreePerEnabledFeed, checksNoBackoff: true,
                 finalStatus: .finished(refreshed: 3, downloaded: 0, failed: 0)),
            Case(label: "failed download leaves its claim",
                 spy: AutomationSpy(claimsByFeed: ["one.example.test": ["a"], "two.example.test": ["b"]],
                                    downloadFailures: ["a"]),
                 download: .newestOnePerEnabledFeed,
                 finalStatus: .finished(refreshed: 3, downloaded: 0, failed: 0)),
            Case(label: "download that recovers after two failures",
                 spy: AutomationSpy(claimsByFeed: ["one.example.test": ["a"]], transientDownloadFailures: ["a": 2]),
                 download: .newestOnePerEnabledFeed, checksNoBackoff: true),
            Case(label: "download that never recovers",
                 spy: AutomationSpy(claimsByFeed: ["one.example.test": ["a"]], transientDownloadFailures: ["a": 99]),
                 download: .newestOnePerEnabledFeed, checksNoBackoff: true),
        ]
        for c in cases {
            let subject = coordinator(spy: c.spy, settings: settings(refresh: .onLaunch, download: c.download))
            await subject.run(trigger: .launch)

            let started = await c.spy.startedDownloads
            XCTAssertTrue(started.isEmpty, "[\(c.label)] undecided Feeds rows never start downloads")
            if c.checksLimits {
                let refreshed = await c.spy.refreshedFeeds
                XCTAssertEqual(refreshed.map(\.limit), [0, 0, 0], "[\(c.label)]")
            }
            if c.checksNoBackoff {
                let sleeps = await c.spy.sleeps
                XCTAssertTrue(sleeps.isEmpty, "[\(c.label)] there is no automatic download work to retry")
                let attempts = await c.spy.attempts(for: "a")
                XCTAssertEqual(attempts, 0, "[\(c.label)]")
            }
            if let finalStatus = c.finalStatus {
                let statuses = await c.spy.statuses
                XCTAssertEqual(statuses.last, finalStatus, "[\(c.label)]")
            }
        }
    }

    /// A policy that is not due does no work and says so.
    func testAPolicyThatIsNotDueDoesNothing() async {
        let spy = AutomationSpy(claimsByFeed: ["one.example.test": ["a"]])
        let subject = coordinator(spy: spy, settings: settings(refresh: .manual, download: .newestOnePerEnabledFeed))
        await subject.run(trigger: .launch)

        let refreshed = await spy.refreshedFeeds
        let statuses = await spy.statuses
        let successes = await spy.recordedSuccesses
        XCTAssertTrue(refreshed.isEmpty)
        XCTAssertEqual(statuses, [.idle])
        XCTAssertTrue(successes.isEmpty, "a refresh that did not happen must not move the timestamp")
    }

    // MARK: - Recovery, admission, and observability

    /// The coordinator resumes the claims the model has already filtered to
    /// kept Larder episodes.
    func testRelaunchResumesClaimsThatOutlivedTheirProcess() async {
        let spy = AutomationSpy(unfinished: ["stranded-one", "stranded-two"])
        let subject = coordinator(spy: spy, settings: settings(refresh: .manual))
        await subject.reconcile()

        let started = await spy.startedDownloads
        XCTAssertEqual(started, ["stranded-one", "stranded-two"])
        let refreshed = await spy.refreshedFeeds
        XCTAssertTrue(refreshed.isEmpty, "reconciliation is not a refresh")
    }

    /// Nothing to resume is the ordinary case and must stay silent.
    func testRelaunchWithNoClaimsSaysNothing() async {
        let spy = AutomationSpy()
        let subject = coordinator(spy: spy, settings: settings(refresh: .manual))
        await subject.reconcile()

        let statuses = await spy.statuses
        XCTAssertTrue(statuses.isEmpty)
    }

    /// Every stall-prone stage announces itself, and the run ends with a
    /// countable outcome rather than silence.
    func testEveryStageIsObservable() async {
        let spy = AutomationSpy(claimsByFeed: ["one.example.test": ["a"]])
        let subject = coordinator(spy: spy, settings: settings(refresh: .onLaunch, download: .newestOnePerEnabledFeed))
        await subject.run(trigger: .launch)

        let statuses = await spy.statuses
        XCTAssertEqual(statuses.first, .refreshing(feedsRemaining: 3))
        XCTAssertFalse(statuses.contains(.downloading(episode: "a", remaining: 1)))
        XCTAssertEqual(statuses.last, .finished(refreshed: 3, downloaded: 0, failed: 0))
    }

    /// A transient failure is retried with growing waits and a hard ceiling. An
    /// automatic loop that never gives up hammers a feed host from a machine
    /// nobody is watching.
    func testTransientFailuresRetryWithBoundedBackoff() async {
        let spy = AutomationSpy(claimsByFeed: ["one.example.test": ["a"]],
                                transientFailures: ["one.example.test": 2])
        let subject = coordinator(spy: spy, settings: settings(refresh: .onLaunch, download: .newestOnePerEnabledFeed))
        await subject.run(trigger: .launch)

        let sleeps = await spy.sleeps
        XCTAssertEqual(sleeps, [2, 4], "two failures, two growing waits, then success")
        let started = await spy.startedDownloads
        XCTAssertTrue(started.isEmpty)

        let exhausted = AutomationSpy(claimsByFeed: ["one.example.test": ["a"]],
                                      transientFailures: ["one.example.test": 99])
        let giveUp = coordinator(spy: exhausted, settings: settings(refresh: .onLaunch, download: .newestOnePerEnabledFeed))
        await giveUp.run(trigger: .launch)
        let boundedSleeps = await exhausted.sleeps
        XCTAssertEqual(boundedSleeps.count, WiltedAutomationCoordinator.maximumRetries,
                       "the ceiling holds; the feed is left alone until the next trigger")
        let neverStarted = await exhausted.startedDownloads
        XCTAssertTrue(neverStarted.isEmpty)
    }

    /// One feed being unreachable is not a reason to abandon the others, and a
    /// refresh where nothing succeeded must stay eligible next time.
    func testOneUnreachableFeedDoesNotAbandonTheRest() async {
        let spy = AutomationSpy(claimsByFeed: ["two.example.test": ["b"], "three.example.test": ["c"]],
                                transientFailures: ["one.example.test": 99])
        let subject = coordinator(spy: spy, settings: settings(refresh: .onLaunch, download: .newestOnePerEnabledFeed))
        await subject.run(trigger: .launch)

        let started = await spy.startedDownloads
        XCTAssertTrue(started.isEmpty)
        let successes = await spy.recordedSuccesses
        XCTAssertEqual(successes, [origin], "two feeds succeeded, so the timestamp moves")

        let allDown = AutomationSpy(transientFailures: [
            "one.example.test": 99, "two.example.test": 99, "three.example.test": 99
        ])
        let outage = coordinator(spy: allDown, settings: settings(refresh: .onLaunch, download: .newestOnePerEnabledFeed))
        await outage.run(trigger: .launch)
        let noSuccess = await allDown.recordedSuccesses
        XCTAssertTrue(noSuccess.isEmpty, "a total outage must not look like a successful refresh")
    }

    /// A refresh where every feed fails must not read as "Finished: 0 refreshed,
    /// 0 downloaded": the terminal status counts the failures. A non-retryable
    /// per-feed error is never retried, so no backoff is spent on it.
    func testARefreshWhereEveryFeedFailsReportsTheFailureCount() async {
        let spy = AutomationSpy(nonRetryableRefreshFailures: [
            "one.example.test", "two.example.test", "three.example.test"
        ])
        let subject = coordinator(spy: spy, settings: settings(refresh: .onLaunch))
        await subject.run(trigger: .launch)

        let statuses = await spy.statuses
        XCTAssertEqual(statuses.last, .finished(refreshed: 0, downloaded: 0, failed: 3))
        let sleeps = await spy.sleeps
        XCTAssertTrue(sleeps.isEmpty, "a non-retryable feed failure does not back off")
        let successes = await spy.recordedSuccesses
        XCTAssertTrue(successes.isEmpty, "nothing succeeded, so the timestamp must not move")
    }

    /// A claimed download that fails to start counts as one failure while its
    /// sibling still downloads in the same pass.
    func testOneOfTwoClaimedDownloadsFailingCountsThatOne() async {
        let spy = AutomationSpy(unfinished: ["fails", "succeeds"],
                                nonRetryableDownloadFailures: ["fails"])
        let subject = coordinator(spy: spy, settings: settings(refresh: .manual))
        await subject.reconcile()

        let statuses = await spy.statuses
        XCTAssertEqual(statuses.last, .finished(refreshed: 0, downloaded: 1, failed: 1))
        let started = await spy.startedDownloads
        XCTAssertEqual(started, ["succeeds"])
    }

    /// A claim a possible-duplicate flag holds is neither started nor failed: it must not be counted
    /// as downloaded, and it must not be reported as a failure either.
    func testAHeldClaimIsCountedAsNeitherDownloadedNorFailed() async {
        let spy = AutomationSpy(unfinished: ["held", "succeeds"], heldDownloads: ["held"])
        let subject = coordinator(spy: spy, settings: settings(refresh: .manual))
        await subject.reconcile()

        let statuses = await spy.statuses
        XCTAssertEqual(statuses.last, .finished(refreshed: 0, downloaded: 1, failed: 0))
        let started = await spy.startedDownloads
        XCTAssertEqual(started, ["succeeds"])
        let attempts = await spy.attempts(for: "held")
        XCTAssertEqual(attempts, 1, "a hold is not retried")
    }

    // MARK: - Launch order and refresh visibility

    /// A due launch refresh must not queue behind last session's downloads: a
    /// stranded transfer can take minutes, and Feeds read "Last refreshed 23
    /// hours ago" for all of them. Asserted while the download is still held.
    func testADueLaunchRefreshStartsBeforeASlowResumedDownloadFinishes() async {
        let (started, downloadStarted) = AsyncStream.makeStream(of: Void.self)
        let (release, releaseDownload) = AsyncStream.makeStream(of: Void.self)
        let spy = AutomationSpy(unfinished: ["stranded"])
        let subject = coordinator(spy: spy, settings: settings(refresh: .whileOpen(everyHours: 6)),
                                  lastSuccess: origin.addingTimeInterval(-23 * 3_600),
                                  slowDownload: { downloadStarted.yield(); for await _ in release { break } })
        let launch = Task { await subject.launch() }
        for await _ in started { break }

        let refreshed = await spy.refreshedFeeds
        XCTAssertEqual(refreshed.count, 3, "every feed refreshed before the resumed download began")
        let successes = await spy.recordedSuccesses
        XCTAssertEqual(successes, [origin], "the Feeds timestamp moved while the download is in flight")
        releaseDownload.yield()
        await launch.value
        let statuses = await spy.statuses
        XCTAssertEqual(statuses.last, .finished(refreshed: 0, downloaded: 1, failed: 0),
                       "resuming ends on a terminal status, not a stale Downloading")
    }

    /// Feeds shows an automatic refresh for its feed loop alone: open while
    /// each feed is fetched, closed before any download, and closed again
    /// whether the loop succeeds, fails, or its caller is cancelled.
    func testTheRefreshActivityCoversOnlyTheFeedLoopAndClosesOnEveryOutcome() async {
        let spy = AutomationSpy(unfinished: ["stranded"])
        await coordinator(spy: spy, settings: settings(refresh: .onLaunch)).launch()
        let duringRefresh = await spy.activeDuringRefresh
        XCTAssertEqual(duringRefresh, [true, true, true])
        let duringDownload = await spy.activeDuringDownload
        XCTAssertEqual(duringDownload, [false], "a resumed download is not a refresh")
        let succeeded = await spy.activity
        XCTAssertEqual(succeeded, [true, false])

        let outage = AutomationSpy(transientFailures: [
            "one.example.test": 99, "two.example.test": 99, "three.example.test": 99
        ])
        await coordinator(spy: outage, settings: settings(refresh: .whileOpen(everyHours: 6)))
            .run(trigger: .openWindowTick)
        let failed = await outage.activity
        XCTAssertEqual(failed, [true, false], "a tick whose every feed failed still closes")

        let (entered, refreshEntered) = AsyncStream.makeStream(of: Void.self)
        let (hold, holdRefresh) = AsyncStream.makeStream(of: Void.self)
        let stopped = AutomationSpy()
        let subject = coordinator(spy: stopped, settings: settings(refresh: .onLaunch),
                                  slowRefresh: { refreshEntered.yield(); for await _ in hold { break } })
        let pass = Task { await subject.run(trigger: .launch) }
        for await _ in entered { break }
        pass.cancel() // the caller, as closing the window does, not `subject.cancel()`
        holdRefresh.finish() // no hang if cancellation never reached the pass
        await pass.value
        let cancelled = await stopped.activity
        XCTAssertEqual(cancelled, [true, false])
        let statuses = await stopped.statuses
        XCTAssertEqual(statuses.last, .cancelled)
        let refreshedBeforeStop = await stopped.refreshedFeeds
        XCTAssertEqual(refreshedBeforeStop.count, 1, "the caller's cancellation reaches the pass")
    }

    /// Resumed downloads now run after the launch refresh, so their Finished must not replace a
    /// refresh that failed: Settings still says automatic updates could not finish.
    func testAFailedLaunchRefreshStaysTheLastStatusAfterResumedDownloads() async {
        let spy = AutomationSpy(unfinished: ["stranded"])
        await coordinator(spy: spy, settings: settings(refresh: .onLaunch), feedListFails: true).launch()
        let started = await spy.startedDownloads
        XCTAssertEqual(started, ["stranded"])
        let statuses = await spy.statuses
        XCTAssertEqual(statuses.last, .failed(WiltedAutomationCoordinator.failureLabel))
    }
}

import Foundation
import WiltedCloudKitLibrary
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

/// The phone's Settings sync row names this phone's last successful library fetch and never claims
/// the library matches the Mac: a fetch cannot see what the Mac published afterwards.
@MainActor
final class LibrarySettingsFormatTests: XCTestCase {
    /// 2023-11-14 22:13:20 UTC.
    private nonisolated static let fetchedAt = Date(timeIntervalSince1970: 1_700_000_000)
    private static let convergenceWords = ["up to date", "latest", "in sync", "synced with", "with mac", "matches", "current"]

    private func id(_ raw: String) -> ItemID { try! ItemID(rawValue: raw) }

    private func assertNoConvergenceClaim(_ texts: [String?], file: StaticString = #filePath, line: UInt = #line) {
        for text in texts.compactMap({ $0?.lowercased() }) {
            for word in Self.convergenceWords {
                XCTAssertFalse(text.contains(word), "\"\(text)\" claims convergence with \"\(word)\"", file: file, line: line)
            }
        }
    }

    func testAStaleMacAfterASuccessfulFetchNamesThePhonesFetchAndNeverClaimsConvergence() async throws {
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let mac = InMemoryLibraryTransport(deviceID: "mac", server: server)
        let show = LibrarySource(id: id("show"), kind: .podcastFeed, title: "The Show")
        _ = try await mac.push(changes: [PendingLibraryChange(localSeq: 1, change: .source(show), baseVersion: 0)])
        let model = LibraryAppModel(
            transport: InMemoryLibraryTransport(deviceID: "phone", server: server),
            deviceID: "phone", deviceKind: "iPhone", preferences: UserDefaults(suiteName: "library-settings-format-tests")!,
            now: { Self.fetchedAt }, timeZone: TimeZone(identifier: "UTC")!)

        await model.refresh()
        // The Mac publishes after the phone's fetch, so the phone's copy is now behind.
        let entry = try LibraryEntry(
            id: id("later"), kind: .podcastEpisode, sourceID: id("show"), title: "Published later", summary: "",
            publishedAt: Self.fetchedAt, durationSeconds: 60)
        _ = try await mac.push(changes: [PendingLibraryChange(localSeq: 2, change: .entry(entry), baseVersion: 0)])

        let summary = model.syncSummary
        let line = LibrarySettingsFormat.syncLine(summary, lastRefresh: model.lastSynchronizedAt)
        XCTAssertEqual(model.lastSynchronizedAt, Self.fetchedAt)
        XCTAssertEqual(summary.status, "Fetched")
        XCTAssertEqual(summary.tone, .positive)
        XCTAssertEqual(summary.detail, "Fetch time reports this iPhone’s last successful library read.")
        XCTAssertEqual(line, "Fetched · \(LibrarySettingsFormat.date(Self.fetchedAt))")
        assertNoConvergenceClaim([summary.status, summary.detail, line])
    }

    func testActiveErrorAndRateLimitStillOutrankASuccessfulFetch() {
        let fetched = Self.fetchedAt
        func summary(refreshing: Bool = false, quarantined: Bool = false, error: String? = nil,
                     throttle: String? = nil, retrying: Bool = false) -> LibrarySettingsFormat.SyncSummary {
            LibrarySettingsFormat.sync(
                isRefreshing: refreshing, quarantined: quarantined, error: error, lastRefresh: fetched,
                throttleNotice: throttle, throttleRetrying: retrying, deviceKind: "iPhone")
        }
        let cases: [(LibrarySettingsFormat.SyncSummary, String, String?, WiltedStatusTone)] = [
            (summary(refreshing: true, quarantined: true, error: "x", throttle: "t"), "Needs review",
             "The iCloud account changed.", .caution),
            (summary(refreshing: true, error: "x", throttle: "iCloud is rate limiting sync."), "Paused",
             "iCloud is rate limiting sync.", .caution),
            (summary(refreshing: true, error: "x", throttle: "Retrying now…", retrying: true), "Retrying",
             "Retrying now…", .active),
            (summary(refreshing: true, error: "x"), "Syncing", nil, .active),
            (summary(error: "The library could not be fetched."), "Problem", "The library could not be fetched.", .failure),
        ]
        for (result, status, detail, tone) in cases {
            XCTAssertEqual(result.status, status)
            XCTAssertEqual(result.detail, detail, status)
            XCTAssertEqual(result.tone, tone, status)
            // Only the idle state carries the fetch time; a busy or failing row says what is happening.
            XCTAssertEqual(LibrarySettingsFormat.syncLine(result, lastRefresh: fetched), status)
            assertNoConvergenceClaim([result.status, result.detail])
        }
    }

    func testANeverFetchedPhoneShowsNoFetchTime() {
        let never = LibrarySettingsFormat.sync(
            isRefreshing: false, quarantined: false, error: nil, lastRefresh: nil, deviceKind: "iPhone")
        XCTAssertEqual(never.status, "Not synced yet")
        XCTAssertNil(never.detail)
        XCTAssertEqual(never.tone, .neutral)
        XCTAssertEqual(LibrarySettingsFormat.syncLine(never, lastRefresh: nil), "Not synced yet")
        assertNoConvergenceClaim([never.status, never.detail])
    }

    func testThePhoneStatisticsGroupIsTitledThisIPhoneAndKeepsOnlyItsOwnTotals() {
        XCTAssertEqual(LibrarySettingsFormat.statisticsTitle(deviceKind: "iPhone"), "This iPhone",
                       "the group is titled for this iPhone, not the Mac's lifetime statistics")
        XCTAssertNotEqual(LibrarySettingsFormat.statisticsTitle(deviceKind: "iPhone"), WiltedScreenCopy.lifetimeStatistics)
        XCTAssertEqual(LibrarySettingsFormat.phoneStatRows(LibraryPhoneStats()).count, 3,
                       "only the phone's own three totals; the Mac's seven include Mac-only work")
    }

    /// Settings names the device it runs on, so an iPad never reads "this iPhone".
    func testSettingsCopyNamesTheDeviceItRunsOn() {
        for kind in ["iPad", "iPhone"] {
            XCTAssertEqual(LibrarySettingsFormat.statisticsTitle(deviceKind: kind), "This \(kind)")
            XCTAssertEqual(LibrarySettingsFormat.speakInterruptionsLabel(deviceKind: kind), "Read bulletins on this \(kind)")
            let fetched = LibrarySettingsFormat.sync(
                isRefreshing: false, quarantined: false, error: nil, lastRefresh: Self.fetchedAt, deviceKind: kind)
            XCTAssertEqual(fetched.detail, "Fetch time reports this \(kind)’s last successful library read.")
            let publication = WiltedPublicationAge.detail(Self.fetchedAt, deviceKind: kind)
            XCTAssertTrue(publication.hasSuffix("Author evidence does not prove this \(kind) has the same library."), publication)
        }
        XCTAssertEqual(LibrarySettingsFormat.statisticsTitle(deviceKind: "iPad"), "This iPad")
        XCTAssertEqual(LibrarySettingsFormat.speakInterruptionsLabel(deviceKind: "iPad"), "Read bulletins on this iPad")
        XCTAssertFalse(WiltedPublicationAge.detail(Self.fetchedAt, deviceKind: "iPad").contains("iPhone"))
    }

    func testPhoneBulletinLinesUseOnlyTheNewsAndLocationFactsThePhoneCanSee() throws {
        let unchecked = LibrarySettingsFormat.bulletinLines(
            channel: nil, hasCheckedChannel: false, articleFeedCount: 0, location: .none)
        XCTAssertEqual(unchecked, ["Play an episode to check your Mac’s bulletin settings."])

        let headlines = try LibraryBulletins(alertsEnabled: false, headlinesEnabled: true)
        XCTAssertEqual(
            LibrarySettingsFormat.bulletinLines(
                channel: headlines, hasCheckedChannel: true, articleFeedCount: nil, location: .none),
            ["Wilted has not checked for a headline feed yet. Refresh the library to check."])
        XCTAssertEqual(
            LibrarySettingsFormat.bulletinLines(
                channel: headlines, hasCheckedChannel: true, articleFeedCount: nil, location: .none,
                isRefreshingLibrary: true),
            ["Checking your library for a headline feed…"])
        XCTAssertEqual(
            LibrarySettingsFormat.bulletinLines(
                channel: headlines, hasCheckedChannel: true, articleFeedCount: 0, location: .none),
            [BulletinReadiness.Line.news.text, "Set this up on your Mac."])
        XCTAssertEqual(
            LibrarySettingsFormat.bulletinLines(
                channel: headlines, hasCheckedChannel: true, articleFeedCount: 1, location: .none),
            ["Wilted can’t tell whether Headlines only is on for any feed.", "Check Wilted on your Mac."])

        let alerts = try LibraryBulletins(alertsEnabled: true, headlinesEnabled: false)
        XCTAssertEqual(
            LibrarySettingsFormat.bulletinLines(
                channel: alerts, hasCheckedChannel: true, articleFeedCount: 0, location: .denied),
            ["Location access is off. Turn it on in iPhone Settings > Privacy & Security > Location Services > Wilted."])
        XCTAssertEqual(
            LibrarySettingsFormat.bulletinLines(
                channel: alerts, hasCheckedChannel: true, articleFeedCount: 0, location: .denied, deviceKind: "iPad"),
            ["Location access is off. Turn it on in iPad Settings > Privacy & Security > Location Services > Wilted."])
        XCTAssertEqual(
            LibrarySettingsFormat.bulletinLines(
                channel: alerts, hasCheckedChannel: true, articleFeedCount: 0, location: .located),
            [BulletinReadiness.Line.ready.text])
        XCTAssertEqual(
            LibrarySettingsFormat.bulletinLines(
                channel: alerts, hasCheckedChannel: true, articleFeedCount: 0, location: .none),
            [BulletinReadiness.Line.weather.text, "Wilted asks when you play an episode with Weather alerts on."])
    }

    /// The fetch note comes from the model's own device kind.
    func testAnIPadModelsSettingsSummaryNamesTheIPad() async throws {
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let show = LibrarySource(id: id("show"), kind: .podcastFeed, title: "The Show")
        _ = try await InMemoryLibraryTransport(deviceID: "mac", server: server).push(
            changes: [PendingLibraryChange(localSeq: 1, change: .source(show), baseVersion: 0)])
        let model = LibraryAppModel(
            transport: InMemoryLibraryTransport(deviceID: "pad", server: server),
            deviceID: "pad", deviceKind: "iPad", preferences: UserDefaults(suiteName: "library-settings-format-ipad")!,
            now: { Self.fetchedAt }, timeZone: TimeZone(identifier: "UTC")!)
        await model.refresh()
        XCTAssertEqual(model.syncSummary.detail, "Fetch time reports this iPad’s last successful library read.")
    }

    func testSyncDiagnosticsFormatForRequestCountsAndLimitDates() {
        let utc = TimeZone(identifier: "UTC")!
        let throttleDate = Date(timeIntervalSince1970: 1_700_000_000)
        let formattedTime = throttleDate.formatted(Date.FormatStyle(time: .shortened, timeZone: utc))
        // Pure formatter: each case is a request count and an optional limit date.
        let cases: [(label: String, requests: Int, limit: Date?, expected: String)] = [
            ("zero requests, no limit", 0, nil,
             "iCloud: 0 requests in the last 5 minutes · no limits since launch"),
            ("recent limit", 3, throttleDate,
             "iCloud: 3 requests in the last 5 minutes · last limit \(formattedTime)"),
            ("no limit with requests", 12, nil,
             "iCloud: 12 requests in the last 5 minutes · no limits since launch"),
            ("single request, no limit", 1, nil,
             "iCloud: 1 request in the last 5 minutes · no limits since launch"),
        ]
        for testCase in cases {
            // Only the dated case passes a zone; the others use the default, as they did before.
            let text = LibrarySettingsFormat.syncDiagnostics(
                recentRequests: testCase.requests, lastThrottleDate: testCase.limit,
                timeZone: testCase.limit == nil ? nil : utc)
            XCTAssertEqual(text, testCase.expected, testCase.label)
            assertNoConvergenceClaim([text])
        }
    }

    func testSyncDiagnosticsWithCloudKitOperationCounters() {
        let utc = TimeZone(identifier: "UTC")!
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let counters = CloudKitOperationCounters(clock: { base }, startLoggingTask: false)

        var summary = counters.summary()
        var text = LibrarySettingsFormat.syncDiagnostics(summary, timeZone: utc)
        XCTAssertEqual(text, "iCloud: 0 requests in the last 5 minutes · no limits since launch")

        counters.record(caller: .poll, recordCount: 1, bytes: 100, result: .throttled(retryAfter: 30), timestamp: base)
        summary = counters.summary()
        text = LibrarySettingsFormat.syncDiagnostics(summary, timeZone: utc)
        let timeStr = base.formatted(Date.FormatStyle(time: .shortened, timeZone: utc))
        XCTAssertEqual(text, "iCloud: 1 request in the last 5 minutes · last limit \(timeStr)")

        counters.record(caller: .handoff, recordCount: 1, bytes: 50, result: .ok, timestamp: base)
        counters.record(caller: .stats, recordCount: 1, bytes: 50, result: .ok, timestamp: base)
        summary = counters.summary()
        text = LibrarySettingsFormat.syncDiagnostics(summary, timeZone: utc)
        XCTAssertEqual(text, "iCloud: 3 requests in the last 5 minutes · last limit \(timeStr)")
        assertNoConvergenceClaim([text])
    }

    func testAppModelExposesSyncDiagnosticsWhenCountersConfigured() {
        let utc = TimeZone(identifier: "UTC")!
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let counters = CloudKitOperationCounters(clock: { base }, startLoggingTask: false)
        let modelWithCounters = LibraryAppModel(
            transport: InMemoryLibraryTransport(deviceID: "phone", server: InMemoryLibraryServer(writerDeviceID: "mac")),
            deviceID: "phone", deviceKind: "iPhone",
            preferences: UserDefaults(suiteName: "library-settings-format-counters")!,
            now: { base }, timeZone: utc,
            operationCounters: counters)

        XCTAssertEqual(
            modelWithCounters.syncDiagnostics,
            "iCloud: 0 requests in the last 5 minutes · no limits since launch")

        let modelWithoutCounters = LibraryAppModel(
            transport: InMemoryLibraryTransport(deviceID: "phone", server: InMemoryLibraryServer(writerDeviceID: "mac")),
            deviceID: "phone", deviceKind: "iPhone",
            preferences: UserDefaults(suiteName: "library-settings-format-no-counters")!,
            now: { base }, timeZone: utc)

        XCTAssertNil(modelWithoutCounters.syncDiagnostics)
    }
}

import Foundation
import XCTest
@testable import WiltedMac

extension MorningReportBuilderTests {
    private func candidate(
        _ title: String, feed: String, feedID: String? = nil, publishedAt: Date?
    ) -> NewsHeadlineCandidate {
        NewsHeadlineCandidate(
            id: "\(feed)-\(title)", feedTitle: feed, feedID: feedID,
            title: title, publishedAt: publishedAt)
    }

    func testStoriesCarriedByMoreFeedsOutrankNewerSingleFeedStories() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let candidates = [
            candidate("Officials approve major harbor redevelopment plan", feed: "Alpha", publishedAt: now.addingTimeInterval(-600)),
            candidate("Officials approve major harbor redevelopment plans", feed: "Beta", publishedAt: now.addingTimeInterval(-900)),
            candidate("Officials approve major harbor redevelopment project", feed: "Gamma", publishedAt: now.addingTimeInterval(-1_200)),
            candidate("City council announces surprise transit expansion", feed: "Delta", publishedAt: now.addingTimeInterval(-30)),
        ]

        let stories = MorningReportBuilder.selectStories(
            from: candidates, since: now.addingTimeInterval(-MorningReportBuilder.headlineWindow),
            through: now, topics: HeadlineTopicFilter())

        XCTAssertEqual(stories.map(\.title), [
            "Officials approve major harbor redevelopment plan",
            "City council announces surprise transit expansion",
        ])
        XCTAssertEqual(stories.first?.sourceTitles, ["Alpha", "Beta"])
    }

    func testSimilarTitlesFromDifferentFeedsBecomeOneStoryUsingTheNewestTitle() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let stories = MorningReportBuilder.selectStories(
            from: [
                candidate("Officials approve major harbor redevelopment plan", feed: "Morning News", publishedAt: now.addingTimeInterval(-60)),
                candidate("Officials approve major harbor redevelopment plans", feed: "City Journal", publishedAt: now),
            ],
            since: now.addingTimeInterval(-MorningReportBuilder.headlineWindow), through: now,
            topics: HeadlineTopicFilter())

        XCTAssertEqual(stories, [
            MorningReportStory(
                title: "Officials approve major harbor redevelopment plans",
                sourceTitles: ["City Journal", "Morning News"])
        ])
    }

    func testLiveCoverageAndVideoOfOneEventLeaveRoomForOtherStories() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let lead = "Huge blast at Serbian explosives factory injures at least 700 people"
        let live = "More than 1,000 injured as huge blast at Serbian explosives factory tears through homes and buildings – live"
        let video = "Moment blast rips through Serbia explosives factory"
        let other = [
            "Parliament approves housing reform bill", "City opens new waterfront park",
            "Doctors deliver baby during power outage", "Astronomers discover distant planet"
        ]
        let stories = MorningReportBuilder.selectStories(
            from: [
                candidate(lead, feed: "The Guardian", publishedAt: now.addingTimeInterval(-60)),
                candidate(live, feed: "The Guardian", publishedAt: now.addingTimeInterval(-120)),
                candidate(video, feed: "BBC News", publishedAt: now.addingTimeInterval(-180)),
            ] + other.enumerated().map { index, title in
                candidate(title, feed: "Other news", publishedAt: now.addingTimeInterval(-300 * Double(index)))
            }, since: now.addingTimeInterval(-MorningReportBuilder.headlineWindow), through: now,
            topics: HeadlineTopicFilter())

        XCTAssertEqual(stories.map(\.title), [lead] + other)
        XCTAssertEqual(stories.first?.sourceTitles, ["The Guardian", "BBC News"])
    }

    func testTwoUpdatesFromOneFeedDoNotOutrankCoverageByTwoFeeds() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let update = "Belgian prime minister resigns after failure to agree cost-cutting budget"
        let original = "Belgium’s prime minister resigns after failed budget negotiations"
        let other = "City council approves waterfront housing plans"
        let stories = MorningReportBuilder.selectStories(
            from: [
                candidate(update, feed: "Daily", publishedAt: now),
                candidate(original, feed: "Daily", publishedAt: now.addingTimeInterval(-30)),
                candidate(other, feed: "Radio", publishedAt: now.addingTimeInterval(-60)),
                candidate(other, feed: "Journal", publishedAt: now.addingTimeInterval(-90)),
            ], since: now.addingTimeInterval(-MorningReportBuilder.headlineWindow), through: now,
            topics: HeadlineTopicFilter())

        XCTAssertEqual(stories, [
            MorningReportStory(title: other, sourceTitles: ["Radio", "Journal"]),
            MorningReportStory(title: update, sourceTitles: ["Daily"])
        ])
    }

    func testSharedTopicOrScatteredWordsAloneDoNotCombineDifferentEvents() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let titles = [
            "Huge blast at Serbian explosives factory injures at least 700 people",
            "Huge blast at Canadian explosives factory forces nearby schools to close",
            "Serbian explosives factory wins contract to supply 700 local mining firms"
        ]
        let stories = MorningReportBuilder.selectStories(
            from: titles.map { candidate($0, feed: "News", publishedAt: now) },
            since: now.addingTimeInterval(-MorningReportBuilder.headlineWindow), through: now,
            topics: HeadlineTopicFilter())

        XCTAssertEqual(stories.map(\.title), titles)
    }

    func testIdenticalShortHeadlinesCountAsOneStory() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let stories = MorningReportBuilder.selectStories(
            from: ["Radio", "Journal"].map { candidate("Parliament dissolves", feed: $0, publishedAt: now) },
            since: now.addingTimeInterval(-MorningReportBuilder.headlineWindow), through: now,
            topics: HeadlineTopicFilter())

        XCTAssertEqual(stories, [MorningReportStory(title: "Parliament dissolves", sourceTitles: ["Radio", "Journal"])])
    }

    func testItemsOlderThanTwelveHoursAreExcluded() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(MorningReportBuilder.headlineWindow, 12 * 3600)

        let stories = MorningReportBuilder.selectStories(
            from: [
                candidate("Twelve hour boundary story", feed: "On time", publishedAt: now.addingTimeInterval(-12 * 3600)),
                candidate("Overnight story from yesterday morning", feed: "Too old", publishedAt: now.addingTimeInterval(-12 * 3600 - 1)),
            ],
            since: now.addingTimeInterval(-MorningReportBuilder.headlineWindow), through: now,
            topics: HeadlineTopicFilter())

        XCTAssertEqual(stories.map(\.title), ["Twelve hour boundary story"])
    }
}

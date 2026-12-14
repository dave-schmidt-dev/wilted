import Foundation
import WiltedLibrary
import XCTest
@testable import WiltedMac

// Model the video caption and quote from the same feed, with the two names in reverse order.
enum MeetingCoverage {
    static let video = "A hug, tears and a message of hope - watch Clara Bell and Renée Laurent's emotional encounter"
    static let article = "'We've lived the same stories,' Renee Laurent tells Clara Bell as they meet for the first time"
    static let other = "Clara Bell announces a new scholarship for local artists"
}

/// The same story from several news feeds is read once; a clear major update may be read again.
final class BulletinHeadlineDedupeTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func post(_ h: BulletinProducerHarness, _ id: String, _ source: String, _ title: String) -> NewsHeadlineCandidate {
        NewsHeadlineCandidate(id: id, feedTitle: source, title: title, publishedAt: h.now.addingTimeInterval(-60))
    }

    // MARK: Producer

    func testVideoAndArticleShareOneSpokenSlotInEitherOrderButBothStayInRecent() async {
        for (first, second) in [(MeetingCoverage.video, MeetingCoverage.article),
                                (MeetingCoverage.article, MeetingCoverage.video)] {
            let h = BulletinProducerHarness()
            let producer = h.producer()
            h.items = [post(h, "a", "News", first), post(h, "b", "News", second),
                       post(h, "c", "News", MeetingCoverage.other)]
            await producer.poll()
            XCTAssertEqual(h.published?.headlines.map(\.id), ["headline:a", "headline:c"])
            XCTAssertEqual(h.retainedCandidates.last, h.items)
        }
    }

    func testCompanionMatchPreservesUpdatesAndUnrelatedCoverage() {
        var memory = HeadlineStoryMemory()
        memory.remember(MeetingCoverage.video, at: start)
        let nextPoll = start.addingTimeInterval(BulletinProducer.pollInterval)
        XCTAssertEqual(memory.verdict(for: MeetingCoverage.article, at: nextPoll), .duplicate)
        let scattered = "Renée opens a gallery in Bell Square while Clara joins the Laurent Foundation"
        XCTAssertEqual(memory.verdict(for: scattered, at: nextPoll), .newStory)
        let update = "Update: Clara Bell and Renée Laurent launch a joint foundation to support new families"
        XCTAssertEqual(memory.verdict(for: update, at: nextPoll), .newStory)
        let later = start.addingTimeInterval(BulletinProducer.headlineLifetime)
        XCTAssertEqual(memory.verdict(for: "Clara Bell and Renée Laurent win national awards for charity work", at: later),
                       .newStory)
    }

    func testVideoDoesNotHideAnUnmarkedMajorUpdateOrMergeTwoOrdinaryArticles() {
        var memory = HeadlineStoryMemory()
        memory.remember("Watch: Clara Bell meets Renée Laurent", at: start)
        let followUp = "Renée Laurent and Clara Bell announce joint foundation with grants for 300 families"
        XCTAssertEqual(memory.verdict(for: followUp, at: start), .majorUpdate)

        var articles = HeadlineStoryMemory()
        articles.remember(MeetingCoverage.article, at: start)
        XCTAssertEqual(articles.verdict(for: followUp, at: start), .newStory)
    }

    func testVideoLabelsAndCountsCannotStandInForASecondSharedPhrase() {
        var memory = HeadlineStoryMemory()
        memory.remember("Watch video of Clara Bell opening 75 homes for displaced families", at: start)
        let different = "Watch video as Clara Bell visits 75 schools to collect donated books"
        XCTAssertEqual(memory.verdict(for: different, at: start), .newStory)
    }

    func testTheSameStoryFromAnotherFeedIsNotReadAgain() async throws {
        let h = BulletinProducerHarness()
        let producer = h.producer()
        await producer.poll()  // baseline
        h.items = [post(h, "npr-1", "NPR", "Magnitude 7.1 earthquake strikes off coast of Japan, tsunami warning issued")]
        await producer.poll()
        XCTAssertEqual(h.published?.headlines.map(\.id), ["headline:npr-1"])

        h.advance(minutes: 40)
        h.items.append(post(h, "bbc-1", "BBC News", "Japan earthquake: tsunami warning issued after magnitude 7.1 quake strikes coast"))
        await producer.poll()
        XCTAssertEqual(h.published?.headlines.map(\.id), ["headline:npr-1"], "BBC's copy of the same story is skipped")
    }

    func testADuplicateDoesNotUseUpTheTurnOfADifferentStory() async throws {
        let h = BulletinProducerHarness()
        let producer = h.producer()
        await producer.poll()
        h.items = [post(h, "npr-1", "NPR", "Senate passes sweeping climate and tax bill after overnight session")]
        await producer.poll()

        h.advance(minutes: 40)
        // The duplicate is the newest post, yet the different story is the one read.
        h.items.append(NewsHeadlineCandidate(id: "ars-1", feedTitle: "Ars Technica",
                                             title: "Researchers demonstrate battery that charges in five minutes",
                                             publishedAt: h.now.addingTimeInterval(-300)))
        h.items.append(post(h, "guardian-1", "The Guardian", "Sweeping climate and tax bill passes Senate after overnight session"))
        await producer.poll()
        XCTAssertEqual(Set(h.published?.headlines.map(\.id) ?? []), ["headline:npr-1", "headline:ars-1"])
    }

    func testAMarkedMajorUpdateIsReadAgain() async throws {
        let h = BulletinProducerHarness()
        let producer = h.producer()
        await producer.poll()
        h.items = [post(h, "npr-1", "NPR", "Magnitude 7.1 earthquake strikes off coast of Japan")]
        await producer.poll()

        h.advance(minutes: 40)
        h.items.append(post(h, "ap-1", "AP", "Update: Japan earthquake death toll rises to 40 as magnitude 7.1 quake strikes coast"))
        await producer.poll()
        XCTAssertEqual(Set(h.published?.headlines.map(\.id) ?? []), ["headline:npr-1", "headline:ap-1"])
    }

    func testAMarkerWithNothingNewIsStillADuplicate() async throws {
        let h = BulletinProducerHarness()
        let producer = h.producer()
        await producer.poll()
        h.items = [post(h, "npr-1", "NPR", "Magnitude 7.1 earthquake strikes off coast of Japan")]
        await producer.poll()

        h.advance(minutes: 40)
        h.items.append(post(h, "bbc-1", "BBC News", "Breaking: magnitude 7.1 earthquake strikes Japan coast"))
        await producer.poll()
        XCTAssertEqual(h.published?.headlines.map(\.id), ["headline:npr-1"])
    }

    func testARestartRemembersTheStoriesTheServerHolds() async throws {
        let h = BulletinProducerHarness()
        let first = h.producer()
        await first.poll()
        h.items = [post(h, "npr-1", "NPR", "Central bank raises interest rates by half a point to fight inflation")]
        await first.poll()

        h.advance(minutes: 40)
        let second = h.producer()
        await second.poll()  // reads the published channel back
        h.items.append(post(h, "bbc-1", "BBC News", "Central bank raises interest rates half point in fight against inflation"))
        await second.poll()
        XCTAssertEqual(h.published?.headlines.map(\.id), ["headline:npr-1"])
    }

    // MARK: Story memory

    func testDifferentStoriesThatShareAFewWordsAreNotMerged() {
        var memory = HeadlineStoryMemory()
        memory.remember("President visits Japan to discuss trade agreement", at: start)
        XCTAssertEqual(memory.verdict(for: "Japan earthquake leaves thousands without power", at: start), .newStory)
    }

    func testAnUnmarkedHeadlineWithMostlyNewContentIsAMajorUpdate() {
        var memory = HeadlineStoryMemory()
        memory.remember("Wildfire forces evacuations near Los Angeles", at: start)
        let later = start.addingTimeInterval(3600)
        XCTAssertEqual(memory.verdict(for: "Los Angeles wildfire evacuations: governor declares emergency, thousands of homes destroyed, firefighters overwhelmed",
                                      at: later), .majorUpdate)
        XCTAssertEqual(memory.verdict(for: "Evacuations ordered as wildfire spreads near Los Angeles", at: later), .duplicate)
    }

    func testAReadUpdateJoinsTheStorySoTheSameUpdateIsNotReadTwice() {
        var memory = HeadlineStoryMemory()
        memory.remember("Magnitude 7.1 earthquake strikes off coast of Japan", at: start)
        let update = "Update: Japan earthquake death toll rises to 40 after magnitude 7.1 quake"
        XCTAssertEqual(memory.verdict(for: update, at: start), .majorUpdate)
        memory.remember(update, at: start)
        XCTAssertEqual(memory.verdict(for: "Latest: death toll from Japan 7.1 earthquake rises to 40", at: start), .duplicate)
    }

    func testAStoryIsForgottenAfterADay() {
        var memory = HeadlineStoryMemory()
        memory.remember("Magnitude 7.1 earthquake strikes off coast of Japan", at: start)
        let title = "Japan coast struck by magnitude 7.1 earthquake"
        XCTAssertEqual(memory.verdict(for: title, at: start.addingTimeInterval(3600)), .duplicate)
        XCTAssertEqual(memory.verdict(for: title, at: start.addingTimeInterval(HeadlineStoryMemory.retention + 60)), .newStory)
    }

    func testKeyWordsIgnoreCaseAccentsPunctuationAndFillerButKeepNumbers() {
        XCTAssertEqual(HeadlineStoryMemory.keyWords(in: "BREAKING: The Café’s 2 owners, in Zürich, say it's over"),
                       ["cafe", "2", "owners", "zurich"])
    }

    func testThePublishedTextLosesItsSourcePrefix() {
        XCTAssertEqual(BulletinProducer.headlineTitle(of: "NPR. Senate passes bill"), "Senate passes bill")
        XCTAssertEqual(BulletinProducer.headlineTitle(of: "Senate passes bill"), "Senate passes bill")
    }
}

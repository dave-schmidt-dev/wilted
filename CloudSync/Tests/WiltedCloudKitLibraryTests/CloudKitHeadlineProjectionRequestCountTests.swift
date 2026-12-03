import CloudKit
import WiltedLibrary
import XCTest
@testable import WiltedCloudKitLibrary

/// The request budget of one headline projection publish, counted at the engine's `sendChanges`
/// (one send is one CloudKit request). The page count of the catalog must not change it. A catalog
/// that fits one request is a single atomic send; larger ones use the staged protocol (see
/// `CloudKitHeadlineAtomicPublishTests` for which is chosen).
final class CloudKitHeadlineProjectionRequestCountTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func projection(stories: Int, revision: Int64 = 1) throws -> LibraryHeadlineProjection {
        let recent = try (0..<stories).map { index in
            try LibraryHeadlineStory(
                id: "story-\(index)", title: "Story \(index)", publisherID: "feed-1", publisherName: "Example",
                link: URL(string: "https://example.com/story-\(index)"), publishedAt: now,
                firstSeenAt: now, lastSeenAt: now)
        }.sorted { ($0.recentAnchorAt, $0.id) > ($1.recentAnchorAt, $1.id) }
        return try LibraryHeadlineProjection(
            revision: revision, updatedAt: now, recent: recent, saved: [], publishers: [])
    }

    private func sends(
        _ endpoint: MediaFixture.Endpoint, _ publish: () async throws -> Void
    ) async throws -> Int {
        let before = await endpoint.driver.sendCount
        try await publish()
        return await endpoint.driver.sendCount - before
    }

    func testAFirstPublishIsOneSendWhateverThePageCount() async throws {
        for stories in [5, 24 * 3, 24 * 60] {
            let mac = try MediaFixture().endpoint("mac", writer: true)
            let value = try projection(stories: stories)
            let count = try await sends(mac) { try await mac.transport.publishHeadlineProjection(value) }
            XCTAssertEqual(count, 1, "pages and index in one atomic request (\(stories) stories)")
        }
    }

    func testAReplacementGenerationIsOneSendAndNotOnePerPage() async throws {
        let mac = try MediaFixture().endpoint("mac", writer: true)
        try await mac.transport.publishHeadlineProjection(try projection(stories: 24 * 60))
        let next = try projection(stories: 24 * 59, revision: 2)
        let count = try await sends(mac) { try await mac.transport.publishHeadlineProjection(next) }
        XCTAssertEqual(count, 1, "new pages, new index and the old pages' deletes in one atomic request")
    }

    func testAReplacementOverTheAtomicLimitUsesTheStagedProtocol() async throws {
        let mac = try MediaFixture().endpoint("mac", writer: true)
        let big = 24 * (CloudKitHeadlineAtomicLimits.maximumRecords + 10)
        try await mac.transport.publishHeadlineProjection(try projection(stories: big))
        let next = try projection(stories: 24 * 5, revision: 2)
        let count = try await sends(mac) { try await mac.transport.publishHeadlineProjection(next) }
        XCTAssertGreaterThan(count, 1, "too many old pages to delete in one request: staged protocol")
    }

    func testRepublishingTheSameGenerationSendsNothing() async throws {
        let mac = try MediaFixture().endpoint("mac", writer: true)
        let value = try projection(stories: 48)
        try await mac.transport.publishHeadlineProjection(value)
        let count = try await sends(mac) { try await mac.transport.publishHeadlineProjection(value) }
        XCTAssertEqual(count, 0)
    }

    func testAFailedBatchedSendLeavesNoVisibleGenerationAndTheRetryPublishesIt() async throws {
        let fixture = try MediaFixture()
        let mac = try fixture.endpoint("mac", writer: true)
        let phone = try fixture.endpoint("phone", writer: false)
        let value = try projection(stories: 24 * 4)
        await mac.driver.setFailSends(true)
        do {
            try await mac.transport.publishHeadlineProjection(value)
            XCTFail("a failed send must surface so the next round retries")
        } catch {}
        let hidden = try await phone.transport.fetchHeadlineProjection()
        XCTAssertNil(hidden)
        await mac.driver.setFailSends(false)
        try await mac.transport.publishHeadlineProjection(value)
        let fetched = try await phone.transport.fetchHeadlineProjection()
        XCTAssertEqual(fetched, value)
    }
}

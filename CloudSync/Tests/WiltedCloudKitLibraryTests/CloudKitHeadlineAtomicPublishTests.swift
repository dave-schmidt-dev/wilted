import CloudKit
import WiltedLibrary
import XCTest
@testable import WiltedCloudKitLibrary

/// A headline catalog normally goes up as ONE atomic request: new pages and index saved, the previous
/// generation's pages deleted. The fake driver applies an atomic request all or nothing, as CloudKit does.
final class CloudKitHeadlineAtomicPublishTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let mapper = LibraryRecordMapper()

    /// `pages` recent-story pages (24 stories per page).
    private func projection(pages: Int, revision: Int64 = 1, generationID: String = UUID().uuidString) throws
        -> LibraryHeadlineProjection {
        let recent = try (0..<(pages * 24)).map { index in
            try LibraryHeadlineStory(
                id: "story-\(generationID.prefix(4))-\(index)", title: "Story \(index)", publisherID: "feed-1",
                publisherName: "Example", link: URL(string: "https://example.com/story-\(index)"), publishedAt: now,
                firstSeenAt: now, lastSeenAt: now)
        }.sorted { ($0.recentAnchorAt, $0.id) > ($1.recentAnchorAt, $1.id) }
        return try LibraryHeadlineProjection(
            generationID: generationID, revision: revision, updatedAt: now, recent: recent, saved: [], publishers: [])
    }

    private func pageNames(_ value: LibraryHeadlineProjection) throws -> Set<String> {
        Set(try CloudKitLibraryTransport.pages(for: value).map {
            try mapper.recordID(headlineProjectionPage: $0.generationID, kind: $0.kind, pageIndex: $0.pageIndex).recordName
        })
    }

    private var indexName: String { mapper.headlineProjectionIndexRecordID.recordName }

    private func serverNames(_ fixture: MediaFixture) async -> Set<String> {
        Set(await fixture.server.allRecords().map(\.recordID.recordName))
    }

    // a + b
    func testANormalPublishIsOneAtomicSendAndOneReadAndLeavesNoOldPage() async throws {
        let fixture = try MediaFixture()
        let mac = try fixture.endpoint("mac", writer: true)
        let phone = try fixture.endpoint("phone", writer: false)
        let first = try projection(pages: 10)
        try await mac.transport.publishHeadlineProjection(first)
        let next = try projection(pages: 8, revision: 2)
        let sendsBefore = await mac.driver.sendCount
        let readsBefore = await mac.driver.targetedFetches
        let atomicBefore = await mac.driver.atomicSends.count

        try await mac.transport.publishHeadlineProjection(next)

        let sends = await mac.driver.sendCount - sendsBefore
        let reads = await mac.driver.targetedFetches - readsBefore
        XCTAssertEqual(sends, 1)
        XCTAssertEqual(reads, 1, "only the small index read")
        let atomic = await mac.driver.atomicSends
        XCTAssertEqual(atomic.count - atomicBefore, 1)
        let send = try XCTUnwrap(atomic.last)
        XCTAssertTrue(send.atomic)
        XCTAssertEqual(Set(send.saves), try pageNames(next).union([indexName]))
        XCTAssertEqual(Set(send.deletes), try pageNames(first))
        let fetched = try await phone.transport.fetchHeadlineProjection()
        XCTAssertEqual(fetched, next)
        let names = await serverNames(fixture)
        XCTAssertEqual(names, try pageNames(next).union([indexName]), "no old page record remains")
    }

    // g
    func testAFirstPublishIsOneAtomicSendWithNoDeletes() async throws {
        let fixture = try MediaFixture()
        let mac = try fixture.endpoint("mac", writer: true)
        let value = try projection(pages: 5)
        try await mac.transport.publishHeadlineProjection(value)
        let atomic = await mac.driver.atomicSends
        XCTAssertEqual(atomic.count, 1)
        XCTAssertEqual(atomic.first?.deletes, [])
        XCTAssertEqual(Set(atomic.first?.saves ?? []), try pageNames(value).union([indexName]))
        let sends = await mac.driver.sendCount
        XCTAssertEqual(sends, 1)
    }

    // c
    func testAStaleIndexTagRebuildsOnTheServerIndexAndRetriesOnce() async throws {
        let fixture = try MediaFixture()
        let mac = try fixture.endpoint("mac", writer: true)
        let other = try fixture.endpoint("mac-2", writer: true)
        let phone = try fixture.endpoint("phone", writer: false)
        let first = try projection(pages: 4)
        try await mac.transport.publishHeadlineProjection(first)
        let rival = try projection(pages: 3, revision: 5)
        let next = try projection(pages: 6, revision: 6)
        // Another writer replaces the catalog after this one read the index and before its send lands.
        await mac.driver.failNextAtomicSend(on: indexName, code: .serverRecordChanged) {
            try? await other.transport.publishHeadlineProjection(rival)
        }
        let atomicBefore = await mac.driver.atomicSends.count

        try await mac.transport.publishHeadlineProjection(next)

        let atomic = await mac.driver.atomicSends
        XCTAssertEqual(atomic.count - atomicBefore, 2, "the stale send, then exactly one rebuilt send")
        XCTAssertEqual(Set(atomic.last?.deletes ?? []), try pageNames(rival), "rebuilt against the server's index")
        let fetched = try await phone.transport.fetchHeadlineProjection()
        XCTAssertEqual(fetched, next)
        let names = await serverNames(fixture)
        XCTAssertEqual(names, try pageNames(next).union([indexName]))
    }

    func testAnOldPageThatIsAlreadyGoneIsDroppedFromTheDeletesAndTheRetrySucceeds() async throws {
        let fixture = try MediaFixture()
        let mac = try fixture.endpoint("mac", writer: true)
        let phone = try fixture.endpoint("phone", writer: false)
        let first = try projection(pages: 4)
        try await mac.transport.publishHeadlineProjection(first)
        let missing = try XCTUnwrap(try pageNames(first).sorted().first)
        await fixture.server.remove(CKRecord.ID(recordName: missing, zoneID: mapper.zoneID), via: "test")
        let next = try projection(pages: 2, revision: 2)
        let atomicBefore = await mac.driver.atomicSends.count

        try await mac.transport.publishHeadlineProjection(next)

        let atomic = await mac.driver.atomicSends
        XCTAssertEqual(atomic.count - atomicBefore, 2)
        XCTAssertFalse(atomic.last?.deletes.contains(missing) ?? true)
        let fetched = try await phone.transport.fetchHeadlineProjection()
        XCTAssertEqual(fetched, next)
        let names = await serverNames(fixture)
        XCTAssertEqual(names, try pageNames(next).union([indexName]))
    }

    // d
    func testAFailedAtomicSendThrowsAndTheOldCatalogStaysCompleteAndReadable() async throws {
        let fixture = try MediaFixture()
        let mac = try fixture.endpoint("mac", writer: true)
        let phone = try fixture.endpoint("phone", writer: false)
        let first = try projection(pages: 6)
        try await mac.transport.publishHeadlineProjection(first)
        let before = await serverNames(fixture)
        let next = try projection(pages: 5, revision: 2)

        await mac.driver.setFailSends(true)
        do {
            try await mac.transport.publishHeadlineProjection(next)
            XCTFail("a failed send must surface")
        } catch {}
        await mac.driver.setFailSends(false)
        var fetched = try await phone.transport.fetchHeadlineProjection()
        XCTAssertEqual(fetched, first)

        // A per-record failure that is not a stale tag: the engine reports it and CloudKit changes nothing.
        let page = try XCTUnwrap(try pageNames(next).sorted().first)
        await mac.driver.failNextAtomicSend(on: page, code: .quotaExceeded)
        let sendsBefore = await mac.driver.sendCount
        do {
            try await mac.transport.publishHeadlineProjection(next)
            XCTFail("a rejected record must surface")
        } catch {}
        let sends = await mac.driver.sendCount - sendsBefore
        XCTAssertEqual(sends, 1, "only a stale tag or a missing page is retried")
        fetched = try await phone.transport.fetchHeadlineProjection()
        XCTAssertEqual(fetched, first)
        let after = await serverNames(fixture)
        XCTAssertEqual(after, before, "no partial state")
    }

    // e
    func testRetiredAndStagedGenerationsFromTheOldProtocolAreCleanedByTheSameSingleSend() async throws {
        let fixture = try MediaFixture()
        let mac = try fixture.endpoint("mac", writer: true)
        let phone = try fixture.endpoint("phone", writer: false)
        let active = try projection(pages: 3)
        try await mac.transport.publishHeadlineProjection(active)
        let next = try projection(pages: 2, revision: 2)

        // An interrupted old publish: a retired generation, plus a staged one that is the very catalog about to publish.
        let retired = try projection(pages: 2, generationID: UUID().uuidString)
        let retiredPages = try CloudKitLibraryTransport.pages(for: retired)
        for page in retiredPages { await fixture.server.putRaw(try mapper.record(headlineProjectionPage: page)) }
        let stagedPages = try CloudKitLibraryTransport.pages(for: next)
        for page in stagedPages { await fixture.server.putRaw(try mapper.record(headlineProjectionPage: page)) }
        let present = await fixture.server.present([mapper.headlineProjectionIndexRecordID])
        let current = try XCTUnwrap(present.first)
        guard case let .headlineProjectionIndex(stored) = try mapper.decode(current) else { return XCTFail("not an index") }
        let dirty = try LibraryHeadlineProjectionIndex(
            generationID: stored.generationID, revision: stored.revision, updatedAt: stored.updatedAt,
            recentPageCount: stored.recentPageCount, savedPageCount: stored.savedPageCount,
            publisherPageCount: stored.publisherPageCount, expiredPageCount: stored.expiredPageCount,
            retiredGenerations: [try LibraryHeadlineProjectionGeneration(
                id: retired.generationID, recentPageCount: 2, savedPageCount: 0, publisherPageCount: 0)],
            stagedGenerations: [try LibraryHeadlineProjectionGeneration(
                id: next.generationID, recentPageCount: 2, savedPageCount: 0, publisherPageCount: 0)])
        await fixture.server.putRaw(try mapper.record(headlineProjectionIndex: dirty, existing: current))
        let sendsBefore = await mac.driver.sendCount

        try await mac.transport.publishHeadlineProjection(next)

        let sends = await mac.driver.sendCount - sendsBefore
        XCTAssertEqual(sends, 1)
        let lastSends = await mac.driver.atomicSends
        let send = try XCTUnwrap(lastSends.last)
        XCTAssertEqual(Set(send.deletes), try pageNames(active).union(pageNames(retired)),
                       "active and retired pages go; the staged pages are the new ones and stay")
        let fetched = try await phone.transport.fetchHeadlineProjection()
        XCTAssertEqual(fetched, next)
        let names = await serverNames(fixture)
        XCTAssertEqual(names, try pageNames(next).union([indexName]))
    }

    func testAnOldProtocolLeftoverOnTheCurrentGenerationIsCleanedWithoutRewritingPages() async throws {
        let fixture = try MediaFixture()
        let mac = try fixture.endpoint("mac", writer: true)
        let active = try projection(pages: 3)
        try await mac.transport.publishHeadlineProjection(active)
        let retired = try projection(pages: 2, generationID: UUID().uuidString)
        for page in try CloudKitLibraryTransport.pages(for: retired) {
            await fixture.server.putRaw(try mapper.record(headlineProjectionPage: page))
        }
        let present = await fixture.server.present([mapper.headlineProjectionIndexRecordID])
        let current = try XCTUnwrap(present.first)
        guard case let .headlineProjectionIndex(stored) = try mapper.decode(current) else { return XCTFail("not an index") }
        let dirty = try LibraryHeadlineProjectionIndex(
            generationID: stored.generationID, revision: stored.revision, updatedAt: stored.updatedAt,
            recentPageCount: stored.recentPageCount, savedPageCount: 0, publisherPageCount: 0, expiredPageCount: 0,
            retiredGenerations: [try LibraryHeadlineProjectionGeneration(
                id: retired.generationID, recentPageCount: 2, savedPageCount: 0, publisherPageCount: 0)])
        await fixture.server.putRaw(try mapper.record(headlineProjectionIndex: dirty, existing: current))

        try await mac.transport.publishHeadlineProjection(active)

        let lastSends = await mac.driver.atomicSends
        let send = try XCTUnwrap(lastSends.last)
        XCTAssertEqual(send.saves, [indexName])
        XCTAssertEqual(Set(send.deletes), try pageNames(retired))
        let names = await serverNames(fixture)
        XCTAssertEqual(names, try pageNames(active).union([indexName]))
    }

    // f
    func testACatalogAtTheLimitIsAtomicAndOneAboveItUsesTheStagedProtocol() async throws {
        let limit = CloudKitHeadlineAtomicLimits.maximumRecords
        let fixture = try MediaFixture()
        let mac = try fixture.endpoint("mac", writer: true)
        let phone = try fixture.endpoint("phone", writer: false)
        let fits = try projection(pages: limit - 1)
        try await mac.transport.publishHeadlineProjection(fits)
        var atomic = await mac.driver.atomicSends
        XCTAssertEqual(atomic.count, 1, "\(limit - 1) pages plus the index is exactly the limit")

        let large = try projection(pages: limit, revision: 2)
        try await mac.transport.publishHeadlineProjection(large)
        atomic = await mac.driver.atomicSends
        XCTAssertEqual(atomic.count, 1, "no further atomic send: this catalog is over the limit")
        let fetched = try await phone.transport.fetchHeadlineProjection()
        XCTAssertEqual(fetched, large)
        let names = await serverNames(fixture)
        XCTAssertEqual(names, try pageNames(large).union([indexName]), "the staged path also leaves no old page")
    }

    func testAReplacementWhoseDeletesPushItOverTheLimitUsesTheStagedProtocol() async throws {
        let fixture = try MediaFixture()
        let mac = try fixture.endpoint("mac", writer: true)
        let phone = try fixture.endpoint("phone", writer: false)
        let half = CloudKitHeadlineAtomicLimits.maximumRecords / 2 + 1
        try await mac.transport.publishHeadlineProjection(try projection(pages: half))
        let next = try projection(pages: half, revision: 2)
        let atomicBefore = await mac.driver.atomicSends.count
        let sendsBefore = await mac.driver.sendCount

        try await mac.transport.publishHeadlineProjection(next)

        let atomicAfter = await mac.driver.atomicSends.count
        let sendsAfter = await mac.driver.sendCount
        XCTAssertEqual(atomicAfter, atomicBefore)
        XCTAssertGreaterThan(sendsAfter - sendsBefore, 1)
        let fetched = try await phone.transport.fetchHeadlineProjection()
        XCTAssertEqual(fetched, next)
    }

    func testRefusedAtomicSendWithLimitExceededOnEveryRecordFallsBackToStagedAndSkipsAtomicThereafter() async throws {
        let fixture = try MediaFixture()
        let mac = try fixture.endpoint("mac", writer: true)
        let phone = try fixture.endpoint("phone", writer: false)
        let first = try projection(pages: 4)
        try await mac.transport.publishHeadlineProjection(first)

        let next = try projection(pages: 3, revision: 2)
        await mac.driver.failNextAtomicSendOnAllRecords(code: .limitExceeded)
        let atomicBefore = await mac.driver.atomicSends.count
        let sendsBefore = await mac.driver.sendCount

        try await mac.transport.publishHeadlineProjection(next)

        let atomicAfterRefusal = await mac.driver.atomicSends.count
        let sendsAfterRefusal = await mac.driver.sendCount
        let fetchedNext = try await phone.transport.fetchHeadlineProjection()
        let namesAfterNext = await serverNames(fixture)
        XCTAssertEqual(atomicAfterRefusal - atomicBefore, 1, "tried atomic once before falling back")
        XCTAssertGreaterThan(sendsAfterRefusal - sendsBefore, 1, "staged protocol completed the publish")
        XCTAssertEqual(fetchedNext, next)
        XCTAssertEqual(namesAfterNext, try pageNames(next).union([indexName]))

        // Subsequent publishes must not attempt the atomic path again on this transport.
        let third = try projection(pages: 2, revision: 3)
        try await mac.transport.publishHeadlineProjection(third)
        let atomicAfterThird = await mac.driver.atomicSends.count
        let fetchedThird = try await phone.transport.fetchHeadlineProjection()
        let namesAfterThird = await serverNames(fixture)
        XCTAssertEqual(atomicAfterThird, atomicAfterRefusal, "no atomic send after refusal")
        XCTAssertEqual(fetchedThird, third)
        XCTAssertEqual(namesAfterThird, try pageNames(third).union([indexName]))
    }

    func testThrownAtomicRefusalFallsBackToStagedInSameCall() async throws {
        let fixture = try MediaFixture()
        let mac = try fixture.endpoint("mac", writer: true)
        let phone = try fixture.endpoint("phone", writer: false)
        let first = try projection(pages: 3)
        try await mac.transport.publishHeadlineProjection(first)

        let next = try projection(pages: 4, revision: 2)
        await mac.driver.failNextAtomicSend(throwing: CKError(.limitExceeded))
        let atomicBefore = await mac.driver.atomicSends.count

        try await mac.transport.publishHeadlineProjection(next)

        let atomicAfter = await mac.driver.atomicSends.count
        let fetched = try await phone.transport.fetchHeadlineProjection()
        let names = await serverNames(fixture)
        XCTAssertEqual(atomicAfter - atomicBefore, 1)
        XCTAssertEqual(fetched, next)
        XCTAssertEqual(names, try pageNames(next).union([indexName]))
    }

    func testNetworkFailureOnAtomicSendThrowsAndNextPublishTriesAtomicAgain() async throws {
        let fixture = try MediaFixture()
        let mac = try fixture.endpoint("mac", writer: true)
        let phone = try fixture.endpoint("phone", writer: false)
        let first = try projection(pages: 3)
        try await mac.transport.publishHeadlineProjection(first)

        let next = try projection(pages: 2, revision: 2)
        await mac.driver.setFailSends(true)
        do {
            try await mac.transport.publishHeadlineProjection(next)
            XCTFail("network failure must throw")
        } catch {}
        await mac.driver.setFailSends(false)

        let atomicBefore = await mac.driver.atomicSends.count
        let sendsBefore = await mac.driver.sendCount
        try await mac.transport.publishHeadlineProjection(next)

        let atomicAfter = await mac.driver.atomicSends.count
        let sendsAfter = await mac.driver.sendCount
        let fetched = try await phone.transport.fetchHeadlineProjection()
        XCTAssertEqual(atomicAfter - atomicBefore, 1, "next publish still tries atomic")
        XCTAssertEqual(sendsAfter - sendsBefore, 1, "succeeded in one atomic send")
        XCTAssertEqual(fetched, next)
    }
}

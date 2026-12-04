import Foundation
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltedMac
@testable import WiltedProducer

/// While the inbound poller is running, neither automatic headline work nor `requestPublish()`
/// starts its own publisher pass: the catalog goes out with the next 30 s sync round (`tickRound()`).
@MainActor
final class WiltedMacHeadlinePublishTimingTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func candidate(_ id: String) -> NewsHeadlineCandidate {
        NewsHeadlineCandidate(
            id: id, feedTitle: "Wire", feedID: "feed-1", title: "Council approves plan \(id)",
            publishedAt: now, link: URL(string: "https://story.example.test/\(id)"), categories: ["Local"])
    }

    /// Lets the controller's trigger loop and any pass it started run to the point where they wait.
    private func drain() async {
        for _ in 0..<200 { await Task.yield() }
    }

    func testAutomaticCatalogChangesWaitForTheNextRoundAndOwnerActionsDoNot() async throws {
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("headline-publish-timing"),
            storeBootstrap: { url in try LocalLibraryStore(url: url) },
            preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        let device = model.libraryDeviceID()
        let account = WiltedMacLibraryAccountFixture()
        XCTAssertTrue(model.startLibrarySyncIfEnabled(
            environment: ["WILTED_LIBRARY_SYNC": "1"],
            transport: InMemoryLibraryTransport(deviceID: device, server: InMemoryLibraryServer(writerDeviceID: device)),
            debounce: .milliseconds(20), account: account.source))
        account.signIn(recordName: "headline-timing-owner")
        await WiltedMacHeadless.eventually("account gate open") { model.libraryAccountStatus == .active }
        let controller = try XCTUnwrap(model.librarySyncController)
        await controller.tickRound()
        await drain()
        let settled = controller.passCount

        let state = model.headlineCatalogState
        for index in 0..<5 { try state.mergeCandidates([candidate("auto-\(index)")], at: now) }
        _ = state.reconcileFilteredStories(at: now.addingTimeInterval(48 * 3_600))
        state.refresh(at: now.addingTimeInterval(72 * 3_600))
        _ = state.projectionForPublication(at: now.addingTimeInterval(96 * 3_600))
        await drain()
        XCTAssertEqual(controller.passCount, settled, "no automatic catalog change starts its own pass")

        await controller.tickRound()
        XCTAssertEqual(controller.passCount, settled + 1, "the next round carries them in one pass")

        controller.requestPublish()
        await Task.yield()
        XCTAssertEqual(controller.passCount, settled + 1, "while the poller runs, requestPublish waits for the next round")

        await controller.tickRound()
        XCTAssertEqual(controller.passCount, settled + 2, "tickRound publishes the pending change")
        model.stopLibrarySync()
        await model.waitForLibrarySyncShutdown()
    }
}

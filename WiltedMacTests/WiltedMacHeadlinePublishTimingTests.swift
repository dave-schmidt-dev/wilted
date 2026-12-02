import Foundation
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltedMac
@testable import WiltedProducer

/// Automatic headline work (feed refreshes, pruning, topic reconciliation) never starts its own
/// publisher pass: the catalog goes out with the next 30 s sync round. Only an owner action asks
/// for a pass at once.
@MainActor
final class WiltedMacHeadlinePublishTimingTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func candidate(_ id: String) -> NewsHeadlineCandidate {
        NewsHeadlineCandidate(
            id: id, feedTitle: "Wire", feedID: "feed-1", title: "Council approves plan \(id)",
            publishedAt: now, link: URL(string: "https://story.example.test/\(id)"), categories: ["Local"])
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
        try await Task.sleep(for: .milliseconds(300))
        let settled = controller.passCount

        let state = model.headlineCatalogState
        for index in 0..<5 { try state.mergeCandidates([candidate("auto-\(index)")], at: now) }
        _ = state.reconcileFilteredStories(at: now.addingTimeInterval(48 * 3_600))
        state.refresh(at: now.addingTimeInterval(72 * 3_600))
        _ = state.projectionForPublication(at: now.addingTimeInterval(96 * 3_600))
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(controller.passCount, settled, "no automatic catalog change starts its own pass")

        await controller.tickRound()
        XCTAssertEqual(controller.passCount, settled + 1, "the next round carries them in one pass")

        controller.requestPublish()
        await WiltedMacHeadless.eventually("owner action pass") { controller.passCount == settled + 2 }
        model.stopLibrarySync()
        await model.waitForLibrarySyncShutdown()
    }
}

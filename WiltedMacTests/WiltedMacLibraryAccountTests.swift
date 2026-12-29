import Foundation
import WiltedCloudKit
import WiltedDomain
import WiltedLibrary
import WiltedProducer
import XCTest
@testable import WiltedMac

/// Holds a transport call after the server answered and before the caller sees the result.
private struct NotebookModeLibraryTransport: LibraryTransport {
    let notebookCloudWriteMode: NotebookCloudWriteMode

    func fetchChanges(since token: LibraryChangeToken?) async throws -> LibraryChangeBatch {
        LibraryChangeBatch(generationID: "empty", changes: [], token: token)
    }
    func push(changes: [PendingLibraryChange]) async throws -> LibraryPushResult { LibraryPushResult() }
    func send(intent: LibraryIntent) async throws {}
    func listIntents() async throws -> [LibraryIntent] { [] }
    func publish(_ record: DevicePlaybackPosition, as channel: PlaybackChannel) async throws {}
    func fetchDeviceRecords() async throws -> LibraryDeviceRecords { LibraryDeviceRecords() }
}

private actor HeldCall {
    private var arrived = false
    private var released = false
    private var arrivals: [CheckedContinuation<Void, Never>] = []
    private var releases: [CheckedContinuation<Void, Never>] = []

    func hold() async {
        arrived = true
        arrivals.forEach { $0.resume() }
        arrivals.removeAll()
        if !released { await withCheckedContinuation { releases.append($0) } }
    }

    func waitUntilHeld() async { if !arrived { await withCheckedContinuation { arrivals.append($0) } } }

    func release() {
        released = true
        releases.forEach { $0.resume() }
        releases.removeAll()
    }
}

/// Task 5.0: the library publisher sends only for the persisted, hashed owner of this library.
@MainActor
final class WiltedMacLibraryAccountTests: XCTestCase {
    func testPublicationOwnerRequiresCurrentLaunchApprovalNotOnlyStoredBinding() async throws {
        let fixture = WiltedMacLibraryAccountFixture(); let owner = token(ownerName)
        let account = WiltedMacLibraryAccountController(source: fixture.source,
            persistence: .init(load: { try LocalLibraryAccountBinding(state: .bound, ownerToken: owner) }, save: { _ in }),
            isLibraryEmpty: { true })
        account.start(); try await eventually("restored awaiting identity") { account.binding != nil }
        XCTAssertNil(account.approvedPublicationOwner)
        fixture.signIn(recordName: ownerName); try await eventually("current owner approved") { account.status == .active }
        XCTAssertEqual(account.approvedPublicationOwner, owner); await account.close()
    }
    func testPublicationOwnerClosesImmediatelyOnHeldOrStoppedAccount() async throws {
        let fixture = WiltedMacLibraryAccountFixture(); let owner = token(ownerName)
        let account = WiltedMacLibraryAccountController(source: fixture.source,
            persistence: .init(load: { try LocalLibraryAccountBinding(state: .bound, ownerToken: owner) }, save: { _ in }),
            isLibraryEmpty: { true })
        account.start(); fixture.signIn(recordName: ownerName)
        try await eventually("approved") { account.status == .active }; XCTAssertEqual(account.approvedPublicationOwner, owner)
        fixture.emit(.quarantineRequired(.signOut)); try await eventually("held") { !account.gate.isOpen }
        XCTAssertNil(account.approvedPublicationOwner); await account.close(); XCTAssertNil(account.approvedPublicationOwner)
    }

    func testPublicationReadAndWriteRespectAccountGateAndForwardMetadata() async throws {
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let inner = InMemoryLibraryTransport(deviceID: "mac", server: server, verifiedOwnerToken: "owner")
        let gate = WiltedMacLibraryAccountGate(open: false)
        let wrapped = WiltedMacAccountGatedLibraryTransport(inner: inner, gate: gate)
        let value = try LibraryPublication(id: "p", publishedAt: Date(timeIntervalSince1970: 1), writerDeviceID: "mac")
        do { try await wrapped.publishPublication(value); XCTFail("closed gate published") }
        catch { XCTAssertEqual(error as? WiltedMacLibraryAccountError, .notApproved) }
        do { _ = try await wrapped.readPublication(); XCTFail("closed gate read") }
        catch { XCTAssertEqual(error as? WiltedMacLibraryAccountError, .notApproved) }
        gate.reopen()
        try await wrapped.publishPublication(value)
        let seen = try await wrapped.readPublication()
        let batch = try await wrapped.fetchChanges(since: nil)
        XCTAssertEqual(seen, value)
        XCTAssertEqual(batch.observedPublication, value)
        XCTAssertEqual(batch.provenance?.ownerToken, "owner")
    }

    func testAccountGateForwardsNotebookWriteModeWithoutWideningIt() {
        let gate = WiltedMacLibraryAccountGate(open: true)
        let development = WiltedMacAccountGatedLibraryTransport(
            inner: NotebookModeLibraryTransport(notebookCloudWriteMode: .development), gate: gate)
        let localOnly = WiltedMacAccountGatedLibraryTransport(
            inner: NotebookModeLibraryTransport(notebookCloudWriteMode: .localOnly), gate: gate)

        XCTAssertEqual(development.notebookCloudWriteMode, .development)
        XCTAssertEqual(localOnly.notebookCloudWriteMode, .localOnly)
    }

    func testReceiptReadSuspendedAcrossCloseReopenIsSuperseded() async throws {
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let inner = InMemoryLibraryTransport(deviceID: "mac", server: server)
        let gate = WiltedMacLibraryAccountGate(open: true)
        let wrapped = WiltedMacAccountGatedLibraryTransport(inner: inner, gate: gate)
        let value = try LibraryPublication(id: "p", publishedAt: Date(), writerDeviceID: "mac")
        try await inner.publishPublication(value)
        let held = HeldCall()
        await inner.setAfterPublicationHook { await held.hold() }
        let task = Task { try await wrapped.readPublication() }
        await held.waitUntilHeld()
        gate.close()
        gate.reopen()
        await held.release()
        do { _ = try await task.value; XCTFail("old receipt returned across reopen") }
        catch { XCTAssertEqual(error as? LibraryTransportError, .superseded) }
    }
    private let flagOn = ["WILTED_LIBRARY_SYNC": "1"]
    private let ownerName = "_a71c-raw-icloud-owner-record"
    private let otherName = "_b82d-raw-icloud-other-record"
    private let feedURL = URL(string: "https://feeds.example.test/account.xml")!
    private let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))

    private func launch(_ directory: URL) async throws -> (WiltedMacModel, LocalLibraryStore) {
        let preferences = WiltedMacTestPreferences.ephemeral()
        preferences.set("mac-account", forKey: WiltedMacModel.libraryDeviceIDPreferenceKey)
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            storeBootstrap: { try LocalLibraryStore(url: $0) }, preferences: preferences)
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        return (model, try XCTUnwrap(model.store))
    }

    @discardableResult
    private func start(
        _ model: WiltedMacModel, _ fixture: WiltedMacLibraryAccountFixture, _ transport: InMemoryLibraryTransport
    ) throws -> WiltedMacLibrarySyncController {
        XCTAssertTrue(model.startLibrarySyncIfEnabled(
            environment: flagOn, transport: transport, debounce: .milliseconds(10), account: fixture.source))
        return try XCTUnwrap(model.librarySyncController)
    }

    private func relaunchBoundary(_ model: WiltedMacModel) async {
        model.stopLibrarySync()
        await model.waitForLibrarySyncShutdown()
    }

    private func seed(_ store: LocalLibraryStore) async throws {
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        try await store.save(feed: try PodcastFeed(itemID: feedID, canonicalURL: feedURL, title: "Show", createdAt: created))
        let enclosure = URL(string: "https://media.example.test/account-a.mp3")!
        try await store.save(episode: try PodcastEpisode(
            itemID: try ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: "a", enclosureURL: enclosure),
            feedID: feedID, feedURL: feedURL, rssGUID: "a", title: "Episode a", publishedTime: created,
            enclosureURL: enclosure, enclosureMediaType: "audio/mpeg", createdAt: created))
    }

    private func eventually(_ what: String, _ condition: () async -> Bool) async throws {
        // Returns at once on success; the long limit only matters on a busy Mac.
        for _ in 0..<1500 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for \(what)")
    }

    private func pair() -> (InMemoryLibraryServer, InMemoryLibraryTransport) {
        let server = InMemoryLibraryServer(writerDeviceID: "mac-account")
        return (server, InMemoryLibraryTransport(deviceID: "mac-account", server: server))
    }

    private func token(_ name: String) -> String { CloudKitAccountIdentity.token(for: name) }

    func testQueueOwnerChangesBeforeOpeningAndAcrossAwaitingControllerReplacement() async throws {
        let (model, store) = try await launch(wiltedTemporaryDirectory("queue-owner"))
        addTeardownBlock { await model.close() }
        let clip = try LibraryNotebookEntry(
            id: ItemID(rawValue: "private-clip"), sourceItemID: ItemID(rawValue: "episode"),
            sourceRevision: RevisionID(rawValue: "revision"), sourceTitle: "Private excerpt", sourceURL: feedURL,
            startSeconds: 1, endSeconds: 3, capturedOn: .mac)
        let row = WiltedMacEpisode(id: "episode", title: "Episode", feedTitle: "Show", summary: "", artworkURL: nil,
            releasedAt: Date(), durationSeconds: 30, playbackSeconds: 3, downloadState: .completed)
        func edit() -> Int {
            model.navigationState.reader = .init(section: "transcript", itemID: row.id, destination: "larder",
                                                  clipID: clip.id.rawValue)
            model.navigationState.kept = [.init(row)]
            model.queueUI.readerClip = clip
            model.queueUI.noteDrafts[clip.id.rawValue] = .init(base: clip, text: "Local only")
            return model.queueUI.ownerGeneration
        }
        func assertInvalidated(_ generation: Int) {
            XCTAssertGreaterThan(model.queueUI.ownerGeneration, generation)
            XCTAssertNil(model.queueUI.readerClip)
            XCTAssertNil(model.navigationState.reader)
            XCTAssertTrue(model.queueUI.noteDrafts.isEmpty)
            XCTAssertTrue(model.navigationState.kept.isEmpty)
        }
        let local = await model.notebookLocalScope()
        let unbound = try XCTUnwrap(local)
        XCTAssertNil(unbound.ownerToken)
        try await store.saveNotebookEntry(clip, in: unbound)
        let prior = try await model.loadNotebookEntries()
        XCTAssertEqual(prior, [clip])
        XCTAssertNil(model.libraryAccountStatus)
        let direct = edit()
        model.libraryAccountStatus = .active
        assertInvalidated(direct)
        model.libraryAccountStatus = nil

        let first = WiltedMacLibraryAccountFixture()
        let localEdit = edit()
        try start(model, first, pair().1)
        try await eventually("local binding hydrated") { !first.seeds.isEmpty }
        XCTAssertEqual(model.libraryAccountStatus, .awaitingAccount)
        XCTAssertEqual(model.queueUI.ownerGeneration, localEdit)
        first.signIn(recordName: ownerName)
        try await eventually("first empty catalog owner") { model.libraryAccountStatus == .active }
        assertInvalidated(localEdit)
        let nowBound = try await model.loadNotebookEntries()
        XCTAssertTrue(nowBound.isEmpty)
        let retained = try await store.notebookEntries(in: unbound, includingDeleted: false)
        XCTAssertEqual(retained, [clip], "no local clip was migrated or discarded")
        await relaunchBoundary(model)

        let a = WiltedMacLibraryAccountFixture()
        try start(model, a, pair().1)
        try await eventually("restored binder seeded") { !a.seeds.isEmpty }
        XCTAssertEqual(model.libraryAccountStatus, .awaitingAccount)
        let firstScope = await model.notebookLocalScope()
        try await store.saveNotebookEntry(clip, in: XCTUnwrap(firstScope))
        let opened = try await model.loadNotebookEntries()
        XCTAssertEqual(opened, [clip])
        let priorOwner = edit()
        await relaunchBoundary(model)
        try await store.save(libraryAccountBinding: LocalLibraryAccountBinding(state: .bound, ownerToken: token(otherName)))
        let b = WiltedMacLibraryAccountFixture()
        try start(model, b, pair().1)
        XCTAssertEqual(model.queueUI.ownerGeneration, priorOwner)
        try await eventually("replacement hydrated without status signal") { !b.seeds.isEmpty }
        XCTAssertEqual(model.libraryAccountStatus, .awaitingAccount)
        assertInvalidated(priorOwner)
        let replacement = try await model.loadNotebookEntries()
        XCTAssertTrue(replacement.isEmpty)
        a.emit(.ownershipConfirmed)
        b.emit(.ownershipConfirmed)
        try await eventually("only the replacement opens") { model.libraryAccountStatus == .active }
        XCTAssertTrue(model.libraryAccount?.approvedPublicationOwner == token(otherName))
        assertInvalidated(priorOwner)
    }

    // MARK: First approval and relaunch

    func testFirstOwnerOfAnEmptyLibraryBindsAndSurvivesRelaunchWithoutReview() async throws {
        let directory = wiltedTemporaryDirectory("account-first-owner")
        let (model, store) = try await launch(directory)
        let fixture = WiltedMacLibraryAccountFixture()
        let (server, transport) = pair()
        let controller = try start(model, fixture, transport)
        XCTAssertEqual(model.libraryAccountStatus, .awaitingAccount, "nothing is sent before the account is known")
        XCTAssertNil(controller.inbound?.poller, "the poller waits for the account")

        fixture.signIn(recordName: ownerName)
        try await eventually("first owner bound") { model.libraryAccountStatus == .active }
        let bound = try await store.libraryAccountBinding()
        XCTAssertEqual(bound?.state, .bound)
        XCTAssertEqual(bound?.ownerToken, token(ownerName), "the owner is stored hashed")
        XCTAssertNotNil(controller.inbound?.poller, "the poller starts once the owner is bound")
        // The gate opening starts the poller, whose first round is the one pass; its publish request
        // is left to that round. An edit after it waits for the next round.
        try await eventually("first round publishes for the owner") {
            controller.passCount >= 1 && controller.triggersDeferredToRound >= 1 && !controller.pendingTrigger
        }
        XCTAssertEqual(controller.passCount, 1, "opening the gate makes one pass, not two")
        try await seed(store)
        await controller.tickRound()
        let published = await server.currentSnapshot.entries.count
        XCTAssertEqual(published, 1, "the next round publishes for the owner")
        await relaunchBoundary(model)

        let (relaunched, _) = try await launch(directory)
        let next = WiltedMacLibraryAccountFixture()
        let (_, nextTransport) = pair()
        try start(relaunched, next, nextTransport)
        next.signIn(recordName: ownerName)
        try await eventually("same owner resumes after relaunch") { relaunched.libraryAccountStatus == .active }
        XCTAssertEqual(next.resets, 0, "the same owner needs no review and no transport reset")
        await relaunchBoundary(relaunched)
    }

    func testUnboundLibraryWithDataNeedsApprovalEvenAfterRelaunch() async throws {
        let directory = wiltedTemporaryDirectory("account-unbound-review")
        let (model, store) = try await launch(directory)
        try await seed(store)
        let fixture = WiltedMacLibraryAccountFixture()
        let (server, transport) = pair()
        let controller = try start(model, fixture, transport)
        fixture.signIn(recordName: ownerName)
        try await eventually("review required") { model.libraryAccountStatus == .reviewRequired(.unboundLibrary) }
        await controller.tickRound()
        XCTAssertEqual(model.libraryAccountStatus, .reviewRequired(.unboundLibrary))
        let unsent = await server.currentSnapshot.entries
        XCTAssertTrue(unsent.isEmpty, "an unbound library with data publishes nothing before review")
        await relaunchBoundary(model)

        let (relaunched, reopened) = try await launch(directory)
        let next = WiltedMacLibraryAccountFixture()
        let relaunchedController = try start(relaunched, next, transport)
        try await eventually("review state hydrated") { relaunched.libraryAccountStatus == .reviewRequired(.unboundLibrary) }
        next.signIn(recordName: ownerName)
        await relaunchedController.tickRound()
        do {
            _ = try await relaunchedController.publisher.sync()
            XCTFail("relaunch must reject publishing before approval")
        } catch {
            XCTAssertEqual(error as? WiltedMacLibraryAccountError, .notApproved)
        }
        let stillUnsent = await server.currentSnapshot.entries
        XCTAssertTrue(stillUnsent.isEmpty)

        let approved = await relaunched.approveLibraryAccountReview()
        XCTAssertTrue(approved)
        try await eventually("approval resumes") { relaunched.libraryAccountStatus == .active }
        try await eventually("approval publishes") { await server.currentSnapshot.entries.count == 1 }
        let binding = try await reopened.libraryAccountBinding()
        XCTAssertEqual(binding?.state, .bound)
        XCTAssertEqual(binding?.ownerToken, token(ownerName))
        await relaunchBoundary(relaunched)
    }

    // MARK: Quarantine and recovery

    func testSignOutQuarantinesStopsThePollerAndTheSameOwnerRecovers() async throws {
        let directory = wiltedTemporaryDirectory("account-sign-out")
        let (model, store) = try await launch(directory)
        let fixture = WiltedMacLibraryAccountFixture()
        let (_, transport) = pair()
        let controller = try start(model, fixture, transport)
        fixture.signIn(recordName: ownerName)
        try await eventually("bound") { model.libraryAccountStatus == .active }

        fixture.emit(.quarantineRequired(.signOut))
        try await eventually("quarantined") { model.libraryAccountStatus == .reviewRequired(.signOut) }
        XCTAssertFalse(controller.account?.gate.isOpen ?? true)
        XCTAssertNil(controller.inbound?.poller, "sign-out halts the poller")
        let quarantined = try await store.libraryAccountBinding()
        XCTAssertEqual(quarantined?.state, .quarantined)
        XCTAssertEqual(quarantined?.ownerToken, token(ownerName), "pending work stays bound to the original owner")

        // The transport confirms the account it adopted this session is back.
        fixture.emit(.ownershipConfirmed)
        try await eventually("same owner recovered") { model.libraryAccountStatus == .active }
        XCTAssertEqual(fixture.resets, 1, "recovery clears the transport's own quarantine")
        XCTAssertNotNil(controller.inbound?.poller)
        let recovered = try await store.libraryAccountBinding()
        XCTAssertEqual(recovered?.state, .bound)
        await relaunchBoundary(model)
    }

    func testADifferentAccountIsRetainedAsAConflictUntilApproved() async throws {
        let directory = wiltedTemporaryDirectory("account-conflict")
        let (model, store) = try await launch(directory)
        let first = WiltedMacLibraryAccountFixture()
        let (_, ownerTransport) = pair()
        try start(model, first, ownerTransport)
        first.signIn(recordName: ownerName)
        try await eventually("bound") { model.libraryAccountStatus == .active }
        try await seed(store)
        await relaunchBoundary(model)

        let (otherServer, otherTransport) = pair()
        for launchIndex in 0..<2 {
            let (relaunched, reopened) = try await launch(directory)
            let fixture = WiltedMacLibraryAccountFixture()
            let controller = try start(relaunched, fixture, otherTransport)
            fixture.signIn(recordName: otherName)
            try await eventually("conflict \(launchIndex)") { relaunched.libraryAccountStatus == .reviewRequired(.ownerMismatch) }
            await controller.tickRound()
            let binding = try await reopened.libraryAccountBinding()
            XCTAssertEqual(binding?.state, .quarantined)
            XCTAssertEqual(binding?.ownerToken, token(ownerName), "the original owner is retained across relaunch")
            XCTAssertEqual(binding?.candidateToken, token(otherName))
            let entries = await otherServer.currentSnapshot.entries
            XCTAssertTrue(entries.isEmpty, "nothing reaches the other account before approval")
            if launchIndex == 1 {
                let approved = await relaunched.approveLibraryAccountReview()
                XCTAssertTrue(approved)
                XCTAssertEqual(fixture.resets, 1)
                try await eventually("approved account receives the library") {
                    await otherServer.currentSnapshot.entries.count == 1
                }
                let rebound = try await reopened.libraryAccountBinding()
                XCTAssertEqual(rebound?.ownerToken, token(otherName))
            }
            await relaunchBoundary(relaunched)
        }
    }

    // MARK: Delayed callbacks and shutdown

    func testDelayedFetchAfterAnAccountChangeWritesNothing() async throws {
        let (model, store) = try await launch(wiltedTemporaryDirectory("account-delayed-fetch"))
        let fixture = WiltedMacLibraryAccountFixture()
        let (server, transport) = pair()
        let held = HeldCall()
        await transport.setAfterFetchHook { await held.hold() }
        let controller = try start(model, fixture, transport)
        fixture.signIn(recordName: ownerName)
        await held.waitUntilHeld()
        try await seed(store)

        fixture.emit(.quarantineRequired(.switchAccounts))
        try await eventually("quarantined") { model.libraryAccountStatus == .reviewRequired(.switchAccounts) }
        await held.release()
        await controller.tickRound()  // Joins the held pass.
        let committed = await transport.committedFetchToken
        XCTAssertNil(committed, "a fetch that returns after the change commits nothing")
        let entries = await server.currentSnapshot.entries
        XCTAssertTrue(entries.isEmpty, "and its pass sends nothing")
        XCTAssertNil(controller.lastReport)
        await relaunchBoundary(model)
    }

    func testDelayedSendAfterAnAccountChangeCommitsNothingAndLaterSendsNeverLeave() async throws {
        let (model, store) = try await launch(wiltedTemporaryDirectory("account-delayed-send"))
        let fixture = WiltedMacLibraryAccountFixture()
        let (server, transport) = pair()
        let controller = try start(model, fixture, transport)
        fixture.signIn(recordName: ownerName)
        try await eventually("bound") { model.libraryAccountStatus == .active }
        await controller.tickRound()
        let held = HeldCall()
        await transport.setAfterPushHook { await held.hold() }
        try await seed(store)
        // While the poller runs, a publish request waits for its next real 30 s round, so this runs that
        // round (`tickRound`, what the poller calls) by hand; the push is held inside it.
        let heldRound = Task { await controller.tickRound() }
        await held.waitUntilHeld()

        fixture.emit(.quarantineRequired(.signOut))
        try await eventually("quarantined") { model.libraryAccountStatus == .reviewRequired(.signOut) }
        await held.release()
        await heldRound.value
        await controller.tickRound()
        let committed = await transport.committedSentToken
        XCTAssertNil(committed, "a send acknowledged after the change commits nothing locally")
        XCTAssertEqual(controller.lastReport?.acknowledged ?? 0, 0, "and its acknowledgement is discarded")

        let before = await server.currentSnapshot.entries.count
        do {
            _ = try await controller.publisher.sync()
            XCTFail("a send started after the change must not reach the transport")
        } catch {
            XCTAssertEqual(error as? WiltedMacLibraryAccountError, .notApproved)
        }
        let after = await server.currentSnapshot.entries.count
        XCTAssertEqual(after, before)
        await relaunchBoundary(model)
    }

    func testStopDuringAnInFlightCallCommitsNothingAndLaterSignalsPersistNothing() async throws {
        let (model, store) = try await launch(wiltedTemporaryDirectory("account-shutdown"))
        let fixture = WiltedMacLibraryAccountFixture()
        let (_, transport) = pair()
        let held = HeldCall()
        await transport.setAfterFetchHook { await held.hold() }
        let controller = try start(model, fixture, transport)
        fixture.signIn(recordName: ownerName)
        await held.waitUntilHeld()
        let account = try XCTUnwrap(controller.account)

        model.stopLibrarySync()
        XCTAssertFalse(account.gate.isOpen, "stop closes the gate synchronously")
        fixture.emit(.quarantineRequired(.signOut))
        await held.release()
        await model.waitForLibrarySyncShutdown()
        let committed = await transport.committedFetchToken
        XCTAssertNil(committed, "an in-flight fetch finishing after stop commits nothing")
        let binding = try await store.libraryAccountBinding()
        XCTAssertEqual(binding?.state, .bound, "a signal after stop persists nothing")
        XCTAssertNil(model.libraryAccountStatus)
        let approved = await account.approve()
        XCTAssertFalse(approved, "a stopped binding cannot be approved")
    }

    // MARK: Privacy and unmanaged transports

    func testAccountLogsAndStatusCarryNoRawIdentifierOrToken() async throws {
        let (model, store) = try await launch(wiltedTemporaryDirectory("account-logs"))
        try await seed(store)
        let fixture = WiltedMacLibraryAccountFixture()
        let (_, transport) = pair()
        let controller = try start(model, fixture, transport)
        fixture.signIn(recordName: ownerName)
        try await eventually("review") { model.libraryAccountStatus == .reviewRequired(.unboundLibrary) }
        _ = await model.approveLibraryAccountReview()
        fixture.emit(.ownershipAdopted(token: otherName))  // An identity the adapter failed to hash.
        try await eventually("ambiguous identity quarantined") {
            model.libraryAccountStatus == .reviewRequired(.ownerMismatch)
        }
        fixture.emit(.quarantineRequired(.switchAccounts))
        try await eventually("switch") { model.libraryAccountStatus == .reviewRequired(.switchAccounts) }
        await controller.tickRound()

        let texts = fixture.loggedLines + [
            String(describing: model.libraryAccountStatus), controller.lastFailure ?? "",
            String(describing: WiltedMacLibraryAccountError.notApproved),
        ]
        XCTAssertFalse(fixture.loggedLines.isEmpty)
        for text in texts {
            for secret in [ownerName, otherName, token(ownerName), token(otherName), "sha256:"] {
                XCTAssertFalse(text.contains(secret), "account output must not carry identifiers: \(text)")
            }
        }
        await relaunchBoundary(model)
    }

    // MARK: Startup account check (Task 5.1)

    @discardableResult
    private func startProbed(
        _ model: WiltedMacModel, _ fixture: WiltedMacLibraryAccountFixture
    ) throws -> WiltedMacLibrarySyncController {
        let (_, transport) = pair()
        return try start(model, fixture, transport)
    }

    func testWithNoSignalTheCheckResolvesTheBoundOwnerAfterRelaunch() async throws {
        let directory = wiltedTemporaryDirectory("account-probe-owner")
        let (model, _) = try await launch(directory)
        let first = WiltedMacLibraryAccountFixture()
        try startProbed(model, first)
        first.signIn(recordName: ownerName)
        try await eventually("bound") { model.libraryAccountStatus == .active }
        await relaunchBoundary(model)

        // A relaunched engine rebuilt from saved state reports no sign-in at all.
        let (relaunched, _) = try await launch(directory)
        let silent = WiltedMacLibraryAccountFixture()
        silent.answerProbe(.signedIn(token: token(ownerName)))
        let controller = try startProbed(relaunched, silent)
        XCTAssertEqual(relaunched.libraryAccountStatus, .awaitingAccount)
        try await eventually("the check reopens for the same owner") { relaunched.libraryAccountStatus == .active }
        XCTAssertEqual(silent.probes, 1)
        XCTAssertEqual(silent.resets, 0, "the same owner needs no review and no transport reset")
        XCTAssertNotNil(controller.inbound?.poller)
        await relaunchBoundary(relaunched)
    }

    func testACheckThatFindsNoAccountKeepsSendingClosedWithAClearStatus() async throws {
        let (model, store) = try await launch(wiltedTemporaryDirectory("account-probe-none"))
        let fixture = WiltedMacLibraryAccountFixture()
        fixture.probeDelay = .milliseconds(5)
        fixture.answerProbe(.noAccount)
        let controller = try startProbed(model, fixture)
        try await eventually("no account reported") { model.libraryAccountStatus == .noAccount }
        XCTAssertFalse(controller.account?.gate.isOpen ?? true)
        XCTAssertNil(controller.inbound?.poller)
        let binding = try await store.libraryAccountBinding()
        XCTAssertNil(binding, "no account binds nothing")
        // A re-check would come one probe delay after the first, so four delays is a window for it.
        try await Task.sleep(for: fixture.probeDelay * 4)
        XCTAssertEqual(fixture.probes, 1, "a definite answer is not re-checked")
        XCTAssertEqual(model.libraryAccountStatus.map(String.init(describing:)), "no iCloud account")

        // A later sign-in still binds the first owner of the empty library.
        fixture.signIn(recordName: ownerName)
        try await eventually("bound after sign-in") { model.libraryAccountStatus == .active }
        await relaunchBoundary(model)
    }

    func testAnUnavailableCheckRetriesThenReportsTheAccountUnavailable() async throws {
        let (model, _) = try await launch(wiltedTemporaryDirectory("account-probe-unavailable"))
        let fixture = WiltedMacLibraryAccountFixture()
        fixture.probeDelay = .milliseconds(5)
        fixture.answerProbe(.unavailable)
        let controller = try startProbed(model, fixture)
        try await eventually("retries exhausted") { fixture.probes == 3 }
        try await eventually("unavailable reported") { model.libraryAccountStatus == .accountUnavailable }
        XCTAssertFalse(controller.account?.gate.isOpen ?? true)
        try await Task.sleep(for: fixture.probeDelay * 4)
        XCTAssertEqual(fixture.probes, 3, "the check is bounded")
        await relaunchBoundary(model)
    }

    func testASignalThatArrivesFirstWinsOverTheCheck() async throws {
        let (model, _) = try await launch(wiltedTemporaryDirectory("account-probe-signal-first"))
        let fixture = WiltedMacLibraryAccountFixture()
        fixture.probeDelay = .milliseconds(300)
        fixture.answerProbe(.noAccount)
        try startProbed(model, fixture)
        fixture.signIn(recordName: ownerName)
        try await eventually("bound by the signal") { model.libraryAccountStatus == .active }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(fixture.probes, 0, "no check runs once a signal named the account")
        XCTAssertEqual(model.libraryAccountStatus, .active)
        await relaunchBoundary(model)
    }

    func testATransportWithoutAccountSignalsIsUnmanaged() async throws {
        let (model, _) = try await launch(wiltedTemporaryDirectory("account-unmanaged"))
        let (_, transport) = pair()
        XCTAssertTrue(model.startLibrarySyncIfEnabled(environment: flagOn, transport: transport))
        XCTAssertEqual(model.libraryAccountStatus, .unmanaged)
        XCTAssertNil(model.libraryAccount)
        XCTAssertNotNil(model.librarySyncController?.inbound?.poller)
        let approved = await model.approveLibraryAccountReview()
        XCTAssertFalse(approved)
        await relaunchBoundary(model)
    }
}

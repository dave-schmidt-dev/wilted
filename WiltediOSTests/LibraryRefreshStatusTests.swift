import Foundation
import SwiftUI
import UIKit
import Vision
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

private actor RefreshPollTransport: LibraryTransport {
    let base: any LibraryTransport
    var failure = true
    private var generationDelta: UInt64 = 0
    private var heldPoll: CheckedContinuation<Void, Never>?
    private var pause = false
    private var pollArrived = false
    private var heldRecords: LibraryDeviceRecords?
    func pauseNextPoll(records: LibraryDeviceRecords) { pause = true; failure = false; heldRecords = records }
    func waitForPoll() async { while !pollArrived { await Task.yield() } }
    func invalidateAndRelease() { generationDelta &+= 1; heldPoll?.resume(); heldPoll = nil }
    init(_ base: any LibraryTransport) { self.base = base }
    func allowPoll() { failure = false }
    func operationGeneration() async -> UInt64 { await base.operationGeneration() + generationDelta }
    func verifiedOwnerToken() async -> String? { await base.verifiedOwnerToken() }
    func fetchChanges(since token: LibraryChangeToken?) async throws -> LibraryChangeBatch { try await base.fetchChanges(since: token) }
    func push(changes: [PendingLibraryChange]) async throws -> LibraryPushResult { try await base.push(changes: changes) }
    func send(intent: LibraryIntent) async throws { try await base.send(intent: intent) }
    func listIntents() async throws -> [LibraryIntent] { try await base.listIntents() }
    func publish(_ record: DevicePlaybackPosition, as channel: PlaybackChannel) async throws { try await base.publish(record, as: channel) }
    func fetchDeviceRecords() async throws -> LibraryDeviceRecords { try await base.fetchDeviceRecords() }
    func mediaOffers() async throws -> [LibraryMediaOffer] { try await base.mediaOffers() }
    func commitFetchedState(_ token: LibraryChangeToken?) async throws { try await base.commitFetchedState(token) }
    func poll(_ options: LibraryPollOptions) async throws -> LibraryPollResult {
        if failure { throw LibraryTransportError.transport("required poll failed") }
        var result = try await base.poll(options)
        if pause {
            await withCheckedContinuation { heldPoll = $0; pollArrived = true }
            result.records = heldRecords
        }
        return result
    }
}

@MainActor
final class LibraryRefreshStatusTests: XCTestCase {
    override func setUp() async throws { await HostedAccessibility.prepare() }
    private func makeModel() -> (LibraryAppModel, RefreshPollTransport) {
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let transport = RefreshPollTransport(InMemoryLibraryTransport(deviceID: "phone", server: server, verifiedOwnerToken: "owner"))
        let name = "refresh-status-\(UUID())"
        let preferences = UserDefaults(suiteName: name)!
        addTeardownBlock { preferences.removePersistentDomain(forName: name) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("refresh-state-\(UUID()).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return (LibraryAppModel(transport: transport, store: FileLibraryStore(url: url), deviceID: "phone", preferences: preferences), transport)
    }
    func testSuccessfulRoundClearsPreviousRequiredPollFailure() async {
        let (model, transport) = makeModel()
        await model.refresh()
        XCTAssertNotNil(model.errorMessage)
        await transport.allowPoll()
        await model.refresh()
        XCTAssertNil(model.errorMessage)
        XCTAssertNotNil(model.lastSynchronizedAt)
    }
    func testMissingAndPastSendTimesLeaveTheLarderQuiet() async throws {
        let (model, _) = makeModel()
        await model.loadLocalState()
        XCTAssertNil(model.syncBanner)
        let (saved, _, _, _) = try await savedModel()
        XCTAssertNil(saved.syncBanner)
        XCTAssertTrue(saved.publicationSummary.contains("Mac last sent library changes"))
    }
    func testFutureSendTimeWarnsUntilAHigherPriorityProblemOccurs() async throws {
        let (model, _, _, _) = try await savedModel(publishedAt: Date().addingTimeInterval(3600))
        XCTAssertEqual(model.syncBanner, .problem(WiltedPublicationAge.futureSendTime))
        await model.refresh()
        let error = try XCTUnwrap(model.errorMessage)
        XCTAssertEqual(model.syncBanner, .problem(error))
    }
    private func savedModel(failFetch: Bool = false, replacement: Bool = false,
                            publishedAt: Date = Date(timeIntervalSince1970: 2000)) async throws -> (LibraryAppModel, RefreshPollTransport, [ItemID], URL) {
        let entryID = try ItemID(rawValue: "saved")
        let entry = try LibraryEntry(id: entryID, kind: .podcastEpisode, sourceID: ItemID(rawValue: "show"), title: "Saved episode", summary: "", publishedAt: Date(timeIntervalSince1970: 1000))
        let publication = try LibraryPublication(id: "author", publishedAt: publishedAt, writerDeviceID: "mac")
        let batch = LibraryChangeBatch(generationID: "saved", changes: [
            .init(version: 1, change: .entry(entry)), .init(version: 1, change: .slot(try QueueSlot(entryID: entryID, sortKey: 0)))], token: .init(rawValue: "saved-cursor"), provenance: .init(ownerToken: "owner", operationGeneration: 0, isFullBootstrap: true), observedPublication: publication)
        let offer = try PreparedMediaFixture.certified(LibraryMediaOffer(entryID: entryID, revisionID: RevisionID(rawValue: "revision"), contentHash: PreparedMediaFixture.hash(Data(repeating: 7, count: 10)), byteCount: 10, mediaType: "audio/mpeg", state: .available))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("refresh-saved-\(UUID()).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let preferences = UserDefaults(suiteName: "refresh-saved-\(UUID())")!
        let store = FileLibraryStore(url: url)
        let seed = LibraryAppModel(transport: OwnerCacheTransport(batch: batch, offers: [offer]), store: store, deviceID: "phone", preferences: preferences)
        await seed.refresh()
        XCTAssertEqual(seed.visibleRows.map(\.id), [entryID])
        let replacementID = try ItemID(rawValue: "replacement")
        let replacementEntry = try LibraryEntry(id: replacementID, kind: .podcastEpisode, sourceID: ItemID(rawValue: "show"), title: "New authoritative episode", summary: "", publishedAt: Date(timeIntervalSince1970: 3000))
        let next = replacement ? LibraryChangeBatch(generationID: "new-body", changes: [
            .init(version: 2, change: .entry(replacementEntry)), .init(version: 2, change: .slot(try QueueSlot(entryID: replacementID, sortKey: 0)))], token: .init(rawValue: "new-cursor"), provenance: .init(ownerToken: "owner", operationGeneration: 0, isFullBootstrap: true), observedPublication: publication) : batch
        let nextOffer = replacement ? try PreparedMediaFixture.certified(LibraryMediaOffer(entryID: replacementID, revisionID: RevisionID(rawValue: "new-revision"), contentHash: PreparedMediaFixture.hash(Data(repeating: 7, count: 10)), byteCount: 10, mediaType: "audio/mpeg", state: .available)) : offer
        let transport = RefreshPollTransport(OwnerCacheTransport(batch: next, failFetch: failFetch, offers: [nextOffer]))
        let model = LibraryAppModel(transport: transport, store: FileLibraryStore(url: url), deviceID: "phone", preferences: preferences)
        await model.loadLocalState()
        return (model, transport, [entryID], url)
    }
    /// Also holds `testRequiredPollFailureIsVisibleAfterSuccessfulStateFetch`, the same failure on a model with an empty store.
    func testFailedRequiredPollRetainsActualSavedUndownloadedRowsAndAuthorDate() async throws {
        let (empty, _) = makeModel()
        await empty.refresh()
        XCTAssertTrue(empty.errorMessage?.contains("required poll failed") == true, "empty store: the failure is visible after a successful state fetch")
        XCTAssertNil(empty.lastSynchronizedAt, "empty store: a partial round is not a successful required phone read")

        let (model, _, ids, _) = try await savedModel()
        let author = model.lastObservedPublication
        await model.refresh()
        XCTAssertEqual(model.visibleRows.map(\.id), ids, "saved rows")
        XCTAssertEqual(model.lastObservedPublication, author, "saved rows: the observed author date is kept")
        XCTAssertTrue(model.preparedIDs.onPhone.isEmpty, "saved rows")
        XCTAssertTrue(model.errorMessage?.contains("required poll failed") == true, "saved rows")
        XCTAssertNil(model.lastSynchronizedAt, "saved rows")
    }
    func testOfferOnlyFailureRemainsVisibleWithSavedRowsAndClearsAfterWholeSuccess() async throws {
        let (model, transport, ids, _) = try await savedModel()
        await model.refresh(.init(readsState: false, readsOffers: true, showsProgress: false))
        XCTAssertEqual(model.visibleRows.map(\.id), ids)
        XCTAssertNotNil(model.errorMessage)
        await transport.allowPoll()
        await model.refresh()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.visibleRows.map(\.id), ids)
    }
    /// Checks the warm model, then a cold relaunch over the same store (was `testRelaunchAfterChangedAuthorBodyAndPollFailureKeepsSavedDisplay`).
    func testChangedAuthorBodyThenPollFailureKeepsStaleDisplayWithoutPlaybackAuthority() async throws {
        let (model, transport, ids, url) = try await savedModel(replacement: true)
        await model.refresh()
        XCTAssertEqual(model.queued.map(\.id), [try ItemID(rawValue: "replacement")], "warm model")
        XCTAssertEqual(model.visibleRows.map(\.id), ids, "warm model: Failed required round must retain last completed display")
        XCTAssertFalse(model.playOrderRows.contains { ids.contains($0.id) }, "warm model")

        let cold = LibraryAppModel(transport: transport, store: FileLibraryStore(url: url), deviceID: "phone",
            preferences: UserDefaults(suiteName: "refresh-reopen-\(UUID())")!)
        await cold.loadLocalState()
        XCTAssertEqual(cold.queued.map(\.id), [try ItemID(rawValue: "replacement")], "cold relaunch")
        XCTAssertEqual(cold.visibleRows.map(\.id), ids, "cold relaunch: Completed saved display must survive process relaunch")
        XCTAssertFalse(cold.playOrderRows.contains { ids.contains($0.id) }, "cold relaunch")
    }
    func testSuccessfulWholeRoundPromotesNewDisplayAndColdReopen() async throws {
        let (model, transport, oldIDs, url) = try await savedModel(replacement: true)
        await model.refresh(); XCTAssertEqual(model.visibleRows.map(\.id), oldIDs)
        await transport.allowPoll(); await model.refresh()
        let newID = try ItemID(rawValue: "replacement")
        XCTAssertEqual(model.visibleRows.map(\.id), [newID])
        let state = await FileLibraryStore(url: url).state(); XCTAssertFalse(state.displayRefreshPending)
        let cold = LibraryAppModel(transport: transport, store: FileLibraryStore(url: url), deviceID: "phone", preferences: UserDefaults(suiteName: "refresh-success-\(UUID())")!)
        await cold.loadLocalState(); XCTAssertEqual(cold.visibleRows.map(\.id), [newID])
    }
    func testOfferOnlySuccessDoesNotCreatePendingWholeRound() async throws {
        let (model, transport, ids, url) = try await savedModel()
        await transport.allowPoll(); await model.refresh()
        await model.refresh(.init(readsState: false, readsOffers: true, showsProgress: false))
        let state = await FileLibraryStore(url: url).state()
        XCTAssertFalse(state.displayRefreshPending)
        XCTAssertEqual(model.visibleRows.map(\.id), ids)
    }
    func testOfferOnlySuccessCannotPromoteAfterFailedStateRound() async throws {
        let (model, transport, ids, url) = try await savedModel(replacement: true)
        await model.refresh(); await transport.allowPoll()
        await model.refresh(.init(readsState: false, readsOffers: true, showsProgress: false))
        let state = await FileLibraryStore(url: url).state()
        XCTAssertTrue(state.displayRefreshPending)
        XCTAssertEqual(model.visibleRows.map(\.id), ids)
        XCTAssertNotNil(model.errorMessage)
    }
    /// WL-21: every sync round retains the last completed display while it runs. An episode whose
    /// audio is on the phone but that no current offer lists must stay listed through the round:
    /// dropping it emptied the Larder for the round and swallowed a Play tap landing in that window.
    func testRoundInProgressKeepsEpisodesWhoseAudioIsOnThePhoneListed() async throws {
        let entryID = try ItemID(rawValue: "on-phone")
        let entry = try LibraryEntry(id: entryID, kind: .podcastEpisode, sourceID: ItemID(rawValue: "show"), title: "On the phone", summary: "", publishedAt: Date(timeIntervalSince1970: 1000))
        let batch = LibraryChangeBatch(generationID: "on-phone", changes: [
            .init(version: 1, change: .entry(entry)), .init(version: 1, change: .slot(try QueueSlot(entryID: entryID, sortKey: 0)))], token: .init(rawValue: "on-phone-cursor"), provenance: .init(ownerToken: "owner", operationGeneration: 0, isFullBootstrap: true))
        let transport = RefreshPollTransport(OwnerCacheTransport(batch: batch, offers: []))
        await transport.allowPoll()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("refresh-on-phone-\(UUID()).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let model = LibraryAppModel(transport: transport, store: FileLibraryStore(url: url), deviceID: "phone",
            preferences: UserDefaults(suiteName: "refresh-on-phone-\(UUID())")!)
        await model.refresh()
        XCTAssertNil(model.errorMessage)
        model.media[entryID] = .onPhone
        XCTAssertEqual(model.visibleRows.map(\.id), [entryID], "audio on the phone is listed between rounds")

        await transport.pauseNextPoll(records: LibraryDeviceRecords())
        let round = Task { await model.refresh() }
        await transport.waitForPoll()
        XCTAssertTrue(model.hasPendingRefresh)
        XCTAssertNotNil(model.completedDisplayRows, "the round retains the last completed display")
        XCTAssertEqual(model.visibleRows.map(\.id), [entryID], "a round in progress must not drop audio on the phone")
        await transport.invalidateAndRelease()
        await round.value
    }
    /// A saved display shows `joiner` on its own; the current mirror folds it into a group that `representative`
    /// stands for. Returns a model whose round failed after reading that mirror, so the saved display is kept,
    /// with `joiner`'s audio on the phone.
    private func regroupedDuringRound(joinerOfferedInSavedDisplay: Bool) async throws -> (LibraryAppModel, joiner: ItemID, representative: ItemID) {
        let joiner = try ItemID(rawValue: "joiner"), representative = try ItemID(rawValue: "representative")
        let show = try ItemID(rawValue: "show")
        func entry(_ id: ItemID, _ association: LibraryEpisodeAssociation?) throws -> LibraryEntry {
            try LibraryEntry(id: id, kind: .podcastEpisode, sourceID: show, title: id.rawValue, summary: "",
                publishedAt: Date(timeIntervalSince1970: 1000), episodeAssociation: association)
        }
        let slot = VersionedLibraryChange(version: 1, change: .slot(try QueueSlot(entryID: joiner, sortKey: 0)))
        let standalone = LibraryChangeBatch(generationID: "standalone", changes: [.init(version: 1, change: .entry(try entry(joiner, nil))), slot],
            token: .init(rawValue: "standalone-cursor"), provenance: .init(ownerToken: "owner", operationGeneration: 0, isFullBootstrap: true))
        let group = LibraryEpisodeAssociation(groupID: UUID(), representativeID: representative,
            memberIDs: [joiner, representative], associationVersion: 1, isTerminal: false)
        let grouped = LibraryChangeBatch(generationID: "grouped", changes: [
            .init(version: 2, change: .entry(try entry(joiner, group))), .init(version: 2, change: .entry(try entry(representative, group))), slot],
            token: .init(rawValue: "grouped-cursor"), provenance: .init(ownerToken: "owner", operationGeneration: 0, isFullBootstrap: true))
        let offers = joinerOfferedInSavedDisplay ? [try PreparedMediaFixture.certified(LibraryMediaOffer(entryID: joiner,
            revisionID: RevisionID(rawValue: "revision"), contentHash: PreparedMediaFixture.hash(Data(repeating: 7, count: 10)),
            byteCount: 10, mediaType: "audio/mpeg", state: .available))] : []
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("refresh-regrouped-\(UUID()).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let seed = LibraryAppModel(transport: OwnerCacheTransport(batch: standalone, offers: offers), store: FileLibraryStore(url: url),
            deviceID: "phone", preferences: UserDefaults(suiteName: "refresh-regrouped-seed-\(UUID())")!)
        await seed.refresh()
        XCTAssertNil(seed.errorMessage)
        let model = LibraryAppModel(transport: RefreshPollTransport(OwnerCacheTransport(batch: grouped, offers: [])),
            store: FileLibraryStore(url: url), deviceID: "phone", preferences: UserDefaults(suiteName: "refresh-regrouped-\(UUID())")!)
        await model.loadLocalState()
        await model.refresh()
        XCTAssertNotNil(model.completedDisplayRows, "the failed round keeps the saved display")
        XCTAssertEqual(model.logicalQueued.map(\.id), [representative], "the current mirror folds joiner into the group")
        model.media[joiner] = .onPhone
        return (model, joiner, representative)
    }

    /// WL-21 round 2: on-phone audio is matched in the current mirror's grouping. An episode that joined a
    /// group since the saved display stays listed, as its group's row.
    /// Also holds `testSavedDisplayRowIsNotRepeatedByItsNewGroupsRow`: when the saved display already lists the
    /// episode on its own, its new group's row is not added beside it.
    func testRoundInProgressKeepsOnPhoneEpisodeThatJoinedAGroupSinceTheSavedDisplay() async throws {
        for offeredInSavedDisplay in [false, true] {
            let (model, joiner, representative) = try await regroupedDuringRound(joinerOfferedInSavedDisplay: offeredInSavedDisplay)
            if offeredInSavedDisplay {
                XCTAssertEqual(model.visibleRows.map(\.id), [joiner], "offered in the saved display: its new group's row is not repeated")
            } else {
                XCTAssertEqual(model.visibleRows.map(\.id), [representative], "not offered in the saved display: it stays as its group's row")
            }
        }
    }

    func testCompletedDisplayWriteFailureKeepsPriorDisplayAndCurrentAuthorBody() async throws {
        let (_, transport, ids, url) = try await savedModel(replacement: true)
        let store = FileLibraryStore(url: url, writeData: { data, path in
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let entries = object?["entries"] as? [[String: Any]]
            if object?["displayRefreshPending"] as? Bool == false, entries?.contains(where: { String(describing: $0["id"] ?? "").contains("replacement") }) == true {
                throw CocoaError(.fileWriteNoPermission)
            }
            try data.write(to: path, options: .atomic)
        })
        let model = LibraryAppModel(transport: transport, store: store, deviceID: "phone", preferences: UserDefaults(suiteName: "refresh-writefail-\(UUID())")!)
        await model.loadLocalState(); await transport.allowPoll(); await model.refresh()
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(model.visibleRows.map(\.id), ids)
        XCTAssertEqual(model.queued.map(\.id), [try ItemID(rawValue: "replacement")])
        let cold = LibraryAppModel(transport: transport, store: FileLibraryStore(url: url), deviceID: "phone", preferences: UserDefaults(suiteName: "refresh-writefail-cold-\(UUID())")!)
        await cold.loadLocalState(); XCTAssertEqual(cold.visibleRows.map(\.id), ids)
        XCTAssertFalse(cold.playOrderRows.contains { ids.contains($0.id) })
    }
    func testLatePollFromOldGenerationCannotReplaceCheckpointsOrSavedRows() async throws {
        let (model, transport, ids, _) = try await savedModel()
        let record = try DevicePlaybackPosition(deviceID: "prior-owner-mac", entryID: ids[0], revision: RevisionID(rawValue: "revision"), positionSeconds: 20, isPlaying: false, epoch: 1)
        await transport.pauseNextPoll(records: LibraryDeviceRecords(progress: [ObservedPlayback(record: record, serverModifiedAt: Date(timeIntervalSince1970: 5000))]))
        let refresh = Task { await model.refresh() }
        await transport.waitForPoll(); await transport.invalidateAndRelease(); await refresh.value
        XCTAssertTrue(model.checkpoints.isEmpty)
        XCTAssertNil(model.lastSynchronizedAt)
        XCTAssertEqual(model.visibleRows.map(\.id), ids)
    }
    func testDamagedOptionalCompletedDisplayCannotEraseValidAuthoritativeBody() async throws {
        let (model, _, _, url) = try await savedModel(replacement: true)
        await model.refresh()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        object["completedDisplay"] = ["entries": "damaged"]
        try JSONSerialization.data(withJSONObject: object).write(to: url, options: .atomic)
        let state = await FileLibraryStore(url: url).state()
        XCTAssertEqual(state.content.queue.map(\.entryID), [try ItemID(rawValue: "replacement")])
        XCTAssertNil(state.completedDisplay)
        XCTAssertEqual(state.ownerToken, "owner")
    }
    /// Opening the review changes nothing; only the confirming button runs the action, and Keep held runs none.
    /// Covers the phone's Keep held and the phone's and Mac's confirm (was two tests with fixed sleeps).
    func testNativeReviewWaitsForConfirmationAndKeepHeldDoesNothing() async throws {
        let cases: [(label: String, role: WiltedAccountRecoveryNotice.Role, confirms: Bool)] = [
            ("phone, Keep held", .phone, false), ("phone, Replace saved library", .phone, true), ("Mac, Send this library", .mac, true)
        ]
        for (label, role, confirms) in cases {
            var actions = 0
            let host = HostedView(WiltedAccountRecoveryNotice(role: role) { actions += 1 })
            XCTAssertTrue(try XCTUnwrap(host.element(WiltedScreenCopy.useCurrentAccountIdentifier), label).activate(), label)
            let title = role == .phone ? "Replace saved library" : "Send this library"
            func control() -> HostedElement? {
                host.elements().first {
                    confirms ? ($0.identifier == "wilted-account-confirm" || $0.label == title)
                        : ($0.identifier == "wilted-account-keep-held" || $0.label == "Keep held")
                }
            }
            let appeared = await waitOnClock { host.settle(0.05); return control() != nil }
            XCTAssertTrue(appeared, "\(label): the native alert appears")
            XCTAssertEqual(actions, 0, "\(label): Opening review must not reset owner, delete cache or fetch")
            try activateNativeAlertControl(try XCTUnwrap(control(), label), in: host.window)
            if confirms {
                _ = await waitOnClock { host.settle(0.05); return actions > 0 }
                XCTAssertEqual(actions, 1, "\(label): the confirmed action runs once")
            } else {
                _ = await waitOnClock(timeout: .seconds(1)) { host.settle(0.05); return control() == nil }
                XCTAssertEqual(actions, 0, "\(label): nothing runs")
            }
        }
    }
    func testActualSavedPhoneStatusAndRowsRenderAt390InLightAndDark() async throws {
        for context in ["cold", "unknown", "failed", "held"] {
            var (model, transport, ids, url) = try await savedModel()
            if context == "unknown" { model = makeModel().0; await model.loadLocalState(); ids = [] }
            if context == "failed" { await model.refresh() }
            if context == "held" {
                let heldStore = FileLibraryStore(url: url); try await heldStore.quarantine()
                model = LibraryAppModel(transport: transport, store: heldStore, deviceID: "phone", preferences: UserDefaults(suiteName: "refresh-held-render-\(UUID())")!)
                await model.loadLocalState()
            }
            for scheme in [ColorScheme.light, .dark] {
                let host = HostedView(NavigationStack { LibraryListView(model: model, playingID: nil) }, dark: scheme == .dark)
                host.settle()
                let image = UIGraphicsImageRenderer(size: host.window.bounds.size).image { context in
                    host.window.layer.render(in: context.cgContext)
                }
                let attachment = XCTAttachment(image: image); attachment.name = "publication-phone-\(context)-\(scheme == .dark ? "dark" : "light")"
                attachment.lifetime = .keepAlways; add(attachment)
                let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate
                try VNImageRequestHandler(cgImage: try XCTUnwrap(image.cgImage)).perform([request])
                let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ").lowercased()
                XCTAssertFalse(text.contains("mac publication unknown") || text.contains("mac last sent library changes"), text)
                XCTAssertNil(host.element("wilted-author-publication"))
                switch context {
                case "failed":
                    XCTAssertNotNil(host.element("wilted-library-error"))
                    XCTAssertTrue(text.contains("required poll failed"), text)
                case "held":
                    XCTAssertNotNil(host.element(WiltedScreenCopy.useCurrentAccountIdentifier))
                    XCTAssertTrue(text.contains("account review"), text)
                default:
                    XCTAssertNil(model.syncBanner)
                }
                XCTAssertEqual(model.visibleRows.map(\.id), ids)
            }
        }
    }
    /// UIKit alert accessibility elements do not implement accessibilityActivate on this simulator.
    /// Dispatch only through a public UIControl backing the actual native button, without HID.
    private func activateNativeAlertControl(_ element: HostedElement, in window: UIWindow) throws {
        if element.activate() { return }
        let center = CGPoint(x: element.frame.midX, y: element.frame.midY)
        var view = window.hitTest(window.convert(center, from: nil), with: nil)
        while let candidate = view {
            if let control = candidate as? UIControl {
                control.sendActions(for: .touchUpInside); return
            }
            view = candidate.superview
        }
        throw XCTSkip("Native UIAlert action has no public headless UIControl activation seam; existing accessibilityActivate returned false")
    }
    func testRecoveryStoreSwapRejectsLateStartingDisplayAndReviewHold() async throws {
        let (_, transport, ids, url) = try await savedModel(failFetch: true)
        let old = StartingMetadataReadStore(base: FileLibraryStore(url: url))
        let nextURL = FileManager.default.temporaryDirectory.appendingPathComponent("refresh-next-\(UUID()).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: nextURL) }
        let next = FileLibraryStore(url: nextURL)
        let recovery = LibraryAccountRecovery(quarantineEvents: AsyncStream { $0.finish() }) { next }
        let model = LibraryAppModel(transport: transport, store: old, deviceID: "phone", recovery: recovery,
                                   preferences: UserDefaults(suiteName: "refresh-swap-\(UUID())")!)
        await model.loadLocalState(); XCTAssertEqual(model.visibleRows.map(\.id), ids)
        let refresh = Task { await model.refresh() }
        await old.waitForRead()
        let recover = Task { await model.recoverFromAccountChange() }
        while !model.visibleRows.isEmpty { await Task.yield() }
        XCTAssertFalse(model.accountQuarantined)
        await old.release(); await refresh.value; await recover.value
        XCTAssertTrue(model.visibleRows.isEmpty, "Old completed rows returned after the actual recovery store swap")
        XCTAssertFalse(model.accountQuarantined, "The old store's held read restored account quarantine")
        let fresh = await next.state()
        XCTAssertTrue(fresh.content.entries.isEmpty); XCTAssertFalse(fresh.reviewHold)
        XCTAssertNil(fresh.completedDisplay)
    }
    func testPhoneReviewExplainsReplacementAndUnavailableName() {
        let text = WiltedScreenCopy.useCurrentAccountDetail.lowercased()
        XCTAssertTrue(text.contains("replace"), text)
        XCTAssertTrue(text.contains("name unavailable"), text)
        XCTAssertTrue(text.contains("download"), text)
    }
}

/// Fault injection on an actual FileLibraryStore actor read, after the caller's first guard.
private actor StartingMetadataReadStore: LibraryStore {
    let base: FileLibraryStore
    private var armed = false
    private var reads = 0
    private var held = false
    private var waiter: CheckedContinuation<Void, Never>?
    init(base: FileLibraryStore) { self.base = base }
    func waitForRead() async { while !held { await Task.yield() } }
    func release() { waiter?.resume(); waiter = nil }
    func state() async -> LibraryStoreState {
        if armed {
            reads += 1
            if reads == 2 {
                try? await base.quarantine()
                let captured = await base.state()
                held = true
                await withCheckedContinuation { waiter = $0 }
                return captured
            }
        }
        return await base.state()
    }
    func fetchCursor() async -> LibraryChangeToken? { await base.fetchCursor() }
    func beginDisplayRefresh(transport: any LibraryTransport, expectedGeneration: UInt64) async throws {
        try await base.beginDisplayRefresh(transport: transport, expectedGeneration: expectedGeneration)
        armed = true; reads = 0
    }
    func completeDisplayRefresh(transport: any LibraryTransport, expectedGeneration: UInt64, expectedRevision: UInt64) async throws {
        try await base.completeDisplayRefresh(transport: transport, expectedGeneration: expectedGeneration, expectedRevision: expectedRevision)
    }
    func commit(_ staged: StagedLibraryBatch) async throws { try await base.commit(staged) }
    func commit(_ staged: StagedLibraryBatch, transport: any LibraryTransport, expectedGeneration: UInt64) async throws {
        try await base.commit(staged, transport: transport, expectedGeneration: expectedGeneration)
    }
    func enqueue(_ change: LibraryChange) async throws { try await base.enqueue(change) }
    func acknowledge(_ result: LibraryPushResult, sent: [PendingLibraryChange]) async throws { try await base.acknowledge(result, sent: sent) }
    func resolveConflict(_ key: LibraryRecordKey, keepLocal: Bool) async throws { try await base.resolveConflict(key, keepLocal: keepLocal) }
}

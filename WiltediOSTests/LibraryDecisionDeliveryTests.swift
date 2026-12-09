import Foundation
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

/// Every batch the phone sent, and the ids the Mac is scripted to refuse.
final class DeliveryLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [[String]] = []
    private var refused: Set<String> = []

    var batches: [[String]] { lock.withLock { sent } }
    func record(_ ids: [String]) { lock.withLock { sent.append(ids) } }
    func refuse(_ ids: Set<String>) { lock.withLock { refused = ids } }
    func isRefused(_ id: String) -> Bool { lock.withLock { refused.contains(id) } }
}

/// The scripted outbox transport with a batch write: records each `send(intents:)` and reports each
/// intent on its own, so one can fail while the rest are accepted.
struct DeliveryScriptedTransport: LibraryTransport {
    let base: OutboxScriptedTransport
    let ledger: DeliveryLedger

    func send(intent: LibraryIntent) async throws { try await base.send(intent: intent) }

    func send(intents: [LibraryIntent]) async throws -> [String: Result<Void, Error>] {
        ledger.record(intents.map(\.id))
        var results: [String: Result<Void, Error>] = [:]
        for intent in intents {
            if ledger.isRefused(intent.id) {
                results[intent.id] = .failure(LibraryTransportError.transport("refused"))
                continue
            }
            do { try await base.send(intent: intent); results[intent.id] = .success(()) } catch { results[intent.id] = .failure(error) }
        }
        return results
    }

    func verifiedOwnerToken() async -> String? { await base.verifiedOwnerToken() }
    func operationGeneration() async -> UInt64 { await base.operationGeneration() }
    func fetchChanges(since token: LibraryChangeToken?) async throws -> LibraryChangeBatch { try await base.fetchChanges(since: token) }
    func push(changes: [PendingLibraryChange]) async throws -> LibraryPushResult { try await base.push(changes: changes) }
    func listIntents() async throws -> [LibraryIntent] { try await base.listIntents() }
    func publishIntentOutcome(_ outcome: IntentOutcome) async throws { try await base.publishIntentOutcome(outcome) }
    func intentOutcomes() async throws -> [IntentOutcome] { try await base.intentOutcomes() }
    func publish(_ record: DevicePlaybackPosition, as channel: PlaybackChannel) async throws { try await base.publish(record, as: channel) }
    func fetchDeviceRecords() async throws -> LibraryDeviceRecords { try await base.fetchDeviceRecords() }
    func publishMedia(offer: LibraryMediaOffer, fileURL: URL) async throws { try await base.publishMedia(offer: offer, fileURL: fileURL) }
    func mediaOffers() async throws -> [LibraryMediaOffer] { try await base.mediaOffers() }
    func fetchMedia(_ offer: LibraryMediaOffer, progress: @escaping MediaProgressHandler) async throws -> URL {
        try await base.fetchMedia(offer, progress: progress)
    }
    func removeMedia(entryID: ItemID) async throws { try await base.removeMedia(entryID: entryID) }
    func publishStats(_ stats: LibraryStats) async throws { try await base.publishStats(stats) }
    func readStats() async throws -> LibraryStats? { try await base.readStats() }
    func publishTranscript(_ transcript: LibraryTranscript) async throws { try await base.publishTranscript(transcript) }
    func transcript(entryID: ItemID, revisionID: RevisionID) async throws -> LibraryTranscript? {
        try await base.transcript(entryID: entryID, revisionID: revisionID)
    }
    func removeTranscript(entryID: ItemID) async throws { try await base.removeTranscript(entryID: entryID) }
    func commitFetchedState(_ token: LibraryChangeToken?) async throws { try await base.commitFetchedState(token) }
    func commitSentState(_ token: LibraryChangeToken?) async throws { try await base.commitSentState(token) }
}

/// One writer per decision, saved before it is sent, and one batch per round.
@MainActor
final class LibraryDecisionDeliveryTests: XCTestCase {
    private let server = InMemoryLibraryServer(writerDeviceID: "mac")
    private lazy var mac = InMemoryLibraryTransport(deviceID: "mac", server: server, verifiedOwnerToken: "fixture-owner")
    private let clock = DecisionClock()
    private var versions: [LibraryRecordKey: UInt64] = [:]
    private var localSeq: UInt64 = 0
    private var scratch: URL!
    private var outboxURL: URL { scratch.appendingPathComponent("pending-intents.json") }
    private var mirrorURL: URL { scratch.appendingPathComponent("library-state.json") }
    private let suite = "library-decision-delivery-tests"

    override func setUp() async throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("library-delivery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        UserDefaults(suiteName: suite)!.removePersistentDomain(forName: suite)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: scratch)
        UserDefaults(suiteName: suite)!.removePersistentDomain(forName: suite)
    }

    // MARK: fixtures

    private struct Launch {
        let model: LibraryAppModel
        let script: OutboxSendScript
        let ledger: DeliveryLedger
        let counts: CountingLibraryTransport
    }

    private func id(_ raw: String) -> ItemID { try! ItemID(rawValue: raw) }

    /// Larder: a, b, c in that order, all unfinished podcast episodes.
    private func seed() async throws {
        func entry(_ raw: String) throws -> LibraryEntry {
            try LibraryEntry(id: id(raw), kind: .podcastEpisode, sourceID: id("show"), title: "Title \(raw)", summary: "",
                             publishedAt: Date(timeIntervalSince1970: 1_600_000_000), durationSeconds: 600)
        }
        let changes: [LibraryChange] = [
            .source(LibrarySource(id: id("show"), kind: .podcastFeed, title: "The Show")),
            .entry(try entry("a")), .entry(try entry("b")), .entry(try entry("c")),
            .slot(try QueueSlot(entryID: id("a"), sortKey: 0)),
            .slot(try QueueSlot(entryID: id("b"), sortKey: 1)),
            .slot(try QueueSlot(entryID: id("c"), sortKey: 2)),
        ]
        let pending = changes.map { change -> PendingLibraryChange in
            localSeq += 1
            return PendingLibraryChange(localSeq: localSeq, change: change, baseVersion: versions[change.key] ?? 0)
        }
        let result = try await mac.push(changes: pending)
        for ack in result.acknowledged { versions[ack.key] = ack.version }
    }

    /// One launch of the app: a new model over the same mirror and outbox.
    private func launch(_ mode: OutboxSendScript.Mode, outbox: URL? = nil) -> Launch {
        let script = OutboxSendScript(mode)
        let ledger = DeliveryLedger()
        let counts = CountingLibraryTransport(DeliveryScriptedTransport(
            base: OutboxScriptedTransport(
                base: InMemoryLibraryTransport(deviceID: "phone", server: server, verifiedOwnerToken: "fixture-owner"),
                script: script),
            ledger: ledger))
        let clock = clock
        let model = LibraryAppModel(
            transport: counts, store: FileLibraryStore(url: mirrorURL), deviceID: "phone",
            decisionTiming: LibraryDecisionTiming(confirmationTimeout: 60),
            preferences: UserDefaults(suiteName: suite)!, outboxURL: outbox ?? outboxURL,
            now: { clock.now }, timeZone: TimeZone(identifier: "UTC")!)
        return Launch(model: model, script: script, ledger: ledger, counts: counts)
    }

    private func savedIDs() -> [String] {
        guard case let .saved(saved) = LibraryIntentOutbox(url: outboxURL).load() else { return [] }
        return saved.intentIDs.sorted()
    }

    /// Three decisions made while the Mac is unreachable, so all are saved and unsent.
    private func leaveThreeUnsent() async throws -> [String] {
        let first = launch(.fail)
        await first.model.refresh()
        for raw in ["a", "b", "c"] { await first.model.decide(.removeFromLarder, entryID: id(raw)) }
        let ids = first.model.decisions.map(\.id)
        XCTAssertEqual(ids.count, 3)
        XCTAssertTrue(first.model.decisions.allSatisfy { !$0.isSent })
        XCTAssertEqual(savedIDs(), ids.sorted())
        return ids
    }

    // MARK: one writer

    func testARoundDuringATapsSendDoesNotSendTheSameIntentAgain() async throws {
        try await seed()
        let run = launch(.deliver)
        await run.model.refresh()
        run.script.mode = .hold

        run.model.performDecision(.removeFromLarder, entryID: id("b"))
        let sending = await waitOnClock { run.script.attempts.count == 1 }
        XCTAssertTrue(sending, "the tap's send started")
        let pending = try XCTUnwrap(run.model.decisions.first)
        XCTAssertTrue(pending.isSending)

        await run.model.resolveDecisions(outcomes: [])
        XCTAssertEqual(run.script.attempts, [pending.id], "the round leaves a decision another writer holds")
        XCTAssertEqual(run.counts.snapshot["send(intents)"], 1)
        XCTAssertEqual(run.counts.snapshot["send(intent)"], 0)

        run.script.release()
        let accepted = await waitOnClock { run.model.decisions.first?.isSent == true }
        XCTAssertTrue(accepted)
        XCTAssertEqual(run.script.attempts, [pending.id], "sent once in all")
        XCTAssertEqual(run.model.decisions.first?.isSending, false)
        XCTAssertEqual(savedIDs(), [])
    }

    // MARK: one batch per round

    func testThreeUnsentDecisionsAfterARelaunchGoOutInOneBatchWithTheirOwnIDs() async throws {
        try await seed()
        let ids = try await leaveThreeUnsent()

        let second = launch(.deliver)
        await second.model.loadLocalState()
        await second.model.refresh()
        XCTAssertEqual(second.counts.snapshot["send(intents)"], 1)
        XCTAssertEqual(second.ledger.batches, [ids], "one call, with the ids the decisions were made with")
        XCTAssertEqual(savedIDs(), [])
    }

    func testABatchWithOneFailedRecordKeepsOnlyThatOneUnsentForTheNextRound() async throws {
        try await seed()
        let ids = try await leaveThreeUnsent()
        let failing = ids[1]

        let second = launch(.deliver)
        second.ledger.refuse([failing])
        await second.model.loadLocalState()
        await second.model.refresh()
        XCTAssertEqual(second.ledger.batches.first, ids)
        XCTAssertEqual(savedIDs(), [failing], "the other two left the outbox")
        let held = try XCTUnwrap(second.model.decisions.first { $0.id == failing })
        XCTAssertFalse(held.isSent)
        XCTAssertFalse(held.isSending, "the claim is released so the next round can send it")

        second.ledger.refuse([])
        await second.model.resolveDecisions(outcomes: [])
        XCTAssertEqual(second.ledger.batches.last, [failing], "the next round sends only the failed one")
        XCTAssertEqual(savedIDs(), [])
    }

    // MARK: gates

    func testAnUnsupportedNewEpisodeDecisionStaysUnsentWhileAKeepInTheSameRoundSends() async throws {
        try await seed()
        try await mac.publishStats(LibraryStats(supportedIntentActions: []))
        await launch(.deliver).model.refresh()  // binds the mirror to the library's owner, as an earlier run would
        let keep = try LibraryIntent.keep(entryID: id("b"), deviceID: "phone", createdAt: clock.now)
        let newEpisode = try LibraryIntent.decideNewEpisode(
            entryID: id("c"), decision: .keep, deviceID: "phone", createdAt: clock.now)
        func saved(_ intent: LibraryIntent) -> LibraryIntentOutbox.Decision {
            LibraryIntentOutbox.Decision(
                intent: intent, baseline: EntryPlacement(removal: .none, isQueued: true, predecessor: id("a")),
                isSilent: false, retiresEpisode: true, supersededByRestore: false)
        }
        try LibraryIntentOutbox(url: outboxURL).save(
            .init(ownerToken: "fixture-owner", decisions: [saved(newEpisode), saved(keep)]))

        let run = launch(.deliver)
        await run.model.loadLocalState()
        await run.model.refresh()
        XCTAssertEqual(run.ledger.batches, [[keep.id]], "only the sendable one went out")
        XCTAssertTrue(savedIDs().contains(newEpisode.id), "the unsupported one stays saved and unsent")
        let held = try XCTUnwrap(run.model.decisions.first { $0.id == newEpisode.id })
        XCTAssertFalse(held.isSent)
        XCTAssertFalse(held.isSending)
    }

    func testADecisionWhoseOutboxWriteFailedIsNeverSentAndIsRetriedByTheNextRound() async throws {
        try await seed()
        let blocker = scratch.appendingPathComponent("blocker")
        try Data("not a folder".utf8).write(to: blocker)
        let unwritable = blocker.appendingPathComponent("pending-intents.json")
        let run = launch(.deliver, outbox: unwritable)
        await run.model.refresh()

        await run.model.decide(.removeFromLarder, entryID: id("b"))
        let pending = try XCTUnwrap(run.model.decisions.first)
        XCTAssertEqual(run.counts.snapshot["send(intents)"], 0)
        XCTAssertEqual(run.counts.snapshot["send(intent)"], 0)
        XCTAssertTrue(run.script.attempts.isEmpty)
        XCTAssertFalse(pending.isSent)
        XCTAssertFalse(pending.isSending)
        XCTAssertEqual(run.model.decisionStatus(for: id("b")), .failed(LibraryAppModel.decisionNotSavedText))

        await run.model.resolveDecisions(outcomes: [])
        XCTAssertEqual(run.counts.snapshot["send(intents)"], 0, "still not saved, still not sent")
    }

    func testAnUnreadableExistingOutboxBlocksTheSendUntilItIsReadableAgain() async throws {
        try await seed()
        try LibraryIntentOutbox(url: outboxURL).save(.init(ownerToken: "fixture-owner"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: outboxURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: outboxURL.path) }
        let run = launch(.deliver)
        await run.model.refresh()

        await run.model.decide(.removeFromLarder, entryID: id("b"))
        let pending = try XCTUnwrap(run.model.decisions.first)
        XCTAssertEqual(run.counts.snapshot["send(intents)"], 0, "no durable copy, so nothing is sent")
        XCTAssertEqual(run.counts.snapshot["send(intent)"], 0)
        XCTAssertFalse(pending.isSent)
        XCTAssertFalse(run.model.isDurablyQueued(pending.id))
        XCTAssertEqual(run.model.decisionStatus(for: id("b")), .failed(LibraryAppModel.decisionNotSavedText))

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: outboxURL.path)
        await run.model.resolveDecisions(outcomes: [])
        XCTAssertEqual(run.ledger.batches.flatMap { $0 }, [pending.id], "the next round saves it, then sends it")
    }
}

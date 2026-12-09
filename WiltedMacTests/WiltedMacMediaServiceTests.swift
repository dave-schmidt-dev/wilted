import Foundation
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltedMac

/// Serves a scripted ready revision and counts lookups; never touches a store.
final class ScriptedAudioSource: WiltedMacReadyAudioSource, @unchecked Sendable {
    private let lock = NSLock()
    private var audio: [ItemID: WiltedMacReadyAudio] = [:]
    private var queue: [ItemID] = []
    private var lookups = 0

    func set(_ entryID: ItemID, _ value: WiltedMacReadyAudio?) { lock.withLock { audio[entryID] = value } }
    /// Puts the entry on, or takes it off, the scripted Larder queue.
    func setQueued(_ entryID: ItemID, _ queued: Bool) {
        lock.withLock {
            if queued {
                if !queue.contains(entryID) { queue.append(entryID) }
            } else {
                queue.removeAll { $0 == entryID }
            }
        }
    }

    /// Sets the explicit Larder queue order.
    func setQueueOrder(_ order: [ItemID]) {
        lock.withLock { queue = order }
    }

    func preparedQueuedAudio() async throws -> [ItemID: WiltedMacReadyAudio] {
        lock.withLock { audio.filter { queue.contains($0.key) } }
    }

    func preparedQueued() async throws -> WiltedMacPreparedQueue {
        lock.withLock {
            WiltedMacPreparedQueue(entries: queue.compactMap { id in audio[id].map { (id, $0) } }, larderIDs: Set(queue))
        }
    }
    var lookupCount: Int { lock.withLock { lookups } }

    func readyAudio(for entryID: ItemID) async throws -> WiltedMacReadyAudio? {
        lock.withLock { lookups += 1; return audio[entryID] }
    }
}

final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ start: Date) { current = start }
    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

/// Records each requested sleep and returns only when the test releases it.
private actor SleepGate {
    private(set) var requested: [Duration] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func sleep(_ duration: Duration) async throws {
        requested.append(duration)
        await withCheckedContinuation { waiters.append($0) }
        try Task.checkCancellation()
    }

    func release() { let pending = waiters; waiters = []; pending.forEach { $0.resume() } }
}

/// Forwards to the in-memory transport and fails the first `failing` uploads of ready audio, as a
/// dropped connection would.
private final class FlakyUploadTransport: LibraryTransport, @unchecked Sendable {
    private let inner: InMemoryLibraryTransport
    private let lock = NSLock()
    private var failuresLeft: Int
    private var attempts = 0
    private var uploads = 0
    private var availableFailuresLeft: Int
    private var availableCount = 0
    private let failure: @Sendable () -> Error

    init(_ inner: InMemoryLibraryTransport, failing count: Int, failingAvailableOffers: Int = 0,
         with failure: @escaping @Sendable () -> Error = { URLError(.networkConnectionLost) }) {
        self.inner = inner
        failuresLeft = count
        availableFailuresLeft = failingAvailableOffers
        self.failure = failure
    }

    var readyAttempts: Int { lock.withLock { attempts } }
    var readyUploads: Int { lock.withLock { uploads } }
    var availableAttempts: Int { lock.withLock { availableCount } }

    func verifiedOwnerToken() async -> String? { await inner.verifiedOwnerToken() }
    func operationGeneration() async -> UInt64 { await inner.operationGeneration() }
    func fetchChanges(since token: LibraryChangeToken?) async throws -> LibraryChangeBatch { try await inner.fetchChanges(since: token) }
    func push(changes: [PendingLibraryChange]) async throws -> LibraryPushResult { try await inner.push(changes: changes) }
    func send(intent: LibraryIntent) async throws { try await inner.send(intent: intent) }
    func listIntents() async throws -> [LibraryIntent] { try await inner.listIntents() }
    func publish(_ record: DevicePlaybackPosition, as channel: PlaybackChannel) async throws { try await inner.publish(record, as: channel) }
    func fetchDeviceRecords() async throws -> LibraryDeviceRecords { try await inner.fetchDeviceRecords() }
    func mediaOffers() async throws -> [LibraryMediaOffer] { try await inner.mediaOffers() }
    func removeMedia(entryID: ItemID) async throws { try await inner.removeMedia(entryID: entryID) }
    func publishTranscript(_ transcript: LibraryTranscript) async throws { try await inner.publishTranscript(transcript) }
    func removeTranscript(entryID: ItemID) async throws { try await inner.removeTranscript(entryID: entryID) }
    func transcript(entryID: ItemID, revisionID: RevisionID) async throws -> LibraryTranscript? {
        try await inner.transcript(entryID: entryID, revisionID: revisionID)
    }

    func publishMedia(offer: LibraryMediaOffer, fileURL: URL) async throws {
        if offer.state == .available {
            let fails = lock.withLock { () -> Bool in
                availableCount += 1
                guard availableFailuresLeft > 0 else { return false }
                availableFailuresLeft -= 1
                return true
            }
            if fails { throw failure() }
            return try await inner.publishMedia(offer: offer, fileURL: fileURL)
        }
        guard offer.state == .ready else { return try await inner.publishMedia(offer: offer, fileURL: fileURL) }
        let fails = lock.withLock { () -> Bool in
            attempts += 1
            guard failuresLeft > 0 else { return false }
            failuresLeft -= 1
            return true
        }
        if fails { throw failure() }
        try await inner.publishMedia(offer: offer, fileURL: fileURL)
        lock.withLock { uploads += 1 }
    }
}

/// Records each wait the service asks for and returns at once.
private final class WaitLog: @unchecked Sendable {
    private let lock = NSLock()
    private var waits: [Duration] = []
    func append(_ wait: Duration) { lock.withLock { waits.append(wait) } }
    var values: [Duration] { lock.withLock { waits } }
}

private actor IntentCollector: LibraryIntentSink {
    private(set) var received: [String] = []
    func receive(_ intent: LibraryIntent) async throws { received.append(intent.id) }
}

@MainActor
final class WiltedMacMediaServiceTests: XCTestCase {
    let macID = "mac-test"
    let phoneID = "iphone-a"
    let tabletID = "ipad-b"

    func id(_ raw: String) throws -> ItemID { try ItemID(rawValue: raw) }

    func makeAudio(_ directory: URL, revision: String, bytes: Int = 4_096) throws -> WiltedMacReadyAudio {
        let file = directory.appendingPathComponent("\(revision).m4a")
        try Data(repeating: UInt8(revision.utf8.last ?? 1), count: bytes).write(to: file)
        return WiltedMacReadyAudio(
            revisionID: try RevisionID(rawValue: revision), contentHash: try MediaHash.sha256(fileAt: file),
            byteCount: Int64(bytes), mediaType: "audio/mp4", durationSeconds: 60, fileURL: file,
            preparation: LibraryMediaPreparation(preparedAt: Timestamp(Date(timeIntervalSince1970: 1_800_000_000)))
        )
    }

    func testOfferProjectionReusesExactInputsAndInvalidatesOnMetadataOrFileChange() throws {
        let directory = wiltedTemporaryDirectory("offer-projection-inputs")
        let entryID = try id("offer-projection")
        let audio = try makeAudio(directory, revision: "offer-rev")
        var buildCount = 0
        func build(_ inputs: [WiltedMacPreparedOfferInput]) -> [String: LibraryMediaOffer] {
            buildCount += 1
            return Dictionary(uniqueKeysWithValues: inputs.compactMap { input in
                let value = input.audio
                guard let offer = try? LibraryMediaOffer(
                    entryID: input.entryID, revisionID: value.revisionID, contentHash: value.contentHash,
                    byteCount: value.byteCount, mediaType: value.mediaType, durationSeconds: value.durationSeconds,
                    state: .available, preparation: value.preparation) else { return nil }
                return (input.entryID.rawValue, offer)
            })
        }
        let input = WiltedMacPreparedOfferInput(entryID: entryID, audio: audio, fileSize: audio.byteCount)
        let first = WiltedMacOfferProjection.project(
            inputs: [input], existing: [:], maximumByteCount: WiltedMacMediaService.maximumByteCount, build: build)
        XCTAssertFalse(first.reused)
        XCTAssertEqual(buildCount, 1)

        let same = WiltedMacOfferProjection.project(
            inputs: [input], existing: first.offers, maximumByteCount: WiltedMacMediaService.maximumByteCount, build: build)
        XCTAssertTrue(same.reused)
        XCTAssertEqual(buildCount, 1, "unchanged typed inputs reuse the existing offer dictionary")

        let changedAudio = WiltedMacReadyAudio(
            revisionID: audio.revisionID, contentHash: audio.contentHash, byteCount: audio.byteCount,
            mediaType: audio.mediaType, durationSeconds: audio.durationSeconds + 1, fileURL: audio.fileURL,
            preparation: audio.preparation)
        let changed = WiltedMacOfferProjection.project(
            inputs: [.init(entryID: entryID, audio: changedAudio, fileSize: audio.byteCount)],
            existing: same.offers, maximumByteCount: WiltedMacMediaService.maximumByteCount, build: build)
        XCTAssertFalse(changed.reused, "an in-place duration change rebuilds the projection")
        XCTAssertEqual(buildCount, 2)
        XCTAssertEqual(changed.offers[entryID.rawValue]?.durationSeconds, audio.durationSeconds + 1)

        let missing = WiltedMacOfferProjection.project(
            inputs: [.init(entryID: entryID, audio: changedAudio, fileSize: nil)],
            existing: changed.offers, maximumByteCount: WiltedMacMediaService.maximumByteCount, build: build)
        XCTAssertFalse(missing.reused, "a missing file withdraws the cached offer")
        XCTAssertTrue(missing.offers.isEmpty)
        let arrived = WiltedMacOfferProjection.project(
            inputs: [.init(entryID: entryID, audio: changedAudio, fileSize: audio.byteCount)],
            existing: missing.offers, maximumByteCount: WiltedMacMediaService.maximumByteCount, build: build)
        XCTAssertFalse(arrived.reused, "a file arrival restores the offer")
        XCTAssertEqual(buildCount, 4)
    }

    func testFailedAvailableOfferIsRetriedAfterProjectionReuse() async throws {
        let rig = rig("media-available-offer-retry")
        let entry = try id("episode-available-retry")
        let audio = try makeAudio(rig.directory, revision: "available-retry-revision")
        rig.source.set(entry, audio)
        rig.source.setQueued(entry, true)
        let flaky = FlakyUploadTransport(rig.mac, failing: 0, failingAvailableOffers: 1)
        let service = WiltedMacMediaService(
            source: rig.source, transport: flaky, accountingURL: nil,
            now: { rig.clock.now }, sleep: { _ in })

        let first = await service.reconcile()
        XCTAssertFalse(first, "A failed offer publish remains a failed reconcile")
        let cachedAfterFailure = await service.availableOffers
        XCTAssertEqual(cachedAfterFailure[entry.rawValue]?.revisionID, audio.revisionID)
        let second = await service.reconcile()

        XCTAssertTrue(second)
        XCTAssertEqual(flaky.availableAttempts, 2, "The cached projection must not suppress the failed send retry")
        let offers = try await rig.phone.mediaOffers()
        XCTAssertEqual(offers.first?.revisionID, audio.revisionID)
        XCTAssertEqual(offers.first?.state, .available)
    }

    struct Rig {
        let server: InMemoryLibraryServer
        let mac: InMemoryLibraryTransport
        let phone: InMemoryLibraryTransport
        let source: ScriptedAudioSource
        let clock: MutableClock
        let directory: URL
    }

    func rig(_ name: String) -> Rig {
        let server = InMemoryLibraryServer(writerDeviceID: macID)
        return Rig(
            server: server, mac: InMemoryLibraryTransport(deviceID: macID, server: server),
            phone: InMemoryLibraryTransport(deviceID: phoneID, server: server), source: ScriptedAudioSource(),
            clock: MutableClock(Date(timeIntervalSince1970: 1_800_000_000)), directory: wiltedTemporaryDirectory(name)
        )
    }

    func runtime(_ rig: Rig) -> WiltedMacInboundRuntime {
        let clock = rig.clock
        return WiltedMacInboundRuntime(
            source: rig.source, transport: rig.mac, directory: rig.directory,
            now: { clock.now }
        )
    }

    func request(_ rig: Rig, _ entry: ItemID, from device: String, intentID: String) throws -> LibraryIntent {
        try LibraryIntent.requestMedia(entryID: entry, deviceID: device, createdAt: rig.clock.now, id: intentID)
    }

    func cached(_ rig: Rig, _ entry: ItemID, _ revision: String, from device: String, intentID: String) throws -> LibraryIntent {
        try LibraryIntent.mediaCached(
            entryID: entry, revisionID: try RevisionID(rawValue: revision), deviceID: device, createdAt: rig.clock.now, id: intentID
        )
    }

    func eventually(_ what: String, _ condition: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for \(what)")
    }

    // MARK: Ready and notReady

    func testReadyRequestUploadsTheVerifiedRevisionAndTheOfferMatches() async throws {
        let rig = rig("media-ready")
        let entry = try id("episode-ready")
        let audio = try makeAudio(rig.directory, revision: "rev-1")
        rig.source.set(entry, audio)
        let runtime = runtime(rig)

        await runtime.consume(try request(rig, entry, from: phoneID, intentID: "r-1"))

        let offers = try await rig.phone.mediaOffers()
        let offer = try XCTUnwrap(offers.first)
        XCTAssertEqual(offer.state, .ready)
        XCTAssertEqual(offer.revisionID, audio.revisionID)
        XCTAssertEqual(offer.contentHash, audio.contentHash)
        XCTAssertEqual(offer.byteCount, audio.byteCount)
        let delivered = try await rig.phone.fetchMedia(offer) { _ in }
        defer { try? FileManager.default.removeItem(at: delivered) }
        XCTAssertEqual(try MediaHash.sha256(fileAt: delivered), audio.contentHash)
        let holding = await runtime.service.isHolding(entryID: entry, revisionID: audio.revisionID)
        XCTAssertTrue(holding)
    }

    func testNoReadyRevisionPublishesNotReadyWithoutUploading() async throws {
        let rig = rig("media-not-ready")
        let entry = try id("episode-pending")
        let runtime = runtime(rig)

        await runtime.consume(try request(rig, entry, from: phoneID, intentID: "r-2"))

        let offers = try await rig.phone.mediaOffers()
        let offer = try XCTUnwrap(offers.first)
        XCTAssertEqual(offer.state, .notReady)
        XCTAssertNil(offer.revisionID)
        XCTAssertEqual(offer.byteCount, 0)
        XCTAssertEqual(rig.source.lookupCount, 1)
        let held = await runtime.service.accountedAssetCount
        XCTAssertEqual(held, 0)
    }

    func testAMissingOrChangedFileIsAnsweredNotReady() async throws {
        let rig = rig("media-bad-file")
        let entry = try id("episode-broken")
        var audio = try makeAudio(rig.directory, revision: "rev-9")
        audio.byteCount += 1
        rig.source.set(entry, audio)
        let runtime = runtime(rig)

        await runtime.consume(try request(rig, entry, from: phoneID, intentID: "r-bad"))

        let offers = try await rig.phone.mediaOffers()
        let offer = try XCTUnwrap(offers.first)
        XCTAssertEqual(offer.state, .notReady)
    }

    func testAnIntentOlderThanSevenDaysIsIgnored() async throws {
        let rig = rig("media-stale")
        let entry = try id("episode-stale")
        rig.source.set(entry, try makeAudio(rig.directory, revision: "rev-1"))
        let runtime = runtime(rig)
        let stale = try LibraryIntent.requestMedia(
            entryID: entry, deviceID: phoneID, createdAt: rig.clock.now.addingTimeInterval(-8 * 24 * 3600), id: "old"
        )

        await runtime.consume(stale)

        let offers = try await rig.phone.mediaOffers()
        XCTAssertTrue(offers.isEmpty)
        XCTAssertEqual(rig.source.lookupCount, 0)
    }

    // MARK: Upload retry

    private func flakyService(
        _ rig: Rig, failing count: Int, waits: WaitLog,
        with failure: @escaping @Sendable () -> Error = { URLError(.networkConnectionLost) },
        sleep: (@Sendable (Duration) async throws -> Void)? = nil
    ) -> (WiltedMacMediaService, FlakyUploadTransport) {
        let flaky = FlakyUploadTransport(rig.mac, failing: count, with: failure)
        let clock = rig.clock
        let service = WiltedMacMediaService(
            source: rig.source, transport: flaky, accountingURL: rig.directory.appendingPathComponent("media-accounting.json"),
            now: { clock.now }, uploadRetryDelay: .seconds(5),
            sleep: sleep ?? { waits.append($0); clock.advance(Double($0.components.seconds)) }
        )
        return (service, flaky)
    }

    func testAFailedUploadIsRetriedOnceThenOfferedWithNoFailureLeft() async throws {
        let rig = rig("media-upload-retry")
        let entry = try id("episode-flaky")
        let audio = try makeAudio(rig.directory, revision: "rev-1")
        rig.source.set(entry, audio)
        let waits = WaitLog()
        let (service, flaky) = flakyService(rig, failing: 1, waits: waits)

        await service.handle(try request(rig, entry, from: phoneID, intentID: "retry-1"))

        XCTAssertEqual(flaky.readyAttempts, 2)
        XCTAssertEqual(flaky.readyUploads, 1, "the offer is published once")
        XCTAssertEqual(waits.values, [.seconds(5)])
        let offers = try await rig.phone.mediaOffers()
        XCTAssertEqual(offers.count, 1)
        XCTAssertEqual(offers.first?.state, .ready)
        XCTAssertEqual(offers.first?.revisionID, audio.revisionID)
        let failure = await service.lastFailure
        XCTAssertNil(failure)
        let holding = await service.isHolding(entryID: entry, revisionID: audio.revisionID)
        XCTAssertTrue(holding)
    }

    func testAnUploadThatKeepsFailingStaysQueuedWithItsCauseAndPublishesNoAnswer() async throws {
        let rig = rig("media-upload-stays-queued")
        let entry = try id("episode-offline")
        rig.source.set(entry, try makeAudio(rig.directory, revision: "rev-1"))
        let waits = WaitLog()
        // The first wait lasts an hour unless cancelled, as `Task.sleep` does.
        let (service, flaky) = flakyService(rig, failing: 2, waits: waits, sleep: {
            waits.append($0)
            try await Task.sleep(for: .seconds(3600))
        })

        _ = await service.enqueue(try request(rig, entry, from: phoneID, intentID: "retry-2"))
        try await eventually("first retry wait") { waits.values.count == 1 }

        XCTAssertEqual(flaky.readyAttempts, 1)
        XCTAssertEqual(waits.values, [.seconds(5)])
        let queued = await service.uploadQueue.queuedCount
        XCTAssertEqual(queued, 1, "it waits in the queue instead of failing")
        let offers = try await rig.phone.mediaOffers()
        XCTAssertTrue(offers.isEmpty, "no notReady and no new offer state")
        let lastFailure = await service.lastFailure
        XCTAssertEqual(try XCTUnwrap(lastFailure), "NSURLErrorDomain(-1005)")
        await service.drainEndingThrottleWaits()
    }

    func testAThrottledUploadWaitsUntilICloudTakesUploadsAgainWithoutSpendingTheRetry() async throws {
        let rig = rig("media-upload-throttled")
        let entry = try id("episode-throttled")
        rig.source.set(entry, try makeAudio(rig.directory, revision: "rev-1"))
        let clock = rig.clock
        let waits = WaitLog()
        // Throttled twice (each 290 s out), then a dropped connection: the retry is still unspent.
        let throttles = WaitLog()
        let (service, flaky) = flakyService(rig, failing: 3, waits: waits, with: {
            throttles.append(.zero)
            return throttles.values.count <= 2 ? TransportThrottled(retryAt: clock.now.addingTimeInterval(290)) : URLError(.networkConnectionLost)
        })

        await service.handle(try request(rig, entry, from: phoneID, intentID: "throttled-1"))

        XCTAssertEqual(flaky.readyAttempts, 4)
        XCTAssertEqual(flaky.readyUploads, 1)
        XCTAssertEqual(waits.values, [.seconds(290), .seconds(290), .seconds(5)])
        let offers = try await rig.phone.mediaOffers()
        XCTAssertEqual(offers.first?.state, .ready)
        let failure = await service.lastFailure
        XCTAssertNil(failure)
    }

    func testShutdownEndsAThrottleWaitAndTheRequestIsServedWhenTheQueueIsReplayed() async throws {
        let rig = rig("media-upload-throttled-shutdown")
        let entry = try id("episode-throttled-shutdown")
        rig.source.set(entry, try makeAudio(rig.directory, revision: "rev-1"))
        let clock = rig.clock
        // The first wait lasts an hour unless cancelled, as `Task.sleep` does; later ones end at once.
        let waits = WaitLog()
        let (service, flaky) = flakyService(rig, failing: 2, waits: waits, with: {
            TransportThrottled(retryAt: clock.now.addingTimeInterval(120))
        }, sleep: {
            waits.append($0)
            if waits.values.count == 1 { try await Task.sleep(for: .seconds(3600)) }
        })

        _ = await service.enqueue(try request(rig, entry, from: phoneID, intentID: "throttled-3"))
        try await eventually("first throttle wait") { waits.values.count == 1 }
        await service.drainEndingThrottleWaits()

        XCTAssertEqual(flaky.readyAttempts, 1, "no attempt after shutdown began")
        let lastFailure = await service.lastFailure
        let failure = try XCTUnwrap(lastFailure)
        XCTAssertTrue(failure.hasPrefix("TransportThrottled."), failure)
        let queued = await service.uploadQueue.queuedCount
        XCTAssertEqual(queued, 1, "the request stays queued")

        // On replay, a throttle is waited out again.
        await service.uploadQueue.resumeAll()
        await service.drain()
        XCTAssertEqual(waits.values, [.seconds(120), .seconds(120)])
        XCTAssertEqual(flaky.readyAttempts, 3)
        XCTAssertEqual(flaky.readyUploads, 1)
        let cleared = await service.lastFailure
        XCTAssertNil(cleared)
        let left = await service.uploadQueue.queuedCount
        XCTAssertEqual(left, 0)
    }

    func testTypedCauseNamesFoundationErrorsByDomainAndSwiftErrorsByTypeAndValue() {
        XCTAssertEqual(WiltedMacMediaService.typedCause(URLError(.networkConnectionLost)), "NSURLErrorDomain(-1005)")
        XCTAssertEqual(
            WiltedMacMediaService.typedCause(NSError(domain: "CKErrorDomain", code: 4)), "CKErrorDomain(4)")
        XCTAssertEqual(WiltedMacMediaService.typedCause(CancellationError()), "CancellationError.CancellationError()")
    }

    // MARK: Ledger

    func testDuplicateIntentAcrossARestartIsAppliedOnce() async throws {
        let rig = rig("media-restart")
        let entry = try id("episode-once")
        rig.source.set(entry, try makeAudio(rig.directory, revision: "rev-1"))
        let intent = try request(rig, entry, from: phoneID, intentID: "same-id")

        await runtime(rig).consume(intent)
        XCTAssertEqual(rig.source.lookupCount, 1)

        // A new process: fresh runtime over the same on-disk ledger sees the intent again.
        let restarted = runtime(rig)
        await restarted.consume(intent)
        XCTAssertEqual(rig.source.lookupCount, 1)
        let known = await restarted.ledger.contains("same-id")
        XCTAssertTrue(known)
    }

    func testLedgerPrunesEntriesPastRetention() async throws {
        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let url = wiltedTemporaryDirectory("ledger-prune").appendingPathComponent("ledger.json")
        let ledger = WiltedMacIntentLedger(fileURL: url) { clock.now }
        let first = try await ledger.recordIfNew("old")
        let again = try await ledger.recordIfNew("old")
        XCTAssertTrue(first)
        XCTAssertFalse(again)

        clock.advance(WiltedMacIntentLedger.retention + 60)
        let dropped = try await ledger.prune()
        XCTAssertEqual(dropped, 1)
        let reloaded = WiltedMacIntentLedger(fileURL: url) { clock.now }
        let count = await reloaded.count
        XCTAssertEqual(count, 0)
    }

    // MARK: Ack and TTL cleanup

    func testAssetIsWithdrawnOnlyAfterEveryRequesterAcked() async throws {
        let rig = rig("media-acks")
        let entry = try id("episode-shared")
        rig.source.set(entry, try makeAudio(rig.directory, revision: "rev-1"))
        let runtime = runtime(rig)
        _ = await runtime.service.reconcileAvailable()  // withdrawal waits for a completed reconcile
        await runtime.consume(try request(rig, entry, from: phoneID, intentID: "a-1"))
        await runtime.consume(try request(rig, entry, from: tabletID, intentID: "a-2"))
        XCTAssertEqual(rig.source.lookupCount, 2)

        await runtime.consume(try cached(rig, entry, "rev-1", from: phoneID, intentID: "a-3"))
        var offers = try await rig.phone.mediaOffers()
        XCTAssertEqual(offers.count, 1, "one requester has not acked yet")

        await runtime.consume(try cached(rig, entry, "rev-1", from: tabletID, intentID: "a-4"))
        offers = try await rig.phone.mediaOffers()
        XCTAssertEqual(offers.first?.state, .notReady)
        XCTAssertFalse(offers.contains { $0.isPrepared })
        let held = await runtime.service.accountedAssetCount
        XCTAssertEqual(held, 0)
    }

    func testANewRevisionKeepsTheOldAccountingWithoutWithdrawingTheNewAsset() async throws {
        let rig = rig("media-revisions")
        let entry = try id("episode-updated")
        rig.source.set(entry, try makeAudio(rig.directory, revision: "rev-1"))
        let runtime = runtime(rig)
        _ = await runtime.service.reconcileAvailable()  // withdrawal waits for a completed reconcile
        await runtime.consume(try request(rig, entry, from: phoneID, intentID: "v-1"))

        rig.source.set(entry, try makeAudio(rig.directory, revision: "rev-2"))
        await runtime.consume(try request(rig, entry, from: tabletID, intentID: "v-2"))
        let held = await runtime.service.accountedAssetCount
        XCTAssertEqual(held, 2, "each revision is accounted separately")

        // The phone acks the old revision: its books close, the new asset stays.
        await runtime.consume(try cached(rig, entry, "rev-1", from: phoneID, intentID: "v-3"))
        var offers = try await rig.phone.mediaOffers()
        XCTAssertEqual(offers.first?.revisionID?.rawValue, "rev-2")
        let stillHeld = await runtime.service.accountedAssetCount
        XCTAssertEqual(stillHeld, 1)

        await runtime.consume(try cached(rig, entry, "rev-2", from: tabletID, intentID: "v-4"))
        offers = try await rig.phone.mediaOffers()
        XCTAssertEqual(offers.first?.state, .notReady)
        XCTAssertFalse(offers.contains { $0.isPrepared })
    }

    func testAnAckForAnUnknownRevisionChangesNothing() async throws {
        let rig = rig("media-unknown-ack")
        let entry = try id("episode-held")
        rig.source.set(entry, try makeAudio(rig.directory, revision: "rev-1"))
        let runtime = runtime(rig)
        await runtime.consume(try request(rig, entry, from: phoneID, intentID: "u-1"))

        await runtime.consume(try cached(rig, entry, "rev-other", from: phoneID, intentID: "u-2"))

        let offers = try await rig.phone.mediaOffers()
        XCTAssertEqual(offers.count, 1)
    }

    func testAssetExpiresAfterSevenDaysWithoutAcks() async throws {
        let rig = rig("media-ttl")
        let entry = try id("episode-ttl")
        rig.source.set(entry, try makeAudio(rig.directory, revision: "rev-1"))
        let runtime = runtime(rig)
        _ = await runtime.service.reconcileAvailable()  // withdrawal waits for a completed reconcile
        await runtime.consume(try request(rig, entry, from: phoneID, intentID: "t-1"))

        rig.clock.advance(WiltedMacMediaService.timeToLive - 60)
        await runtime.service.sweepExpired()
        var offers = try await rig.phone.mediaOffers()
        XCTAssertEqual(offers.count, 1, "not yet seven days")

        rig.clock.advance(120)
        await runtime.service.sweepExpired()
        offers = try await rig.phone.mediaOffers()
        XCTAssertEqual(offers.first?.state, .notReady)
        XCTAssertFalse(offers.contains { $0.isPrepared })
    }

    func testAccountingSurvivesARestart() async throws {
        let rig = rig("media-accounting-restart")
        let entry = try id("episode-durable")
        rig.source.set(entry, try makeAudio(rig.directory, revision: "rev-1"))
        rig.source.setQueued(entry, true)  // still prepared, so the reconcile keeps its offer
        await runtime(rig).consume(try request(rig, entry, from: phoneID, intentID: "d-1"))

        let restarted = runtime(rig)
        _ = await restarted.service.reconcileAvailable()
        await restarted.consume(try cached(rig, entry, "rev-1", from: phoneID, intentID: "d-2"))

        let offers = try await rig.phone.mediaOffers()
        XCTAssertEqual(offers.first?.state, .available, "the acked asset is withdrawn and the entry stays on offer")
    }

    // MARK: Poller

    func testPollerWaitsThirtySecondsWhetherOrNotTheMacPlays() async throws {
        let rig = rig("poller-cadence")
        let gate = SleepGate()
        let poller = WiltedMacInboundPoller(
            transport: rig.mac, sink: IntentCollector(),
            sleep: { try await gate.sleep($0) }
        )
        await poller.start()

        for cycle in 1...3 {
            try await eventually("sleep \(cycle)") { await gate.requested.count == cycle }
            await gate.release()
        }
        let requested = await gate.requested
        // The timer counts from the round's start, so the wait is the interval less the round itself.
        XCTAssertEqual(requested.count >= 3, true)
        XCTAssertTrue(requested.allSatisfy { $0 > .seconds(29) && $0 <= .seconds(30) })
        XCTAssertEqual(SyncCadence.pollInterval, 30)
        await poller.stop()
        await gate.release()
    }

    func testPollerDeliversIntentsDiscoversOnceAndRunsMaintenanceEachCycle() async throws {
        let rig = rig("poller-deliver")
        try await rig.phone.send(intent: LibraryIntent.requestMedia(entryID: try id("e-1"), deviceID: phoneID, id: "p-1"))
        let sink = IntentCollector()
        let counters = Counters()
        let poller = WiltedMacInboundPoller(
            transport: rig.mac, sink: sink,
            discover: { _ = counters.bump("discover") }, maintenance: { _ = counters.bump("maintenance") },
            sleep: { _ in }
        )

        await poller.pollNow()
        await poller.pollNow()

        let received = await sink.received
        XCTAssertEqual(received, ["p-1", "p-1"], "the sink, not the poller, dedupes")
        XCTAssertEqual(counters.count("discover"), 1)
        XCTAssertEqual(counters.count("maintenance"), 2)
        let cycles = await poller.cycleCount
        XCTAssertEqual(cycles, 2)
    }

    func testDiscoveryRepeatsPeriodicallySoALatePeerIsHeard() async throws {
        let rig = rig("poller-rediscover")
        let counters = Counters()
        let poller = WiltedMacInboundPoller(
            transport: rig.mac, sink: IntentCollector(),
            discover: { _ = counters.bump("discover") },
            sleep: { _ in }
        )

        for _ in 0..<(WiltedMacInboundPoller.rediscoverEveryCycles + 1) { await poller.pollNow() }

        XCTAssertEqual(counters.count("discover"), 2, "startup scan plus one periodic rescan")
    }

    func testDiscoveryFailureIsRetriedUntilItSucceeds() async throws {
        let rig = rig("poller-discover-retry")
        let counters = Counters()
        let poller = WiltedMacInboundPoller(
            transport: rig.mac, sink: IntentCollector(),
            discover: {
                if counters.bump("discover") == 1 { throw NSError(domain: "offline", code: 1) }
            },
            sleep: { _ in }
        )

        await poller.pollNow()
        let failure = await poller.lastFailure
        XCTAssertNotNil(failure)
        await poller.pollNow()
        await poller.pollNow()

        XCTAssertEqual(counters.count("discover"), 2)
        let recovered = await poller.lastFailure
        XCTAssertNil(recovered)
    }
}

private final class Counters: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    @discardableResult func bump(_ name: String) -> Int { lock.withLock { counts[name, default: 0] += 1; return counts[name] ?? 0 } }
    func count(_ name: String) -> Int { lock.withLock { counts[name] ?? 0 } }
}

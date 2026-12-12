import CryptoKit
import Foundation
import XCTest
import WiltedDomain
@testable import WiltedLibrary
import WiltedProducer
@testable import WiltedMac

struct WiltedMacCloudMediaFixture: Sendable {
    let entryID: ItemID
    let guid: String
    let title: String
    let order: Int64
    let audio: Data
    let revisionID: RevisionID
    let sha256: String
    let manifestSHA256: String
    let etag: String

    init(entryID: ItemID, guid: String, title: String, order: Int64, audio: Data) throws {
        let digest = Self.digest(audio)
        self.entryID = entryID
        self.guid = guid
        self.title = title
        self.order = order
        self.audio = audio
        self.sha256 = digest
        self.manifestSHA256 = Self.digest(Data("manifest|\(entryID.rawValue)|\(digest)".utf8))
        self.etag = "\"sha256-\(digest)-0\""
        self.revisionID = try RevisionID.derive(
            podcastDownloadedAudioItemID: entryID, contentHash: "sha256:\(digest)"
        )
    }

    func replacingAudio(_ bytes: Data) throws -> Self {
        try Self(entryID: entryID, guid: guid, title: title, order: order, audio: bytes)
    }

    func catalogRow() -> [String: Any] {
        [
            "episodeID": entryID.rawValue,
            "serverSequence": order,
            "title": title,
            "publishedAtMilliseconds": 1_700_000_000_000 + order,
            "byteCount": audio.count,
            "decision": "keep",
            "eligibility": "eligible",
            "duplicateState": "none",
            "duplicateMembers": [String](),
            "state": "ready",
            "tombstone": false,
            "revision": revisionJSON,
        ]
    }

    var revisionJSON: [String: Any] {
        let autoIntentDigest = Self.digest(Data("intent|\(entryID.rawValue)|\(revisionID.rawValue)".utf8))
        return [
            "revisionID": revisionID.rawValue,
            "manifestSHA256": manifestSHA256,
            "sha256": sha256,
            "byteCount": audio.count,
            "mediaType": "audio/mpeg",
            "durationMilliseconds": 120_000,
            "generation": 0,
            "etag": etag,
            "intentID": "auto:\(autoIntentDigest)",
            "policyDigest": Self.digest(Data("policy|\(entryID.rawValue)".utf8)),
            "preparedAtMilliseconds": 1_700_000_000_000,
            "chapters": [["title": "Opening", "startSeconds": 12.0]],
            "provenance": [
                "runtime": [
                    "engineVersion": "fixture-v1",
                    "architecture": "arm64",
                    "pythonVersion": "3.12",
                    "sherpaOnnxVersion": "fixture-v1",
                    "numpyVersion": "fixture-v1",
                    "ffmpegVersion": "fixture-v1",
                    "modelID": "fixture-model",
                    "modelRevision": "fixture-revision",
                    "modelSHA256": ["fixture-model": Self.digest(Data("model".utf8))],
                    "promptVersion": "fixture-prompt-v1",
                ],
                "runtimeFingerprint": "sha256:" + String(repeating: "a", count: 64),
                "policyVersion": "fixture-policy-v1",
                "labelProvider": "fixture-provider",
                "labelModel": "fixture-label-model",
            ],
        ]
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

struct WiltedMacCloudFixtureKeyStore: CloudDeviceKeyStore, Sendable {
    let deviceID = "mac-cloud-fixture"
    private let keyBytes: Data

    init() { keyBytes = Curve25519.Signing.PrivateKey().rawRepresentation }

    func publicKey() throws -> Data {
        try Curve25519.Signing.PrivateKey(rawRepresentation: keyBytes).publicKey.rawRepresentation
    }

    func sign(_ message: Data) throws -> Data {
        try Curve25519.Signing.PrivateKey(rawRepresentation: keyBytes).signature(for: message)
    }
}

struct WiltedMacCloudFixtureTokenStore: CloudIdentityTokenStore {
    func loadIdentityToken() throws -> String? { "synthetic-test-token" }
}

actor WiltedMacCloudFixtureTransport: CloudRequestTransport {
    private var currentEntries: [String: WiltedMacCloudMediaFixture]
    private var revisions: [String: WiltedMacCloudMediaFixture] = [:]
    private var catalogSequence: Int64 = 1
    private var pendingCatalogChanges: [WiltedMacCloudMediaFixture] = []
    private var initialSnapshotServed = false
    private var shouldFailIntents: Bool
    private var failedMediaStarts: Set<Int64> = []
    private var heldMediaStart: Int64?
    private var heldMediaContinuation: CheckedContinuation<Void, Never>?
    private var mediaHeld = false
    private var mediaRanges: [String] = []
    private var catalogRequests = 0
    private var intentRequests = 0
    private var receipts: [[String: Any]] = []
    private var receiptHighWater: Int64 = 0

    init(entries: [WiltedMacCloudMediaFixture], failIntents: Bool) {
        currentEntries = Dictionary(uniqueKeysWithValues: entries.map { ($0.entryID.rawValue, $0) })
        for entry in entries { revisions[entry.revisionID.rawValue] = entry }
        shouldFailIntents = failIntents
    }

    func send(_ request: CloudHTTPRequest) async throws -> CloudHTTPResponse {
        switch request.path {
        case "/v1/catalog": return try catalogResponse(request)
        case "/v1/media": return try await mediaResponse(request)
        case "/v1/intents": return try intentResponse(request)
        case "/v1/receipts": return try receiptResponse(request)
        default: return CloudHTTPResponse(status: 404, body: Data())
        }
    }

    func publish(_ entry: WiltedMacCloudMediaFixture) {
        currentEntries[entry.entryID.rawValue] = entry
        revisions[entry.revisionID.rawValue] = entry
        catalogSequence += 1
        pendingCatalogChanges = [entry]
    }

    func setIntentFailure(_ value: Bool) { shouldFailIntents = value }
    func failMediaAt(startByte: Int64) { failedMediaStarts.insert(startByte) }
    func holdNextMediaAt(startByte: Int64) { heldMediaStart = startByte }

    func waitUntilMediaIsHeld(timeout: Duration = .seconds(10)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if mediaHeld { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return mediaHeld
    }

    func releaseHeldMedia() {
        mediaHeld = false
        heldMediaContinuation?.resume()
        heldMediaContinuation = nil
    }

    func mediaRangeRequests() -> [String] { mediaRanges }
    func catalogRequestCount() -> Int { catalogRequests }
    func intentRequestCount() -> Int { intentRequests }

    private func catalogResponse(_ request: CloudHTTPRequest) throws -> CloudHTTPResponse {
        catalogRequests += 1
        let after = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?
            .flatMap { $0["afterSequence"] as? Int64 } ?? 0
        if !initialSnapshotServed {
            initialSnapshotServed = true
            return try response([
                "protocolVersion": 1, "resetRequired": true, "snapshotSequence": catalogSequence,
                "nextCursor": catalogSequence, "complete": true,
                "episodes": currentEntries.values.sorted { $0.order < $1.order }.map { $0.catalogRow() },
                "changes": [[String: Any]](),
            ])
        }
        let changes: [[String: Any]]
        if after < catalogSequence && !pendingCatalogChanges.isEmpty {
            changes = pendingCatalogChanges.map { $0.catalogRow() }
            pendingCatalogChanges.removeAll()
        } else {
            changes = []
        }
        return try response([
            "protocolVersion": 1, "resetRequired": false, "nextCursor": catalogSequence,
            "complete": true, "episodes": [[String: Any]](), "changes": changes,
        ])
    }

    private func mediaResponse(_ request: CloudHTTPRequest) async throws -> CloudHTTPResponse {
        guard let range = request.headers.first(where: { $0.name == "range" })?.value,
              let body = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
              let revisionID = body["revisionID"] as? String,
              let bounds = Self.rangeBounds(range),
              let fixture = revisions[revisionID] else {
            return CloudHTTPResponse(status: 400, body: Data())
        }
        mediaRanges.append(range)
        if failedMediaStarts.remove(bounds.start) != nil {
            return CloudHTTPResponse(status: 503, body: Data())
        }
        if heldMediaStart == bounds.start {
            heldMediaStart = nil
            mediaHeld = true
            await withCheckedContinuation { heldMediaContinuation = $0 }
            mediaHeld = false
        }
        guard bounds.end < Int64(fixture.audio.count) else { return CloudHTTPResponse(status: 416, body: Data()) }
        let chunk = fixture.audio.subdata(in: Int(bounds.start)..<Int(bounds.end + 1))
        let headers = [
            CloudHeader(name: "content-length", value: String(chunk.count)),
            CloudHeader(name: "content-range", value: "bytes \(bounds.start)-\(bounds.end)/\(fixture.audio.count)"),
            CloudHeader(name: "content-type", value: "audio/mpeg"),
            CloudHeader(name: "etag", value: fixture.etag),
            CloudHeader(name: "x-wilted-episode-id", value: fixture.entryID.rawValue),
            CloudHeader(name: "x-wilted-revision-id", value: fixture.revisionID.rawValue),
            CloudHeader(name: "x-wilted-manifest-sha256", value: fixture.manifestSHA256),
            CloudHeader(name: "x-wilted-sha256", value: fixture.sha256),
            CloudHeader(name: "x-wilted-generation", value: "0"),
        ]
        return CloudHTTPResponse(status: 206, body: chunk, headers: headers)
    }

    private func intentResponse(_ request: CloudHTTPRequest) throws -> CloudHTTPResponse {
        intentRequests += 1
        if shouldFailIntents { return CloudHTTPResponse(status: 503, body: Data()) }
        let intent = try JSONDecoder().decode(CloudListenerIntent.self, from: request.body)
        receiptHighWater += 1
        let receipt: [String: Any] = [
            "operationID": intent.operationID.rawValue,
            "episodeID": intent.entryID.rawValue,
            "revisionID": intent.revisionID.rawValue,
            "kind": intent.kind.rawValue,
            "expectedEpoch": intent.expectedEpoch,
            "acceptedEpoch": intent.scope.epoch,
            "resultCode": "accepted",
            "serverSequence": receiptHighWater,
        ]
        receipts.append(receipt)
        return try response(["protocolVersion": 1, "accepted": true, "receipt": receipt])
    }

    private func receiptResponse(_ request: CloudHTTPRequest) throws -> CloudHTTPResponse {
        let after = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?
            .flatMap { $0["afterSequence"] as? Int64 } ?? 0
        let entries = receipts.filter { ($0["serverSequence"] as? Int64 ?? 0) > after }
        return try response([
            "protocolVersion": 1, "highWater": receiptHighWater,
            "nextCursor": receiptHighWater, "complete": true, "receipts": entries,
        ])
    }

    private func response(_ object: [String: Any]) throws -> CloudHTTPResponse {
        CloudHTTPResponse(status: 200, body: try JSONSerialization.data(withJSONObject: object))
    }

    private static func rangeBounds(_ value: String) -> (start: Int64, end: Int64)? {
        guard value.hasPrefix("bytes="),
              let dash = value.dropFirst(6).firstIndex(of: "-"),
              let start = Int64(value[value.index(value.startIndex, offsetBy: 6)..<dash]),
              let end = Int64(value[value.index(after: dash)...]), start >= 0, end >= start else { return nil }
        return (start, end)
    }
}

@MainActor
struct WiltedMacCloudTestRig {
    let root: URL
    let feedURL: URL
    let feedID: ItemID
    let scope: PreparationAuthorityScope
    let session: CloudSession
    let delivery: CloudDelivery
    let transport: WiltedMacCloudFixtureTransport
    let model: WiltedMacModel

    func row(_ entryID: ItemID) -> WiltedMacEpisode? { model.cloudLarderEpisode(entryID.rawValue) }
}

@MainActor
func makeWiltedMacCloudTestRig(
    _ testCase: XCTestCase,
    entries: [WiltedMacCloudMediaFixture],
    localEpisodes: [PodcastEpisode] = [],
    failIntents: Bool = false
) async throws -> WiltedMacCloudTestRig {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("wilted-authority-test-cloud-\(UUID().uuidString.lowercased())")
    let environment = try PreparationAuthorityStoreEnvironment.createIsolatedSyntheticDirectory(at: root)
    let feedURL = URL(string: "https://feeds.example.test/cloud-larder.xml")!
    let feedID = try ItemID.derivePodcastFeed(from: feedURL)
    let scope = try PreparationAuthorityScope(
        ownerID: "owner-test", projectID: "wilted-test", producerID: "mac-test",
        feedID: feedID.rawValue, epoch: 1
    )
    let transport = WiltedMacCloudFixtureTransport(entries: entries, failIntents: failIntents)
    let session = CloudSession(
        mode: .synthetic, keyStore: WiltedMacCloudFixtureKeyStore(),
        identityTokenStore: WiltedMacCloudFixtureTokenStore(), transport: transport
    )
    let storageDirectory = root.appendingPathComponent("cloud-cache", isDirectory: true)
    let delivery = CloudDelivery(session: session, scope: scope, storageDirectory: storageDirectory)
    let model = WiltedMacModel(
        arguments: [], stateDirectoryOverride: root,
        storeBootstrap: { libraryURL in
            let store = try LocalLibraryStore(
                url: libraryURL, preparationAuthorityEnvironment: environment
            )
            let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
            try await store.save(feed: PodcastFeed(
                itemID: feedID, canonicalURL: feedURL, title: "Cloud fixture feed", createdAt: created
            ))
            try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
            for episode in localEpisodes { try await store.save(episode: episode) }
            let cursor = try PreparationAuthorityCursor(sequence: 0, tokenDigest: nil)
            let policy = try PreparationAuthorityPolicy(
                autoKeep: false, autoDownload: false, autoPrepare: false, keptLimit: nil,
                removeAds: true, timezone: "UTC", offPeakStartMinute: nil, offPeakEndMinute: nil
            )
            let snapshot = try PreparationAuthoritySnapshot(scope: scope, records: [.cursor(cursor), .policy(policy)])
            let journal = try PreparationAuthorityJournal(
                phase: .activeCloud, scope: scope, transferID: "cloud-fixture-transfer", snapshot: snapshot
            )
            let journalStore = try PreparationAuthorityJournalStore(
                libraryURL: libraryURL, feedID: feedID.rawValue, environment: environment
            )
            try journalStore.save(journal, expectedGeneration: 0)
            return store
        },
        cloudDelivery: delivery,
        preferences: WiltedMacTestPreferences.ephemeral()
    )
    testCase.addTeardownBlock {
        await transport.releaseHeldMedia()
        await model.close()
        try? FileManager.default.removeItem(at: root)
    }
    model.startStoreBootstrap()
    await model.waitForStoreBootstrap()
    await WiltedMacHeadless.drainDecisions(model)
    await WiltedMacHeadless.eventually("active cloud catalog") {
        model.cloudCatalogSnapshot?.scope == scope && model.cloudLarderEpisodeIDs.count == entries.count
            - localEpisodes.filter { episode in entries.contains { $0.entryID == episode.itemID } }.count
    }
    return WiltedMacCloudTestRig(
        root: root, feedURL: feedURL, feedID: feedID, scope: scope,
        session: session, delivery: delivery, transport: transport, model: model
    )
}

@MainActor
func makeCloudProgressDelivery(
    for rig: WiltedMacCloudTestRig, positions: [DevicePlaybackPosition]
) async throws -> CloudDelivery {
    let directory = rig.root.appendingPathComponent("cloud-cache", isDirectory: true)
    let store = CloudCatalogStore(storageDirectory: directory, scope: rig.scope)
    var state = try store.load()
    for position in positions {
        let progress = try CloudPlaybackProgress(scope: rig.scope, position: position)
        let key = CloudDeliveryState.progressKey(position.entryID, position.revision)
        state.playbackProgress[key] = progress
    }
    try store.save(state)
    return CloudDelivery(session: rig.session, scope: rig.scope, storageDirectory: directory)
}

func makeWiltedMacCloudEntry(
    feedURL: URL, guid: String, title: String, order: Int64 = 10,
    byteCount: Int = 32_768, byte: UInt8 = 0x31
) throws -> WiltedMacCloudMediaFixture {
    let enclosure = URL(string: "https://media.example.test/cloud-fixture/\(guid).mp3")!
    let entryID = try ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: guid, enclosureURL: enclosure)
    return try WiltedMacCloudMediaFixture(
        entryID: entryID, guid: guid, title: title, order: order,
        audio: Data(repeating: byte, count: byteCount)
    )
}

func makeWiltedMacLocalCloudCollision(
    feedURL: URL, feedID: ItemID, guid: String, title: String
) throws -> PodcastEpisode {
    let enclosure = URL(string: "https://media.example.test/cloud-fixture/\(guid).mp3")!
    let entryID = try ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: guid, enclosureURL: enclosure)
    let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
    return try PodcastEpisode(
        itemID: entryID, feedID: feedID, feedURL: feedURL, rssGUID: guid, title: title,
        publishedTime: created, enclosureURL: enclosure, enclosureMediaType: "audio/mpeg",
        enclosureByteCount: 1_024, durationSeconds: nil, createdAt: created
    )
}

func makeWiltedMacCloudReceipt(
    operationID: CloudOperationID = CloudOperationID(), entryID: ItemID,
    revisionID: RevisionID, kind: CloudListenerIntent.Kind, epoch: Int, acceptedEpoch: Int? = nil,
    resultCode: String, sequence: Int64
) throws -> CloudIntentReceipt {
    let object: [String: Any] = [
        "operationID": operationID.rawValue,
        "episodeID": entryID.rawValue,
        "revisionID": revisionID.rawValue,
        "kind": kind.rawValue,
        "expectedEpoch": epoch,
        "acceptedEpoch": acceptedEpoch ?? epoch,
        "resultCode": resultCode,
        "serverSequence": sequence,
    ]
    return try JSONDecoder().decode(
        CloudIntentReceipt.self, from: JSONSerialization.data(withJSONObject: object)
    )
}

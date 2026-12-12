import CryptoKit
import Foundation
import WiltedDomain
@testable import WiltedLibrary
import WiltedPlayback
import XCTest
@testable import WiltediOS

@MainActor
final class CloudDeliveryTests: XCTestCase {
    func testCatalogDoesNotFetchMediaAndExplicitDownloadPlaysAfterOfflineRelaunch() async throws {
        let rig = try await CloudJourneyRig.make(episodeIDs: ["cloud-a"])
        defer { rig.tearDown() }

        XCTAssertEqual(rig.model.cloudSupplementalRows.map(\.id), [rig.episodeID("cloud-a")])
        let initialMetrics = await rig.api.metricsSnapshot()
        XCTAssertEqual(initialMetrics.mediaRanges, 0, "A catalog refresh must not fetch audio.")
        let initialCatalog = try await rig.delivery.cachedCatalog()
        XCTAssertNotNil(initialCatalog.entries.first?.revision)
        let initialMedia = try await rig.delivery.cachedMedia(entryID: rig.episodeID("cloud-a"),
                                                              revisionID: rig.revisionID("cloud-a"))
        XCTAssertNil(initialMedia)

        rig.model.startCloudDownload(entryID: rig.episodeID("cloud-a"))
        try await rig.eventually("verified cloud media adopted by the phone") {
            rig.model.media[rig.episodeID("cloud-a")] == .onPhone
        }
        let downloaded = try await rig.delivery.cachedMedia(
            entryID: rig.episodeID("cloud-a"), revisionID: rig.revisionID("cloud-a"))
        let media = try XCTUnwrap(downloaded)
        XCTAssertEqual(try Data(contentsOf: media.fileURL), rig.episodeBytes("cloud-a"))
        let afterDownload = await rig.api.metricsSnapshot()
        XCTAssertEqual(afterDownload.mediaRanges, 1)
        XCTAssertEqual(rig.model.preparedIDs.onPhone, [rig.episodeID("cloud-a")])

        let beforeOffline = await rig.api.metricsSnapshot()
        await rig.api.setOnline(false)
        let relaunched = try rig.relaunchModel()
        await relaunched.loadLocalState()
        XCTAssertEqual(relaunched.cloudSupplementalRows.map(\.id), [rig.episodeID("cloud-a")])
        XCTAssertEqual(relaunched.media[rig.episodeID("cloud-a")], .onPhone)
        let player = rig.attachPlayer(to: relaunched)
        let row = try XCTUnwrap(relaunched.queued.first { $0.id == rig.episodeID("cloud-a") })
        let outcome = await relaunched.playCachedWithoutToggling(row)
        XCTAssertTrue(outcome.opensNowPlaying)
        let hostInventory = await rig.cloudCache.cachedEntries()
        let hostCached = try XCTUnwrap(hostInventory[rig.episodeID("cloud-a")])
        XCTAssertEqual(player.item?.fileURL, hostCached.url)
        XCTAssertEqual(try Data(contentsOf: hostCached.url), rig.episodeBytes("cloud-a"))
        player.seek(to: 24.5)
        player.pause()
        let pause = try DevicePlaybackPosition(deviceID: rig.key.deviceID,
            entryID: rig.episodeID("cloud-a"), revision: rig.revisionID("cloud-a"),
            positionSeconds: 24.5, isPlaying: false, epoch: 1)
        await relaunched.persistCloudPlaybackCheckpoint(pause)
        let reopenedDelivery = try XCTUnwrap(relaunched.cloudState.delivery)
        let savedProgress = try await reopenedDelivery.pendingPlaybackProgress()
        XCTAssertEqual(savedProgress.map(\.position), [pause], "Offline pause progress survives the relaunch sidecar.")
        let wrongRevision = try DevicePlaybackPosition(deviceID: rig.key.deviceID,
            entryID: rig.episodeID("cloud-a"), revision: try RevisionID(rawValue: "wrong-revision"),
            positionSeconds: 99, isPlaying: false, epoch: 2)
        await relaunched.persistCloudPlaybackCheckpoint(wrongRevision)
        let stillSaved = try await reopenedDelivery.pendingPlaybackProgress()
        XCTAssertEqual(stillSaved.map(\.position), [pause], "A mismatched revision cannot replace the saved pause.")
        let afterPlayback = await rig.api.metricsSnapshot()
        XCTAssertEqual(afterPlayback, beforeOffline,
                       "Playback after relaunch uses the owner and revision-bound verified file only.")
        XCTAssertEqual(afterPlayback.invalidProofs, 0,
                       "Every synthetic cloud request must carry a valid device signature.")
    }
}

struct CloudJourneyMetrics: Equatable, Sendable {
    var catalogRequests = 0
    var mediaRanges = 0
    var intentRequests = 0
    var receiptRequests = 0
    var invalidProofs = 0
    var catalogFixtureError: String?
    var intentOperations: [String] = []
}

struct CloudJourneyEpisode: Sendable {
    let id: ItemID
    let title: String
    let bytes: Data
    let revision: RevisionID

    init(rawID: String, bytes: Data? = nil) throws {
        let id = try ItemID(rawValue: rawID)
        let content = bytes ?? Data((0..<8_192).map { UInt8(($0 * 13 + rawID.utf8.count) % 251) })
        let digest = Self.digest(content)
        self.id = id
        self.title = "Fixture \(rawID)"
        self.bytes = content
        self.revision = try RevisionID.derive(podcastDownloadedAudioItemID: id, contentHash: "sha256:\(digest)")
    }

    var sha256: String { Self.digest(bytes) }
    var manifestSHA256: String { Self.digest(Data("manifest:\(revision.rawValue)".utf8)) }
    var etag: String { "\"sha256-\(sha256)-0\"" }

    func catalogRow(state: String = "ready") -> [String: Any] {
        var row: [String: Any] = [
            "episodeID": id.rawValue, "serverSequence": 1, "title": title,
            "publishedAtMilliseconds": 1_700_000_000_000, "durationMilliseconds": 60_000,
            "byteCount": bytes.count, "decision": "keep", "eligibility": "eligible",
            "duplicateState": "clear", "duplicateMembers": [], "state": state,
            "tombstone": state == "completed" || state == "removed",
        ]
        if state == "ready" {
            let intentDigest = Self.digest(Data("intent|\(id.rawValue)|\(revision.rawValue)".utf8))
            row["revision"] = [
                "revisionID": revision.rawValue, "manifestSHA256": manifestSHA256,
                "sha256": sha256, "byteCount": bytes.count, "mediaType": "audio/mpeg",
                "durationMilliseconds": 60_000, "generation": 0, "etag": etag,
                "intentID": "auto:\(intentDigest)", "policyDigest": Self.digest(Data("policy".utf8)),
                "preparedAtMilliseconds": 1_700_000_000_000, "chapters": [],
                "provenance": [
                    "runtime": [
                        "engineVersion": "fixture-engine", "architecture": "x86_64",
                        "pythonVersion": "3.12", "sherpaOnnxVersion": "fixture",
                        "numpyVersion": "fixture", "ffmpegVersion": "fixture",
                        "modelID": "fixture-model", "modelRevision": "fixture-revision",
                        "modelSHA256": ["model": Self.digest(Data("model".utf8))],
                        "promptVersion": "fixture-prompt",
                    ],
                    "runtimeFingerprint": "sha256:\(String(repeating: "a", count: 64))",
                    "policyVersion": "fixture-policy", "labelProvider": "fixture",
                    "labelModel": "fixture-labeler",
                ],
            ]
        }
        return row
    }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

actor CloudJourneyTransport: CloudRequestTransport {
    private let scope: PreparationAuthorityScope
    private let signingPublicKey: Data
    private var episodes: [ItemID: CloudJourneyEpisode]
    private var states: [ItemID: String] = [:]
    private var receipts: [String: [String: Any]] = [:]
    private var online = true
    private var catalogSequence: Int64 = 1
    private var receiptSequence: Int64 = 0
    private var metrics = CloudJourneyMetrics()

    init(scope: PreparationAuthorityScope, episodes: [CloudJourneyEpisode], signingPublicKey: Data) {
        self.scope = scope
        self.signingPublicKey = signingPublicKey
        self.episodes = Dictionary(uniqueKeysWithValues: episodes.map { ($0.id, $0) })
        self.states = Dictionary(uniqueKeysWithValues: episodes.map { ($0.id, "ready") })
    }

    func send(_ request: CloudHTTPRequest) async throws -> CloudHTTPResponse {
        let validProof = CloudJourneyProofVerifier.hasValidProof(
            request, scope: scope, signingPublicKey: signingPublicKey)
        if !validProof { metrics.invalidProofs += 1 }
        guard request.method == "POST", request.origin == CloudDeviceProof.origin,
              validProof else {
            return Self.response(status: 401, object: ["error": "invalid synthetic proof"])
        }
        if !online { throw URLError(.notConnectedToInternet) }
        switch request.path {
        case "/v1/catalog":
            metrics.catalogRequests += 1
            return catalogResponse()
        case "/v1/media":
            metrics.mediaRanges += 1
            return mediaResponse(request)
        case "/v1/intents":
            metrics.intentRequests += 1
            return intentResponse(request)
        case "/v1/receipts":
            metrics.receiptRequests += 1
            return receiptResponse(request)
        default:
            return Self.response(status: 404, object: ["error": "unknown fixture route"])
        }
    }

    func setOnline(_ value: Bool) { online = value }
    func metricsSnapshot() -> CloudJourneyMetrics { metrics }
    func episode(_ rawID: String) -> CloudJourneyEpisode? {
        guard let id = try? ItemID(rawValue: rawID) else { return nil }
        return episodes[id]
    }
    func replaceEpisode(_ rawID: String, bytes: Data) throws {
        let id = try ItemID(rawValue: rawID)
        episodes[id] = try CloudJourneyEpisode(rawID: rawID, bytes: bytes)
        states[id] = "ready"
        catalogSequence += 1
    }
    func setState(_ state: String, rawID: String) throws {
        let id = try ItemID(rawValue: rawID)
        states[id] = state
        catalogSequence += 1
    }
    private func catalogResponse() -> CloudHTTPResponse {
        let rows = episodes.values.sorted { $0.id.rawValue < $1.id.rawValue }.map { episode in
            episode.catalogRow(state: states[episode.id] ?? "ready")
        }
        let body = Self.jsonData([
            "protocolVersion": PreparationAuthorityScope.currentProtocolVersion,
            "resetRequired": true, "snapshotSequence": catalogSequence,
            "nextCursor": catalogSequence, "nextEpisodeID": NSNull(), "complete": true,
            "episodes": rows, "changes": [],
        ])
        metrics.catalogFixtureError = nil
        do { _ = try JSONDecoder().decode(CloudCatalogPage.self, from: body) }
        catch { metrics.catalogFixtureError = String(describing: error) }
        return CloudHTTPResponse(status: 200, body: body)
    }
    private func mediaResponse(_ request: CloudHTTPRequest) -> CloudHTTPResponse {
        guard let body = Self.object(request.body), let rawID = body["episodeID"] as? String,
              let id = try? ItemID(rawValue: rawID), let episode = episodes[id], states[id] == "ready",
              body["revisionID"] as? String == episode.revision.rawValue,
              body["manifestSHA256"] as? String == episode.manifestSHA256,
              body["sha256"] as? String == episode.sha256,
              body["byteCount"] as? Int == episode.bytes.count,
              body["generation"] as? Int == 0, body["etag"] as? String == episode.etag,
              let range = request.headers.first(where: { $0.name.lowercased() == "range" })?.value,
              range.hasPrefix("bytes="), let interval = Self.range(range),
              interval.upperBound <= episode.bytes.count else {
            return Self.response(status: 409, object: ["error": "revision unavailable"])
        }
        let chunk = episode.bytes.subdata(in: interval)
        return CloudHTTPResponse(status: 206, body: chunk, headers: [
            CloudHeader(name: "accept-ranges", value: "bytes"),
            CloudHeader(name: "content-length", value: String(chunk.count)),
            CloudHeader(name: "content-range", value: "bytes \(interval.lowerBound)-\(interval.upperBound - 1)/\(episode.bytes.count)"),
            CloudHeader(name: "content-type", value: "audio/mpeg"),
            CloudHeader(name: "etag", value: episode.etag),
            CloudHeader(name: "x-wilted-episode-id", value: rawID),
            CloudHeader(name: "x-wilted-revision-id", value: episode.revision.rawValue),
            CloudHeader(name: "x-wilted-manifest-sha256", value: episode.manifestSHA256),
            CloudHeader(name: "x-wilted-sha256", value: episode.sha256),
            CloudHeader(name: "x-wilted-generation", value: "0"),
        ])
    }
    private func intentResponse(_ request: CloudHTTPRequest) -> CloudHTTPResponse {
        guard let body = Self.object(request.body), let op = body["operationID"] as? String,
              let rawID = body["episodeID"] as? String, let id = try? ItemID(rawValue: rawID),
              let episode = episodes[id], let kind = body["kind"] as? String,
              let revision = body["revisionID"] as? String,
              let expectedEpoch = body["expectedEpoch"] as? Int else {
            return Self.response(status: 400, object: ["error": "invalid intent"])
        }
        metrics.intentOperations.append(op)
        if let prior = receipts[op] { return Self.response(status: 200, object: ["protocolVersion": 1, "accepted": true, "receipt": prior]) }
        let result = revision == episode.revision.rawValue ? "accepted" : "revision_unavailable"
        if result == "accepted" {
            switch kind {
            case "completed": states[id] = "completed"
            case "removed": states[id] = "removed"
            case "restore": states[id] = "ready"
            default: break
            }
            catalogSequence += 1
        }
        receiptSequence += 1
        let receipt: [String: Any] = [
            "operationID": op, "episodeID": rawID, "revisionID": revision, "kind": kind,
            "expectedEpoch": expectedEpoch, "acceptedEpoch": scope.epoch,
            "resultCode": result, "serverSequence": receiptSequence,
        ]
        receipts[op] = receipt
        return Self.response(status: 200, object: ["protocolVersion": 1, "accepted": true, "receipt": receipt])
    }
    private func receiptResponse(_ request: CloudHTTPRequest) -> CloudHTTPResponse {
        let requested = Self.object(request.body)?["afterSequence"] as? Int64 ?? 0
        let page = receipts.values.filter { ($0["serverSequence"] as? Int64 ?? 0) > requested }
            .sorted { ($0["serverSequence"] as? Int64 ?? 0) < ($1["serverSequence"] as? Int64 ?? 0) }
        return Self.response(status: 200, object: [
            "protocolVersion": PreparationAuthorityScope.currentProtocolVersion,
            "highWater": receiptSequence, "nextCursor": receiptSequence,
            "complete": true, "receipts": page,
        ])
    }

    private static func range(_ value: String) -> Range<Int>? {
        let values = value.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard values.count == 2, let lower = Int(values[0]), let upper = Int(values[1]),
              lower >= 0, upper >= lower else { return nil }
        return lower..<(upper + 1)
    }

    private static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
    private static func response(status: Int, object: [String: Any]) -> CloudHTTPResponse {
        CloudHTTPResponse(status: status, body: jsonData(object))
    }

    private static func jsonData(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

}

fileprivate extension CloudJourneyEpisode {
    static func digestForTest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

final class CloudJourneyDeviceKey: CloudDeviceKeyStore, @unchecked Sendable {
    let deviceID = "synthetic-iphone"
    private let privateKey = Curve25519.Signing.PrivateKey()
    var publicKeyBytes: Data { privateKey.publicKey.rawRepresentation }
    func publicKey() throws -> Data { publicKeyBytes }
    func sign(_ message: Data) throws -> Data { try privateKey.signature(for: message) }
}

struct CloudJourneyIdentity: CloudIdentityTokenStore {
    func loadIdentityToken() throws -> String? { "synthetic-token" }
}

enum CloudJourneyFixtureError: Error { case staleMacWriteRejected }

@MainActor
final class CloudJourneyRig {
    let root: URL
    let scope: PreparationAuthorityScope
    let suiteName: String
    let ownerToken = "synthetic-library-owner"
    let api: CloudJourneyTransport
    let key: CloudJourneyDeviceKey
    let session: CloudSession
    let delivery: CloudDelivery
    let deliveryDirectory: URL
    let server: InMemoryLibraryServer
    let phoneTransport: InMemoryLibraryTransport
    let store: FileLibraryStore
    let cloudCache: FileMediaCache
    let binding: LibraryCloudOwnerBinding
    let preferences: UserDefaults
    let episodes: [ItemID: CloudJourneyEpisode]
    var model: LibraryAppModel
    var player: LibraryPlayer?
    var engine: VoiceFakeEngine?

    private init(root: URL, scope: PreparationAuthorityScope, api: CloudJourneyTransport,
                 key: CloudJourneyDeviceKey, session: CloudSession, delivery: CloudDelivery,
                 deliveryDirectory: URL, server: InMemoryLibraryServer,
                 phoneTransport: InMemoryLibraryTransport, store: FileLibraryStore,
                 cloudCache: FileMediaCache, binding: LibraryCloudOwnerBinding,
                 preferences: UserDefaults, suiteName: String, episodes: [ItemID: CloudJourneyEpisode],
                 model: LibraryAppModel) {
        self.root = root; self.scope = scope; self.api = api; self.key = key; self.session = session
        self.delivery = delivery; self.deliveryDirectory = deliveryDirectory; self.server = server
        self.phoneTransport = phoneTransport; self.store = store; self.cloudCache = cloudCache
        self.binding = binding; self.preferences = preferences; self.suiteName = suiteName
        self.episodes = episodes; self.model = model
    }

    static func make(episodeIDs: [String]) async throws -> CloudJourneyRig {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wilted-ios-cloud-journey-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let scope = try PreparationAuthorityScope(ownerID: "synthetic-owner", projectID: "fixture-project",
            producerID: "fixture-mac", feedID: "fixture-feed", epoch: 1)
        let episodes = try episodeIDs.map { try CloudJourneyEpisode(rawID: $0) }
        let key = CloudJourneyDeviceKey()
        let api = CloudJourneyTransport(scope: scope, episodes: episodes, signingPublicKey: key.publicKeyBytes)
        let session = CloudSession(mode: .synthetic, keyStore: key, identityTokenStore: CloudJourneyIdentity(), transport: api)
        let deliveryDirectory = root.appendingPathComponent("delivery", isDirectory: true)
        let delivery = CloudDelivery(session: session, scope: scope, storageDirectory: deliveryDirectory)
        let server = InMemoryLibraryServer(writerDeviceID: "fixture-mac")
        let phoneTransport = InMemoryLibraryTransport(deviceID: "synthetic-iphone", server: server,
                                                       verifiedOwnerToken: "synthetic-library-owner")
        let store = FileLibraryStore(url: root.appendingPathComponent("phone-library.json"))
        try await PreparedMediaFixture.bootstrap(store, transport: phoneTransport)
        let cloudCache = FileMediaCache(rootURL: root.appendingPathComponent("verified-cloud-media", isDirectory: true))
        let suiteName = "cloud-journey-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suiteName)!
        let binding = LibraryCloudOwnerBinding(libraryOwnerToken: "synthetic-library-owner", scope: scope)
        let model = makeModel(store: store, transport: phoneTransport, cache: cloudCache,
            delivery: delivery, binding: binding, preferences: preferences, root: root)
        let rig = CloudJourneyRig(root: root, scope: scope, api: api, key: key, session: session,
            delivery: delivery, deliveryDirectory: deliveryDirectory, server: server,
            phoneTransport: phoneTransport, store: store, cloudCache: cloudCache, binding: binding,
            preferences: preferences, suiteName: suiteName,
            episodes: Dictionary(uniqueKeysWithValues: episodes.map { ($0.id, $0) }), model: model)
        await model.loadLocalState()
        await model.refreshCloudLarder()
        let loaded = await store.state()
        let hostContextAvailable = await model.cloudHostContext(requireVerifiedOwner: true) != nil
        let metrics = await api.metricsSnapshot()
        if model.cloudSupplementalRows.count != episodes.count {
            let transportOwnerMatches = await phoneTransport.verifiedOwnerToken() == "synthetic-library-owner"
            XCTFail(
                "ownerSaved=\(loaded.ownerToken == "synthetic-library-owner") " +
                "transportOwner=\(transportOwnerMatches) " +
                "bound=\(model.cloudState.isBound(to: "synthetic-library-owner", delivery: delivery)) " +
                "context=\(hostContextAvailable) catalogRows=\(model.cloudState.catalog?.entries.count ?? -1) " +
                "catalogRequests=\(metrics.catalogRequests) invalidProofs=\(metrics.invalidProofs) " +
                "catalogFixtureError=\(metrics.catalogFixtureError ?? "none") " +
                "notice=\(model.cloudState.notice ?? "none")"
            )
        }
        return rig
    }

    private static func makeModel(store: FileLibraryStore, transport: InMemoryLibraryTransport,
                                  cache: FileMediaCache, delivery: CloudDelivery,
                                  binding: LibraryCloudOwnerBinding, preferences: UserDefaults,
                                  root: URL) -> LibraryAppModel {
        LibraryAppModel(transport: transport, store: store, deviceID: "synthetic-iphone",
            mediaCache: FileMediaCache(rootURL: root.appendingPathComponent("local-media", isDirectory: true)),
            cloudDelivery: delivery, cloudOwnerBinding: binding, cloudMediaCache: cache,
            cloudStateURL: root.appendingPathComponent("host-cloud-state.json"),
            handoffTiming: LibraryHandoffTiming(sleep: { _ in try await Task.sleep(for: .seconds(3_600)) },
                                                settleSleep: { _ in }),
            preferences: preferences, ownPositionsURL: root.appendingPathComponent("positions.json"),
            outboxURL: root.appendingPathComponent("library-intents.json"), timeZone: TimeZone(identifier: "UTC")!)
    }

    func relaunchModel() throws -> LibraryAppModel {
        let reopened = CloudDelivery(session: session, scope: scope, storageDirectory: deliveryDirectory)
        model = Self.makeModel(store: store, transport: phoneTransport, cache: cloudCache,
            delivery: reopened, binding: binding, preferences: preferences, root: root)
        return model
    }

    func publishStaleMacRows(_ rawIDs: [String]) async throws {
        let feedID = try ItemID(rawValue: scope.feedID)
        var changes: [LibraryChange] = [.source(LibrarySource(id: feedID, kind: .podcastFeed, title: "Fixture Show"))]
        for (index, raw) in rawIDs.enumerated() {
            let entry = try ItemID(rawValue: raw)
            changes.append(.entry(try LibraryEntry(id: entry, kind: .podcastEpisode,
                sourceID: feedID, title: "Stale Mac \(raw)", summary: "", publishedAt: Date(timeIntervalSince1970: 1_700_000_000),
                durationSeconds: 60)))
            changes.append(.slot(try QueueSlot(entryID: entry, sortKey: Double(index))))
        }
        let writer = InMemoryLibraryTransport(deviceID: "fixture-mac", server: server,
                                               verifiedOwnerToken: ownerToken)
        let pending = changes.enumerated().map {
            PendingLibraryChange(localSeq: UInt64($0.offset + 1), change: $0.element, baseVersion: 0)
        }
        let result = try await writer.push(changes: pending)
        guard result.failures.isEmpty else { throw CloudJourneyFixtureError.staleMacWriteRejected }
    }

    func attachPlayer(to model: LibraryAppModel? = nil) -> LibraryPlayer {
        let engine = VoiceFakeEngine()
        let player = LibraryPlayer(engine: engine, session: VoiceFakeSession(), nowPlaying: VoiceFakeNowPlaying(),
            remoteCommands: VoiceFakeRemote(), sessionEvents: VoiceFakeEvents(), tickInterval: .seconds(3_600))
        (model ?? self.model).attachPlayer(player)
        self.engine = engine; self.player = player
        return player
}

    func episodeID(_ raw: String) -> ItemID { try! ItemID(rawValue: raw) }
    func revisionID(_ raw: String) -> RevisionID { episodes[episodeID(raw)]!.revision }
    func episodeBytes(_ raw: String) -> Data { episodes[episodeID(raw)]?.bytes ?? Data() }

    func eventually(_ label: String, file: StaticString = #filePath, line: UInt = #line,
                    _ condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await condition()) {
            if ContinuousClock.now >= deadline { return XCTFail("timed out waiting for \(label)", file: file, line: line) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func tearDown() {
        player?.stop()
        preferences.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: root)
    }
}

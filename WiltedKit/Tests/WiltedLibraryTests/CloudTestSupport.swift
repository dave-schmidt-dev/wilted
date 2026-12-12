import CryptoKit
import Foundation
import WiltedDomain
@testable import WiltedLibrary

final class TestProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int64] = []

    var last: Int64? { lock.withLock { values.last } }

    func append(_ value: Int64) { lock.withLock { values.append(value) } }
}

struct CloudFixture: Sendable {
    let scope: PreparationAuthorityScope
    let entryID: ItemID
    let revisionID: RevisionID
    let descriptor: CloudRevisionDescriptor
    let bytes: Data
    let sha256: String
    let page: Data

    static func make(byteCount: Int, epoch: Int = 2, omitSourceDuration: Bool = false) throws -> Self {
        try make(bytes: Data((0..<byteCount).map { UInt8($0 % 251) }), epoch: epoch,
                 omitSourceDuration: omitSourceDuration)
    }

    static func make(bytes: Data, expectedSHA256: String? = nil, epoch: Int = 2,
                     omitSourceDuration: Bool = false) throws -> Self {
        let scope = try PreparationAuthorityScope(ownerID: "owner-fixture", projectID: "project-fixture",
            producerID: "producer-fixture", feedID: "item-feed-fixture", epoch: epoch)
        let entryID = try ItemID(rawValue: "item-cloud-fixture-episode")
        let actualHash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let sha256 = expectedSHA256 ?? actualHash
        let revisionID = try RevisionID.derive(podcastDownloadedAudioItemID: entryID,
                                               contentHash: "sha256:\(sha256)")
        let manifest = String(repeating: "a", count: 64)
        let etag = "\"sha256-\(sha256)-1\""
        let runtime: [String: Any] = ["engineVersion": "synthetic-renderer-fixture-v1",
            "architecture": "test-fixture", "pythonVersion": "3.12.0",
            "sherpaOnnxVersion": "fixture", "numpyVersion": "fixture",
            "ffmpegVersion": "fixture", "modelID": "none", "modelRevision": "none",
            "modelSHA256": [:], "promptVersion": "fixture"]
        let provenance: [String: Any] = ["runtime": runtime,
            "runtimeFingerprint": "sha256:\(String(repeating: "b", count: 64))",
            "policyVersion": "policy-v1", "labelProvider": "fixture", "labelModel": "synthetic-label-v1"]
        let revision: [String: Any] = ["revisionID": revisionID.rawValue,
            "manifestSHA256": manifest, "sha256": sha256, "byteCount": bytes.count,
            "mediaType": "audio/mpeg", "durationMilliseconds": 3_000_000,
            "generation": 1, "etag": etag, "intentID": "manual:fixture-op",
            "policyDigest": "sha256:\(String(repeating: "c", count: 64))",
            "preparedAtMilliseconds": 1_700_000_000_000,
            "chapters": [["title": "Intro", "startSeconds": 0.0, "chapterID": "chapter-one"]],
            "provenance": provenance]
        var row: [String: Any] = ["episodeID": entryID.rawValue, "serverSequence": 9,
            "title": "Cloud fixture", "publishedAtMilliseconds": 1_700_000_000_000,
            "byteCount": bytes.count, "decision": "keep", "eligibility": "eligible",
            "duplicateState": "none", "duplicateMembers": [], "state": "ready",
            "tombstone": false, "revision": revision]
        if !omitSourceDuration { row["durationMilliseconds"] = 3_600_000 }
        let page = try makePage(snapshotSequence: 1, rows: [row])
        let decodedPage = try JSONDecoder().decode(CloudCatalogPage.self, from: page)
        guard let descriptor = decodedPage.episodes.first?.revision else {
            throw CloudSessionError.invalidResponse
        }
        return Self(scope: scope, entryID: entryID, revisionID: revisionID,
                    descriptor: descriptor, bytes: bytes, sha256: sha256, page: page)
    }

    func resetPage(snapshotSequence: Int64, complete: Bool = true,
                   nextEpisodeID: String? = nil, rows: [[String: Any]] = []) throws -> Data {
        try Self.makePage(snapshotSequence: snapshotSequence, complete: complete,
                          nextEpisodeID: nextEpisodeID, rows: rows)
    }

    func resetPage(snapshotSequence: Int64, rows: [[String: Any]]) throws -> Data {
        try Self.makePage(snapshotSequence: snapshotSequence, rows: rows)
    }

    private static func makePage(snapshotSequence: Int64, complete: Bool = true,
                                  nextEpisodeID: String? = nil, rows: [[String: Any]]) throws -> Data {
        var object: [String: Any] = ["protocolVersion": 1, "resetRequired": true,
            "snapshotSequence": snapshotSequence, "complete": complete, "episodes": rows]
        if complete { object["nextCursor"] = snapshotSequence }
        if let nextEpisodeID { object["nextEpisodeID"] = nextEpisodeID }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }
}

struct TestCloudDeviceKeyStore: CloudDeviceKeyStore {
    let deviceID = "ios-fixture-device"
    private let privateKeyData = Data(repeating: 0x37, count: 32)

    func publicKey() throws -> Data {
        try Curve25519.Signing.PrivateKey(rawRepresentation: privateKeyData).publicKey.rawRepresentation
    }

    func sign(_ message: Data) throws -> Data {
        try Curve25519.Signing.PrivateKey(rawRepresentation: privateKeyData).signature(for: message)
    }
}

final class TestCloudIdentityTokens: CloudIdentityTokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var token = "old-token"
    private var loads = 0
    private var refreshes = 0

    var loadCount: Int { lock.withLock { loads } }
    var refreshCount: Int { lock.withLock { refreshes } }

    func loadIdentityToken() throws -> String? {
        lock.withLock { loads += 1; return token }
    }

    func refreshIdentityToken() async throws -> String? {
        lock.withLock { refreshes += 1; token = "fresh-token"; return token }
    }
}

actor CloudFixtureTransport: CloudRequestTransport {
    enum MediaAuth: Sendable { case none, expireFirst, expireAfterFirstRange, revoked }

    private let fixture: CloudFixture
    private let mediaAuth: MediaAuth
    private let intentStatus: Int?
    private var mediaDeniedOnce = false
    private var suspendMedia = false
    private var mediaContinuation: CheckedContinuation<Void, Never>?
    private var mediaWaiters: [CheckedContinuation<Void, Never>] = []
    private var mediaRequests = 0
    private var deniedMediaRequests = 0
    private var mediaRangeRequests: [String] = []
    private var requests = 0
    private var catalogRequests = 0
    private var receiptRequests = 0
    private var operationSequence: Int64 = 0
    private var receiptRows: [[String: Any]] = []
    private var queuedReceiptResponses: [Data] = []
    private var submittedKinds: [String] = []
    private var queuedCatalogResponses: [CloudHTTPResponse] = []
    private var suspendCatalog = false
    private var suspendReceipts = false
    private var catalogContinuation: CheckedContinuation<Void, Never>?
    private var receiptContinuation: CheckedContinuation<Void, Never>?
    private var catalogWaiters: [CheckedContinuation<Void, Never>] = []
    private var receiptWaiters: [CheckedContinuation<Void, Never>] = []

    init(fixture: CloudFixture, mediaAuth: MediaAuth = .none, intentStatus: Int? = nil) {
        self.fixture = fixture
        self.mediaAuth = mediaAuth
        self.intentStatus = intentStatus
    }

    func send(_ request: CloudHTTPRequest) async throws -> CloudHTTPResponse {
        requests += 1
        switch request.path {
        case "/v1/catalog":
            await suspendIfNeeded(catalog: true)
            if !queuedCatalogResponses.isEmpty { return queuedCatalogResponses.removeFirst() }
            catalogRequests += 1
            if catalogRequests == 1 { return CloudHTTPResponse(status: 200, body: fixture.page) }
            return try jsonResponse(["protocolVersion": 1, "resetRequired": false,
                "snapshotSequence": NSNull(), "nextCursor": 1, "complete": true, "changes": []])
        case "/v1/media":
            mediaRequests += 1
            let range = request.headers.first(where: { $0.name.caseInsensitiveCompare("range") == .orderedSame })?.value ?? ""
            mediaRangeRequests.append(range)
            await suspendMediaIfNeeded()
            if mediaAuth == .revoked { return CloudHTTPResponse(status: 403, body: Data()) }
            if mediaAuth == .expireFirst, !mediaDeniedOnce,
               request.headers.first(where: { $0.name == "authorization" })?.value == "Bearer old-token" {
                mediaDeniedOnce = true
                deniedMediaRequests += 1
                return CloudHTTPResponse(status: 401, body: Data())
            }
            if mediaAuth == .expireAfterFirstRange, mediaRequests == 2, !mediaDeniedOnce,
               request.headers.first(where: { $0.name == "authorization" })?.value == "Bearer old-token" {
                mediaDeniedOnce = true
                deniedMediaRequests += 1
                return CloudHTTPResponse(status: 401, body: Data())
            }
            return try mediaResponse(request)
        case "/v1/intents":
            if let intentStatus { return CloudHTTPResponse(status: intentStatus, body: Data()) }
            let body = try object(request.body)
            let operationID = body["operationID"] as! String
            let episodeID = body["episodeID"] as! String
            let revisionID = body["revisionID"] as! String
            let kind = body["kind"] as! String
            let expectedEpoch = body["expectedEpoch"] as! Int
            let scope = body["scope"] as! [String: Any]
            let acceptedEpoch = scope["epoch"] as! Int
            operationSequence += 1
            submittedKinds.append(kind)
            let resultCode = kind == "restore" ? "already_visible" : "accepted"
            let receipt: [String: Any] = ["operationID": operationID, "episodeID": episodeID,
                "revisionID": revisionID, "kind": kind, "expectedEpoch": expectedEpoch,
                "acceptedEpoch": acceptedEpoch, "resultCode": resultCode,
                "serverSequence": operationSequence]
            receiptRows.append(receipt)
            return try jsonResponse(["protocolVersion": 1, "accepted": true, "receipt": receipt])
        case "/v1/receipts":
            await suspendIfNeeded(catalog: false)
            receiptRequests += 1
            if !queuedReceiptResponses.isEmpty {
                return CloudHTTPResponse(status: 200, body: queuedReceiptResponses.removeFirst())
            }
            let body = try object(request.body)
            let after = (body["afterSequence"] as? NSNumber)?.int64Value ?? 0
            let matching = receiptRows.filter { (($0["serverSequence"] as? NSNumber)?.int64Value ?? 0) > after }
            let cursor = (matching.last?["serverSequence"] as? NSNumber)?.int64Value ?? operationSequence
            return try jsonResponse(["protocolVersion": 1, "highWater": operationSequence,
                "nextCursor": cursor, "complete": true, "receipts": matching])
        default:
            return CloudHTTPResponse(status: 404, body: Data())
        }
    }

    func requestCount() -> Int { requests }
    func mediaRequestCount() -> Int { mediaRequests }
    func mediaUnauthorizedCount() -> Int { deniedMediaRequests }
    func mediaRangeOrder() -> [String] { mediaRangeRequests }
    func intentOrder() -> [String] { submittedKinds }

    func suspendNextCatalogRequest() { suspendCatalog = true }
    func suspendNextReceiptRequest() { suspendReceipts = true }
    func suspendNextMediaRequest() { suspendMedia = true }
    func waitUntilCatalogIsSuspended() async {
        if catalogContinuation != nil { return }
        await withCheckedContinuation { catalogWaiters.append($0) }
    }
    func waitUntilReceiptsAreSuspended() async {
        if receiptContinuation != nil { return }
        await withCheckedContinuation { receiptWaiters.append($0) }
    }
    func waitUntilMediaIsSuspended() async {
        if mediaContinuation != nil { return }
        await withCheckedContinuation { mediaWaiters.append($0) }
    }
    func resumeCatalog() { let continuation = catalogContinuation; catalogContinuation = nil; continuation?.resume() }
    func resumeReceipts() { let continuation = receiptContinuation; receiptContinuation = nil; continuation?.resume() }
    func resumeMedia() { let continuation = mediaContinuation; mediaContinuation = nil; continuation?.resume() }
    func enqueueCatalogResponse(_ response: CloudHTTPResponse) { queuedCatalogResponses.append(response) }
    func enqueueReceiptResponse(_ response: Data) { queuedReceiptResponses.append(response) }

    private func suspendIfNeeded(catalog: Bool) async {
        if catalog, suspendCatalog {
            suspendCatalog = false
            await withCheckedContinuation { continuation in
                catalogContinuation = continuation
                let waiters = catalogWaiters
                catalogWaiters = []
                waiters.forEach { $0.resume() }
            }
            catalogContinuation = nil
        } else if !catalog, suspendReceipts {
            suspendReceipts = false
            await withCheckedContinuation { continuation in
                receiptContinuation = continuation
                let waiters = receiptWaiters
                receiptWaiters = []
                waiters.forEach { $0.resume() }
            }
            receiptContinuation = nil
        }
    }

    private func suspendMediaIfNeeded() async {
        guard suspendMedia else { return }
        suspendMedia = false
        await withCheckedContinuation { continuation in
            mediaContinuation = continuation
            let waiters = mediaWaiters
            mediaWaiters = []
            waiters.forEach { $0.resume() }
        }
        mediaContinuation = nil
    }

    private func mediaResponse(_ request: CloudHTTPRequest) throws -> CloudHTTPResponse {
        let body = try object(request.body)
        let range = request.headers.first(where: { $0.name.caseInsensitiveCompare("range") == .orderedSame })?.value ?? ""
        guard range.hasPrefix("bytes="),
              let dash = range.dropFirst(6).firstIndex(of: "-"),
              let start = Int(range.dropFirst(6).prefix(upTo: dash)),
              let end = Int(range.dropFirst(6).suffix(from: range.dropFirst(6).index(after: dash))),
              start >= 0, end >= start, end < fixture.bytes.count else {
            return CloudHTTPResponse(status: 416, body: Data())
        }
        let data = fixture.bytes.subdata(in: start..<(end + 1))
        let headers = [
            CloudHeader(name: "accept-ranges", value: "bytes"),
            CloudHeader(name: "content-length", value: String(data.count)),
            CloudHeader(name: "content-range", value: "bytes \(start)-\(end)/\(fixture.descriptor.byteCount)"),
            CloudHeader(name: "content-type", value: fixture.descriptor.mediaType),
            CloudHeader(name: "etag", value: fixture.descriptor.etag),
            CloudHeader(name: "x-wilted-episode-id", value: body["episodeID"] as! String),
            CloudHeader(name: "x-wilted-generation", value: String(fixture.descriptor.generation)),
            CloudHeader(name: "x-wilted-manifest-sha256", value: fixture.descriptor.manifestSHA256),
            CloudHeader(name: "x-wilted-revision-id", value: fixture.descriptor.revisionID.rawValue),
            CloudHeader(name: "x-wilted-sha256", value: fixture.descriptor.sha256),
        ]
        return CloudHTTPResponse(status: 206, body: data, headers: headers)
    }

    private func object(_ data: Data) throws -> [String: Any] {
        guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CloudSessionError.invalidResponse
        }
        return value
    }

    private func jsonResponse(_ object: [String: Any]) throws -> CloudHTTPResponse {
        CloudHTTPResponse(status: 200,
            body: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
    }
}

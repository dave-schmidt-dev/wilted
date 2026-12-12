import Foundation
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

@MainActor
final class LibraryCloudDeliveryTests: XCTestCase {
    func testDefaultPhoneModelKeepsLocalCloudDeliveryDisabled() async throws {
        let fixture = try LibraryViewFixture()
        defer { fixture.tearDown() }

        XCTAssertNil(fixture.model.cloudState.delivery)
        XCTAssertFalse(fixture.model.cloudState.isInjected)
        XCTAssertTrue(fixture.model.cloudSupplementalRows.isEmpty)
        XCTAssertTrue(fixture.model.cloudReadyItemIDs.isEmpty)
        await fixture.model.refreshCloudLarder()
        XCTAssertFalse(fixture.model.cloudState.refreshing)
        XCTAssertNil(fixture.model.cloudState.notice)
        XCTAssertFalse(fixture.model.cloudState.refreshQueued)
        XCTAssertNil(fixture.model.completionRestoreTarget)
    }

    func testCachedCatalogAndMediaReadAreLocalOnlyInLocalSessionMode() async throws {
        let scope = try PreparationAuthorityScope(ownerID: "synthetic-owner", projectID: "fixture-project",
            producerID: "fixture-mac", feedID: "fixture-feed", epoch: 0)
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("library-cloud-delivery-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let transport = LibraryCloudCountingTransport()
        let session = CloudSession(mode: .local, keyStore: LibraryCloudNoopKeyStore(),
            identityTokenStore: LibraryCloudNoIdentityStore(), transport: transport)
        let delivery = CloudDelivery(session: session, scope: scope, storageDirectory: scratch)
        let entryID = try ItemID(rawValue: "offline-fixture")
        let revisionID = try RevisionID(rawValue: "offline-revision")

        let catalog = try await delivery.cachedCatalog()
        let media = try await delivery.cachedMedia(entryID: entryID, revisionID: revisionID)

        XCTAssertEqual(catalog.scope, scope)
        XCTAssertTrue(catalog.entries.isEmpty)
        XCTAssertNil(media)
        let requestCount = await transport.requests
        XCTAssertEqual(requestCount, 0, "local cache reads never call the injected transport")
    }

    func testRefreshDuringActiveCloudPollRunsOneTrailingCatalogAndReceiptPass() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("library-cloud-refresh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "library-cloud-refresh-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let owner = "verified-library-owner"
        let scope = try PreparationAuthorityScope(ownerID: "synthetic-owner", projectID: "fixture-project",
            producerID: "fixture-mac", feedID: "fixture-feed", epoch: 0)
        let probe = LibraryCloudRefreshProbe()
        let session = CloudSession(mode: .synthetic, keyStore: LibraryCloudNoopKeyStore(),
            identityTokenStore: LibraryCloudFixtureIdentityStore(), transport: probe)
        let delivery = CloudDelivery(session: session, scope: scope,
            storageDirectory: root.appendingPathComponent("cloud-delivery", isDirectory: true))
        let libraryServer = InMemoryLibraryServer(writerDeviceID: "mac")
        let libraryTransport = InMemoryLibraryTransport(
            deviceID: "phone", server: libraryServer, verifiedOwnerToken: owner)
        let model = LibraryAppModel(
            transport: libraryTransport, store: FileLibraryStore(url: root.appendingPathComponent("mirror.json")),
            deviceID: "phone", cloudDelivery: delivery,
            cloudOwnerBinding: LibraryCloudOwnerBinding(libraryOwnerToken: owner, scope: scope),
            cloudMediaCache: FileMediaCache(rootURL: root.appendingPathComponent("host-cache")),
            cloudStateURL: root.appendingPathComponent("host-state.json"), preferences: defaults)

        await model.refresh()
        for _ in 0..<500 {
            if await probe.requestCount >= 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let firstRequestCount = await probe.requestCount
        XCTAssertEqual(firstRequestCount, 1, "the first cloud catalog request is held in flight")
        XCTAssertTrue(model.cloudState.refreshing)
        await model.refreshCloudLarder()
        XCTAssertTrue(model.cloudState.refreshQueued, "a second caller is retained for one trailing pass")

        await probe.releaseFirstRequest()
        for _ in 0..<500 {
            if await probe.requestCount >= 3 && !model.cloudState.refreshing { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let paths = await probe.capturedPaths()
        XCTAssertEqual(paths.filter { $0 == "/v1/catalog" }.count, 2)
        XCTAssertEqual(paths.filter { $0 == "/v1/receipts" }.count, 1)
        XCTAssertFalse(model.cloudState.refreshing)
        XCTAssertFalse(model.cloudState.refreshQueued)
        XCTAssertNil(model.cloudState.notice, "the trailing pass clears the first poll's offline notice")
    }
}

private struct LibraryCloudFixtureIdentityStore: CloudIdentityTokenStore {
    func loadIdentityToken() throws -> String? { "fixture-token" }
}

private actor LibraryCloudRefreshProbe: CloudRequestTransport {
    private var paths: [String] = []
    private var firstResponse: CheckedContinuation<CloudHTTPResponse, Never>?

    var requestCount: Int { paths.count }

    func send(_ request: CloudHTTPRequest) async throws -> CloudHTTPResponse {
        paths.append(request.path)
        if paths.count == 1 {
            return await withCheckedContinuation { continuation in
                firstResponse = continuation
            }
        }
        if request.path == "/v1/catalog" {
            return CloudHTTPResponse(status: 200, body: Data(#"{"protocolVersion":1,"resetRequired":true,"snapshotSequence":0,"nextCursor":0,"nextEpisodeID":null,"complete":true,"episodes":[],"changes":[]}"#.utf8))
        }
        if request.path == "/v1/receipts" {
            return CloudHTTPResponse(status: 200, body: Data(#"{"protocolVersion":1,"highWater":0,"nextCursor":0,"complete":true,"receipts":[]}"#.utf8))
        }
        return CloudHTTPResponse(status: 404, body: Data())
    }

    func capturedPaths() -> [String] { paths }

    func releaseFirstRequest() {
        firstResponse?.resume(returning: CloudHTTPResponse(status: 503, body: Data()))
        firstResponse = nil
    }
}

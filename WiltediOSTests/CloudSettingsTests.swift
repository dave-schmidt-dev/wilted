import Foundation
import SwiftUI
import XCTest
import WiltedDomain
import WiltedLibrary
@testable import WiltediOS

@MainActor
final class CloudSettingsTests: XCTestCase {
    func testUninjectedPhoneShowsLocalOnMacWithoutRefreshAction() throws {
        let fixture = try LibraryViewFixture()
        defer { fixture.tearDown() }

        let model = fixture.model
        XCTAssertNil(model.cloudState.delivery)
        XCTAssertEqual(model.cloudPreparationSettingsSummary.phase, .unavailable)
        XCTAssertFalse(model.canRefreshCloudPreparationSettings)

        for scheme in [ColorScheme.light, .dark] {
            let capture = try PhoneLayoutCapture(
                LibraryCloudSettingsView(model: model), width: 360, scheme: scheme
            )
            let text = capture.text.joined(separator: " ")
            XCTAssertTrue(text.contains("Your Mac prepares episodes locally."), text)
            XCTAssertTrue(text.contains("Cloud setup is unavailable on this phone."), text)
            XCTAssertFalse(text.contains("Refresh cloud status"), text)
            XCTAssertFalse(text.contains("https://"), text)
        }
    }

    func testCachedCatalogAndInjectedDeliveryDoNotProveActiveOwnership() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("library-cloud-settings-\(UUID().uuidString.lowercased())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaultsName = "library-cloud-settings-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsName)!
        defer { defaults.removePersistentDomain(forName: defaultsName) }

        let feedID = try ItemID(rawValue: "settings-feed")
        let scope = try PreparationAuthorityScope(
            ownerID: "settings-owner", projectID: "settings-project", producerID: "settings-mac",
            feedID: feedID.rawValue, epoch: 1
        )
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let mirrorTransport = InMemoryLibraryTransport(
            deviceID: "phone", server: server, verifiedOwnerToken: "settings-owner"
        )
        let session = CloudSession(
            mode: .synthetic, keyStore: LibraryCloudNoopKeyStore(),
            identityTokenStore: LibraryCloudNoIdentityStore(), transport: LibraryCloudCountingTransport()
        )
        let delivery = CloudDelivery(
            session: session, scope: scope,
            storageDirectory: root.appendingPathComponent("cloud-delivery", isDirectory: true)
        )
        let binding = LibraryCloudOwnerBinding(libraryOwnerToken: "settings-owner", scope: scope)
        let model = LibraryAppModel(
            transport: mirrorTransport, store: FileLibraryStore(url: root.appendingPathComponent("mirror.json")),
            deviceID: "phone", cloudDelivery: delivery, cloudOwnerBinding: binding,
            cloudMediaCache: FileMediaCache(rootURL: root.appendingPathComponent("cloud-cache")),
            cloudStateURL: root.appendingPathComponent("cloud-state.json"), preferences: defaults
        )
        model.cloudState.catalog = CloudCatalogSnapshot(
            scope: scope, entries: [], cursor: CloudCatalogCursor(), resetRequired: true
        )

        XCTAssertTrue(model.cloudState.isInjected)
        XCTAssertNil(model.cloudState.livePreparationSettingsScope)
        XCTAssertEqual(model.cloudPreparationSettingsSummary.phase, .cloudUnverified)
        XCTAssertFalse(model.canRefreshCloudPreparationSettings,
                       "a cached projection without a current owner binding has no refresh action")
        XCTAssertFalse(model.cloudPreparationSettingsSummary.statusLine.contains("active"))
    }

    func testLiveCatalogKeepsSettingsVerifiedWhenReceiptRefreshFails() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cloud-settings-receipt-failure-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let defaultsName = "cloud-settings-receipt-failure-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsName)!
        defer { defaults.removePersistentDomain(forName: defaultsName) }

        let owner = "settings-owner"
        let scope = try PreparationAuthorityScope(
            ownerID: "settings-cloud-owner", projectID: "settings-project", producerID: "settings-mac",
            feedID: "settings-feed", epoch: 1
        )
        let episode = try CloudJourneyEpisode(rawID: "settings-ready-episode")
        let key = CloudJourneyDeviceKey()
        let server = CloudJourneyTransport(scope: scope, episodes: [episode], signingPublicKey: key.publicKeyBytes)
        let cloudTransport = CatalogThenReceiptFailureTransport(server: server)
        let session = CloudSession(
            mode: .synthetic, keyStore: key, identityTokenStore: CloudJourneyIdentity(), transport: cloudTransport
        )
        let delivery = CloudDelivery(
            session: session, scope: scope,
            storageDirectory: root.appendingPathComponent("delivery", isDirectory: true)
        )
        let libraryServer = InMemoryLibraryServer(writerDeviceID: "mac")
        let libraryTransport = InMemoryLibraryTransport(
            deviceID: "synthetic-iphone", server: libraryServer, verifiedOwnerToken: owner
        )
        let store = FileLibraryStore(url: root.appendingPathComponent("mirror.json"))
        try await PreparedMediaFixture.bootstrap(store, transport: libraryTransport)
        let binding = LibraryCloudOwnerBinding(libraryOwnerToken: owner, scope: scope)
        let model = LibraryAppModel(
            transport: libraryTransport, store: store, deviceID: "synthetic-iphone",
            mediaCache: FileMediaCache(rootURL: root.appendingPathComponent("local-media")),
            cloudDelivery: delivery, cloudOwnerBinding: binding,
            cloudMediaCache: FileMediaCache(rootURL: root.appendingPathComponent("cloud-media")),
            cloudStateURL: root.appendingPathComponent("cloud-state.json"), preferences: defaults
        )
        await model.loadLocalState()
        let offlineNotice = "Cloud episodes could not be refreshed. Downloaded audio stays available offline."
        await server.setOnline(false)
        await model.refreshCloudLarder()
        XCTAssertEqual(model.cloudState.notice, offlineNotice)
        XCTAssertEqual(model.cloudPreparationSettingsSummary.phase, .cloudUnverified)

        await server.setOnline(true)
        await model.refreshCloudLarder()

        XCTAssertEqual(model.cloudState.catalog?.entries.map(\.entryID), [episode.id])
        XCTAssertEqual(model.cloudState.catalog?.entries.first?.state, .ready)
        XCTAssertEqual(model.cloudState.livePreparationSettingsScope, scope)
        XCTAssertEqual(model.cloudPreparationSettingsSummary.phase, .cloudConnected)
        XCTAssertEqual(
            model.cloudState.notice,
            "Cloud status was refreshed, but episode action status may be out of date. Try refreshing again."
        )
        XCTAssertTrue(model.cloudState.downloadJobs.isEmpty)
        await server.setOnline(false)
        await model.refreshCloudLarder()
        XCTAssertEqual(model.cloudState.notice, offlineNotice)
        XCTAssertEqual(model.cloudPreparationSettingsSummary.phase, .cloudUnverified)
        XCTAssertNil(model.cloudState.livePreparationSettingsScope)
        let paths = await cloudTransport.capturedPaths()
        XCTAssertEqual(paths, ["/v1/catalog", "/v1/catalog", "/v1/receipts", "/v1/catalog"])
        XCTAssertFalse(paths.contains("/v1/media"), "refreshing catalog metadata never downloads episode media")
    }
}

private actor CatalogThenReceiptFailureTransport: CloudRequestTransport {
    private let server: CloudJourneyTransport
    private var paths: [String] = []

    init(server: CloudJourneyTransport) { self.server = server }

    func capturedPaths() -> [String] { paths }

    func send(_ request: CloudHTTPRequest) async throws -> CloudHTTPResponse {
        paths.append(request.path)
        if request.path == "/v1/receipts" { return CloudHTTPResponse(status: 503, body: Data()) }
        return try await server.send(request)
    }
}

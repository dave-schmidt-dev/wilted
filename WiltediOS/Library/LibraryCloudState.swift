import CryptoKit
import Combine
import Foundation
import WiltedDomain
import WiltedLibrary

/// Binds one cloud scope to the active iPhone library owner at pairing time.
/// The two owner identifiers deliberately remain separate identities.
struct LibraryCloudOwnerBinding: Equatable, Sendable {
    let libraryOwnerToken: String
    let scope: PreparationAuthorityScope

    init(libraryOwnerToken: String, scope: PreparationAuthorityScope) {
        self.libraryOwnerToken = libraryOwnerToken
        self.scope = scope
    }
}

/// One listener-authorized cloud download to resume after process termination.
struct LibraryCloudDownloadJob: Codable, Equatable, Sendable {
    let entryID: ItemID
    let revisionID: RevisionID
    let scopeKey: String
    let requestedAt: Date
}

/// Atomic host-side retry state. The media and intent bytes remain in their owning stores.
struct LibraryCloudDownloadStore: Sendable {
    static let version = 1

    struct Saved: Codable, Equatable, Sendable {
        var version = LibraryCloudDownloadStore.version
        let ownerFingerprint: String
        let scopeKey: String
        var jobs: [LibraryCloudDownloadJob]
    }

    enum Loaded: Equatable, Sendable {
        case empty
        case saved(Saved)
        case unreadable
    }

    let url: URL?

    func load(ownerToken: String, scopeKey: String) -> Loaded {
        guard let url else { return .empty }
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch { return FileManager.default.fileExists(atPath: url.path) ? .unreadable : .empty }
        guard let saved = try? JSONDecoder().decode(Saved.self, from: data),
              saved.version == Self.version, saved.ownerFingerprint == Self.ownerFingerprint(ownerToken),
              saved.scopeKey == scopeKey,
              saved.jobs.allSatisfy({ $0.scopeKey == scopeKey }),
              Set(saved.jobs.map(\.entryID)).count == saved.jobs.count else { return .unreadable }
        return .saved(saved)
    }

    func save(jobs: [LibraryCloudDownloadJob], ownerToken: String, scopeKey: String) throws {
        guard let url else { throw CocoaError(.fileWriteUnknown) }
        let saved = Saved(ownerFingerprint: Self.ownerFingerprint(ownerToken), scopeKey: scopeKey,
                          jobs: jobs.sorted { $0.entryID.rawValue < $1.entryID.rawValue })
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(saved).write(to: url, options: [.atomic, LibraryFileProtection.writingOption])
    }

    static func ownerFingerprint(_ ownerToken: String) -> String {
        SHA256.hash(data: Data(ownerToken.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// The iOS host state for one injected cloud feed. CloudDelivery owns its cursor, receipts and
/// durable intents; this object owns only the host projection and explicit download jobs.
@MainActor
final class LibraryCloudState: ObservableObject {
    let delivery: CloudDelivery?
    let ownerBinding: LibraryCloudOwnerBinding?
    let mediaCache: (any LibraryMediaCache)?
    let downloadStore: LibraryCloudDownloadStore

    var catalog: CloudCatalogSnapshot? { didSet { hiddenProjection = nil } }
    var downloadJobs: [ItemID: LibraryCloudDownloadJob] = [:]
    var pendingIntents: [ItemID: CloudListenerIntent] = [:]
    /// CloudDelivery returns its durable outbox in enqueue order. Keep that order for the shared fold.
    private(set) var pendingIntentOrder: [CloudListenerIntent] = [] {
        didSet { hiddenProjection = nil }
    }
    var receipts: [CloudOperationID: CloudIntentReceipt] = [:] { didSet { hiddenProjection = nil } }
    var decisionNotices: [ItemID: String] = [:]
    @Published var notice: String?
    @Published var refreshing = false
    /// The scope whose catalog passed a live, owner-bound refresh in this process.
    /// Disk-restored catalogs never populate this value.
    var livePreparationSettingsScope: PreparationAuthorityScope?
    var refreshQueued = false
    var unreadableJobs = false
    private var hiddenProjection: Set<ItemID>?

    init(delivery: CloudDelivery?, ownerBinding: LibraryCloudOwnerBinding?,
         mediaCache: (any LibraryMediaCache)?, storeURL: URL) {
        self.delivery = delivery
        self.ownerBinding = ownerBinding
        self.mediaCache = mediaCache
        self.downloadStore = LibraryCloudDownloadStore(url: delivery == nil ? nil : storeURL)
    }

    var isInjected: Bool { delivery != nil && ownerBinding != nil && mediaCache != nil }

    static func localCompletionRestoreTarget(_ candidate: ItemID?, cloudOnly: Bool) -> ItemID? {
        guard !cloudOnly else { return nil }
        return candidate
    }

    func isBound(to libraryOwner: String, delivery: CloudDelivery) -> Bool {
        guard let ownerBinding else { return false }
        return isInjected && ownerBinding.libraryOwnerToken == libraryOwner
            && ownerBinding.scope == delivery.scope && delivery.scope == self.delivery?.scope
    }

    func managedItem(_ entryID: ItemID) -> CloudCatalogItem? {
        catalog?.entries.first { $0.entryID == entryID }
    }

    static func requiresPreparationWithdrawal(previous: CloudCatalogItem,
                                              current: CloudCatalogItem?, resetRequired: Bool) -> Bool {
        guard let current else { return resetRequired }
        return current.isTombstone || current.state == .completed || current.state == .removed
            || (previous.revisionID != nil && current.revisionID != previous.revisionID)
    }

    var readyItemIDs: Set<ItemID> {
        guard let catalog else { return [] }
        let hidden = hiddenCloudEntryIDs
        return Set(catalog.orderedEntries.compactMap { item in
            guard item.state == .ready, !item.isTombstone,
                  !hidden.contains(item.entryID)
            else { return nil }
            return item.entryID
        })
    }

    var hiddenCloudEntryIDs: Set<ItemID> {
        if let hiddenProjection { return hiddenProjection }
        guard let catalog else { return [] }
        let hidden = catalog.hiddenEntryIDs(receipts: Array(receipts.values), pending: pendingIntentOrder)
        hiddenProjection = hidden
        return hidden
    }

    func hiddenByCloudOutcome(_ entryID: ItemID) -> Bool {
        hiddenCloudEntryIDs.contains(entryID)
    }

    func replacePendingIntents(_ intents: [CloudListenerIntent]) {
        pendingIntentOrder = intents
        pendingIntents = Dictionary(intents.map { ($0.entryID, $0) },
            uniquingKeysWith: { _, newest in newest })
    }

    func appendPendingIntent(_ intent: CloudListenerIntent) {
        if !pendingIntentOrder.contains(where: { $0.operationID == intent.operationID }) {
            pendingIntentOrder.append(intent)
        }
        pendingIntents[intent.entryID] = intent
    }

    func removePendingIntent(operationID: CloudOperationID) {
        pendingIntentOrder.removeAll { $0.operationID == operationID }
        pendingIntents = Dictionary(pendingIntentOrder.map { ($0.entryID, $0) },
            uniquingKeysWith: { _, newest in newest })
    }

    func loadDownloadJobs(ownerToken: String, scopeKey: String) {
        switch downloadStore.load(ownerToken: ownerToken, scopeKey: scopeKey) {
        case .empty:
            downloadJobs = [:]
        case let .saved(saved):
            downloadJobs = Dictionary(saved.jobs.map { ($0.entryID, $0) }, uniquingKeysWith: { _, latest in latest })
        case .unreadable:
            downloadJobs = [:]
            unreadableJobs = true
        }
    }

    func persistDownloadJobs(ownerToken: String, scopeKey: String) throws {
        try downloadStore.save(jobs: Array(downloadJobs.values), ownerToken: ownerToken, scopeKey: scopeKey)
    }
}

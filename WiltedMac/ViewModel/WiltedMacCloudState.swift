import Foundation
import WiltedDomain
import WiltedLibrary

#if canImport(WiltedProducer)

struct WiltedMacCloudRevisionKey: Hashable, Sendable {
    let entryID: ItemID
    let revisionID: RevisionID

    init(_ entryID: ItemID, _ revisionID: RevisionID) {
        self.entryID = entryID
        self.revisionID = revisionID
    }

    var storageKey: String { "\(entryID.rawValue)|\(revisionID.rawValue)" }
}

struct WiltedMacCloudDownloadProgress: Equatable, Sendable {
    var receivedBytes: Int64
    var totalBytes: Int64
}

struct WiltedMacCloudPreparationSettingsProof: Equatable, Sendable {
    let scope: PreparationAuthorityScope
    let journalID: String
    let generation: Int64
}

struct WiltedMacCloudState {
    var delivery: CloudDelivery?
    var deliveryFactory: (@Sendable (PreparationAuthorityScope) -> CloudDelivery?)?
    var catalog: CloudCatalogSnapshot?
    var larderRows: [String: WiltedMacEpisode] = [:]
    var cachedMedia: [WiltedMacCloudRevisionKey: CloudCachedMedia] = [:]
    var downloadProgress: [String: WiltedMacCloudDownloadProgress] = [:]
    var downloadTokens: [String: UUID] = [:]
    var hiddenEpisodeIDs: Set<String> = []
    var receiptSnapshot: CloudReceiptSnapshot?
    var operationMessage: String?
    var catalogMessage: String?
    var downloadTasks: [String: Task<Void, Never>] = [:]
    var authorityScope: PreparationAuthorityScope?
    var handbackDelivery: CloudDelivery?
    var handbackSnapshot: CloudHandbackSnapshot?
    var handbackAuthority: PreparationAuthoritySnapshot?
    var uncachedHandbackIDs: Set<String> = []
    var preparationSettingsSummary = CloudPreparationSettingsSummary(
        phase: .checking
    )
    var preparationSettingsIsChecking = false
    var preparationSettingsInjection: WiltedMacCloudSettingsInjection?
    var preparationSettingsFailure: String?
    var preparationSettingsCurrentFeedID: ItemID?
    var preparationSettingsCurrentScope: PreparationAuthorityScope?
    var preparationSettingsVerifiedAuthority: WiltedMacCloudPreparationSettingsProof?
}

actor WiltedMacCloudHandbackCapture {
    struct Value: Sendable {
        let delivery: CloudDelivery
        let handback: CloudHandbackSnapshot
        let authority: PreparationAuthoritySnapshot
    }

    private var value: Value?

    func store(delivery: CloudDelivery, handback: CloudHandbackSnapshot,
               authority: PreparationAuthoritySnapshot) {
        value = Value(delivery: delivery, handback: handback, authority: authority)
    }

    func take() -> Value? {
        defer { value = nil }
        return value
    }
}

extension WiltedMacModel {
    var cloudDelivery: CloudDelivery? {
        get { cloudState.delivery }
        set { cloudState.delivery = newValue }
    }
    var cloudDeliveryFactory: (@Sendable (PreparationAuthorityScope) -> CloudDelivery?)? {
        get { cloudState.deliveryFactory }
        set { cloudState.deliveryFactory = newValue }
    }
    var cloudCatalogSnapshot: CloudCatalogSnapshot? {
        get { cloudState.catalog }
        set { cloudState.catalog = newValue }
    }
    var cloudLarderRows: [String: WiltedMacEpisode] {
        get { cloudState.larderRows }
        set { cloudState.larderRows = newValue }
    }
    var cloudCachedMedia: [WiltedMacCloudRevisionKey: CloudCachedMedia] {
        get { cloudState.cachedMedia }
        set { cloudState.cachedMedia = newValue }
    }
    var cloudDownloadProgress: [String: WiltedMacCloudDownloadProgress] {
        get { cloudState.downloadProgress }
        set { cloudState.downloadProgress = newValue }
    }
    var cloudDownloadTokens: [String: UUID] {
        get { cloudState.downloadTokens }
        set { cloudState.downloadTokens = newValue }
    }
    var cloudHiddenEpisodeIDs: Set<String> {
        get { cloudState.hiddenEpisodeIDs }
        set { cloudState.hiddenEpisodeIDs = newValue }
    }
    var cloudReceiptSnapshot: CloudReceiptSnapshot? {
        get { cloudState.receiptSnapshot }
        set { cloudState.receiptSnapshot = newValue }
    }
    var cloudOperationMessage: String? {
        get { cloudState.operationMessage ?? cloudHandbackInstruction }
        set { cloudState.operationMessage = newValue }
    }

    /// Follow the Local row as the user downloads, prepares or removes it.
    /// A transfer warning takes priority, and a separate Undo stays available.
    var cloudHandbackInstruction: String? {
        guard cloudAuthorityScope == nil, !cloudState.uncachedHandbackIDs.isEmpty,
              let row = episodes.first(where: {
                  cloudState.uncachedHandbackIDs.contains($0.id)
                      && !hiddenEpisodeIDs.contains($0.id) && $0.removalKind == nil && $0.retiredAt == nil
                      && !$0.downloadState.isInFlight && !$0.preparationState.isRunning && !$0.preparationState.isPrepared
              }) else { return nil }
        if row.possibleDuplicateOf != nil {
            return "Resolve the possible duplicate for \(row.title) before continuing."
        }
        return row.downloadState == .completed
            ? Self.cloudHandbackPrepareInstruction(row.title)
            : "Cloud audio for \(row.title) isn't on this Mac. Choose Download, then Prepare in its Local row."
    }

    static func cloudHandbackPrepareInstruction(_ title: String) -> String {
        "Local audio is ready for \(title). Choose Prepare in its row to continue."
    }
    var cloudCatalogMessage: String? {
        get { cloudState.catalogMessage }
        set { cloudState.catalogMessage = newValue }
    }
    var cloudDownloadTasks: [String: Task<Void, Never>] {
        get { cloudState.downloadTasks }
        set { cloudState.downloadTasks = newValue }
    }
    var cloudAuthorityScope: PreparationAuthorityScope? {
        get { cloudState.authorityScope }
        set { cloudState.authorityScope = newValue }
    }
    var cloudHandbackDelivery: CloudDelivery? {
        get { cloudState.handbackDelivery }
        set { cloudState.handbackDelivery = newValue }
    }
    var cloudHandbackSnapshot: CloudHandbackSnapshot? {
        get { cloudState.handbackSnapshot }
        set { cloudState.handbackSnapshot = newValue }
    }
    var cloudHandbackAuthority: PreparationAuthoritySnapshot? {
        get { cloudState.handbackAuthority }
        set { cloudState.handbackAuthority = newValue }
    }
}

#endif

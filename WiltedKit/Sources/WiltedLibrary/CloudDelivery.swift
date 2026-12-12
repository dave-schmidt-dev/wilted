import Foundation
import WiltedDomain

struct CloudPresentationMediaLookup: Sendable {
    let media: CloudCachedMedia?
    let reusedVerifiedIdentity: Bool
}

/// Scoped, durable client for the supplemental Larder and verified on-demand media.
public actor CloudDelivery {
    public nonisolated let scope: PreparationAuthorityScope
    public nonisolated let cacheScopeKey: String

    private let client: CloudLibraryClient
    private let persistence: CloudCatalogStore
    private let mediaCache: CloudMediaCache
    private var state: CloudDeliveryState?
    private var catalogRefreshActive = false
    private var receiptRefreshActive = false
    private var intentDeliveryActive = false
    private var activeDownloads: Set<String> = []
    private var verifiedMediaIdentities: [String: CloudMediaFileIdentity] = [:]

    public init(session: CloudSession, scope: PreparationAuthorityScope, storageDirectory: URL) {
        self.scope = scope
        self.cacheScopeKey = scope.cloudCacheScopeKey
        self.client = CloudLibraryClient(session: session)
        let store = CloudCatalogStore(storageDirectory: storageDirectory, scope: scope)
        self.persistence = store
        self.mediaCache = CloudMediaCache(store: store)
    }

    /// Returns the last committed projection without reading credentials or making a request.
    public func cachedCatalog() throws -> CloudCatalogSnapshot {
        catalogSnapshot(try loadState())
    }

    /// Fetches deltas or a pinned reset and commits each cursor with its matching catalog change.
    public func refreshCatalog() async throws -> CloudCatalogSnapshot {
        guard !catalogRefreshActive else { throw CloudDeliveryError.operationInProgress }
        catalogRefreshActive = true
        defer { catalogRefreshActive = false }
        var current = try loadState()
        let startingCursor = current.catalogCursor.afterSequence
        var page = try await client.catalogPage(scope: scope, afterSequence: startingCursor,
            snapshotSequence: nil, afterEpisodeID: nil)
        current = try loadState()
        guard current.catalogCursor.afterSequence == startingCursor else {
            throw CloudDeliveryError.catalogChangedDuringRequest
        }

        if page.resetRequired {
            guard let snapshotSequence = page.snapshotSequence else { throw CloudSessionError.invalidResponse }
            var rows = page.episodes
            var afterID = page.nextEpisodeID
            var lastEpisodeID: String?
            while !page.complete {
                try Task.checkCancellation()
                guard let requestedID = afterID else { throw CloudSessionError.invalidResponse }
                if let lastEpisodeID, requestedID <= lastEpisodeID { throw CloudSessionError.invalidResponse }
                page = try await client.catalogPage(scope: scope,
                    afterSequence: startingCursor,
                    snapshotSequence: snapshotSequence, afterEpisodeID: requestedID)
                current = try loadState()
                guard current.catalogCursor.afterSequence == startingCursor else {
                    throw CloudDeliveryError.catalogChangedDuringRequest
                }
                guard page.resetRequired, page.snapshotSequence == snapshotSequence else {
                    throw CloudSessionError.invalidResponse
                }
                rows.append(contentsOf: page.episodes)
                lastEpisodeID = requestedID
                afterID = page.nextEpisodeID
            }
            guard page.nextCursor == snapshotSequence,
                  Set(rows.map(\.entryID)).count == rows.count else { throw CloudSessionError.invalidResponse }
            current = try loadState()
            guard current.catalogCursor.afterSequence == startingCursor else {
                throw CloudDeliveryError.catalogChangedDuringRequest
            }
            for item in rows {
                if let prior = current.catalogEntries.first(where: { $0.entryID == item.entryID }),
                   prior.revisionID != nil, prior.revisionID == item.revisionID,
                   prior.revision != item.revision {
                    throw CloudMediaError.invalidDescriptor
                }
            }
            current.catalogEntries = rows
            current.catalogCursor = CloudCatalogCursor(afterSequence: snapshotSequence)
            current.catalogResetRequired = true
            try save(current)
            return catalogSnapshot(current)
        }

        while true {
            guard !page.resetRequired, let cursor = page.nextCursor else {
                throw CloudSessionError.invalidResponse
            }
            guard page.complete || cursor > current.catalogCursor.afterSequence else {
                throw CloudSessionError.invalidResponse
            }
            current.catalogEntries = try Self.applying(page.changes, to: current.catalogEntries)
            current.catalogCursor = CloudCatalogCursor(afterSequence: cursor)
            current.catalogResetRequired = false
            try save(current)
            if page.complete { break }
            try Task.checkCancellation()
            let requestedCursor = current.catalogCursor.afterSequence
            page = try await client.catalogPage(scope: scope,
                afterSequence: requestedCursor, snapshotSequence: nil, afterEpisodeID: nil)
            current = try loadState()
            guard current.catalogCursor.afterSequence == requestedCursor else {
                throw CloudDeliveryError.catalogChangedDuringRequest
            }
            if !page.complete, page.nextCursor.map({ $0 > requestedCursor }) != true {
                throw CloudSessionError.invalidResponse
            }
        }
        return catalogSnapshot(current)
    }

    /// Returns a cache file only when its current catalog descriptor and bytes still agree.
    public func cachedMedia(entryID: ItemID, revisionID: RevisionID) throws -> CloudCachedMedia? {
        let current = try loadState()
        guard let item = current.catalogEntries.first(where: { $0.entryID == entryID }),
              item.state == .ready, let descriptor = item.revision,
              descriptor.revisionID == revisionID else {
            verifiedMediaIdentities.removeValue(forKey: CloudDeliveryState.progressKey(entryID, revisionID))
            return nil
        }
        return try verifyCachedMedia(entryID: entryID, descriptor: descriptor)
    }

    /// Returns a prior presentation value only when the exact ready descriptor and
    /// unchanged file identity still match a verification performed by this actor.
    /// A missing prior verification (including after relaunch) performs a full digest read.
    public func presentationCachedMedia(entryID: ItemID, revisionID: RevisionID,
                                        reusing prior: CloudCachedMedia?) throws -> CloudCachedMedia? {
        try presentationMediaLookup(entryID: entryID, revisionID: revisionID,
                                    reusing: prior).media
    }

    func presentationMediaLookup(entryID: ItemID, revisionID: RevisionID,
                                 reusing prior: CloudCachedMedia?) throws -> CloudPresentationMediaLookup {
        let key = CloudDeliveryState.progressKey(entryID, revisionID)
        let current = try loadState()
        guard let item = current.catalogEntries.first(where: { $0.entryID == entryID }),
              item.state == .ready, let descriptor = item.revision,
              descriptor.revisionID == revisionID else {
            verifiedMediaIdentities.removeValue(forKey: key)
            return CloudPresentationMediaLookup(media: nil, reusedVerifiedIdentity: false)
        }

        let identity = try mediaCache.fileIdentity(entryID: entryID, descriptor: descriptor)
        if let prior, prior.scope == scope, prior.entryID == entryID, prior.revisionID == revisionID,
           CloudCachedMedia(scope: scope, entryID: entryID, descriptor: descriptor,
                            fileURL: prior.fileURL) == prior,
           let identity, identity.path == prior.fileURL.standardizedFileURL.path,
           verifiedMediaIdentities[key] == identity,
           try mediaCache.fileIdentity(entryID: entryID, descriptor: descriptor) == identity {
            return CloudPresentationMediaLookup(media: prior, reusedVerifiedIdentity: true)
        }

        verifiedMediaIdentities.removeValue(forKey: key)
        let media = try verifyCachedMedia(entryID: entryID, descriptor: descriptor)
        return CloudPresentationMediaLookup(media: media, reusedVerifiedIdentity: false)
    }

    /// Downloads one exact revision in signed bounded ranges and atomically installs verified bytes.
    /// Cancel the calling task to discard its partial file.
    public func download(entryID: ItemID, revisionID: RevisionID,
                         progress: (@Sendable (CloudMediaTransferProgress) -> Void)? = nil) async throws -> CloudCachedMedia {
        let current = try loadState()
        guard let item = current.catalogEntries.first(where: { $0.entryID == entryID }),
              item.state == .ready, let descriptor = item.revision,
              descriptor.revisionID == revisionID else { throw CloudMediaError.missingCatalogRevision }
        let key = CloudDeliveryState.progressKey(entryID, revisionID)
        guard !activeDownloads.contains(key) else { throw CloudDeliveryError.operationInProgress }
        activeDownloads.insert(key)
        defer { activeDownloads.remove(key) }
        let transfer = CloudMediaTransfer(client: client, cache: mediaCache)
        let media = try await transfer.download(scope: scope, entryID: entryID, descriptor: descriptor,
            progress: progress,
            isCurrent: { [weak self] in await self?.hasCurrentRevision(entryID, descriptor) ?? false },
            install: { [weak self] temporary in
                guard let self else { throw CloudMediaError.staleRevision }
                return try await self.installIfCurrent(temporary, entryID: entryID,
                                                       descriptor: descriptor)
            })
        verifiedMediaIdentities[key] = try mediaCache.fileIdentity(entryID: entryID,
                                                                   descriptor: descriptor)
        return media
    }

    private func verifyCachedMedia(entryID: ItemID,
                                   descriptor: CloudRevisionDescriptor) throws -> CloudCachedMedia? {
        let key = CloudDeliveryState.progressKey(entryID, descriptor.revisionID)
        let before = try mediaCache.fileIdentity(entryID: entryID, descriptor: descriptor)
        guard let before, let media = try mediaCache.cached(scope: scope, entryID: entryID,
                                                             descriptor: descriptor),
              try mediaCache.fileIdentity(entryID: entryID, descriptor: descriptor) == before else {
            verifiedMediaIdentities.removeValue(forKey: key)
            return nil
        }
        verifiedMediaIdentities[key] = before
        return media
    }

    /// Persists a listener action before its row is hidden; sending is a separate explicit step.
    @discardableResult
    public func queueIntent(_ intent: CloudListenerIntent) throws -> CloudOperationID {
        guard intent.scope == scope else { throw CloudDeliveryError.scopeMismatch }
        var current = try loadState()
        guard let item = current.catalogEntries.first(where: { $0.entryID == intent.entryID }) else {
            throw CloudDeliveryError.unknownCatalogItem
        }
        if item.state == .ready || item.state == .present || item.state == .held {
            guard item.revisionID == intent.revisionID || intent.kind == .restore else {
                throw CloudDeliveryError.revisionMismatch
            }
        }
        let key = intent.operationID.rawValue
        if let existing = current.pendingIntents[key] {
            guard existing == intent else { throw CloudDeliveryError.operationIDConflict }
            return intent.operationID
        }
        if let receipt = current.receipts[key] {
            guard receipt.entryID == intent.entryID, receipt.revisionID == intent.revisionID,
                  receipt.kind == intent.kind, receipt.expectedEpoch == intent.expectedEpoch else {
                throw CloudDeliveryError.operationIDConflict
            }
            return intent.operationID
        }
        current.pendingIntents[key] = intent
        current.outboxOrder.append(key)
        try save(current)
        return intent.operationID
    }

    public func pendingIntents() throws -> [CloudListenerIntent] {
        let current = try loadState()
        return current.outboxOrder.compactMap { current.pendingIntents[$0] }
    }

    /// Sends queued operations sequentially; only a durable server receipt removes an outbox row.
    @discardableResult
    public func deliverPendingIntents() async throws -> [CloudIntentReceipt] {
        guard !intentDeliveryActive else { throw CloudDeliveryError.operationInProgress }
        intentDeliveryActive = true
        defer { intentDeliveryActive = false }
        var current = try loadState()
        let pending = current.outboxOrder.compactMap { current.pendingIntents[$0] }
        for intent in pending {
            try Task.checkCancellation()
            let receipt = try await client.submit(intent, using: scope)
            current = try loadState()
            guard Self.matches(receipt, intent: intent) else {
                throw CloudDeliveryError.operationIDConflict
            }
            if let existing = current.receipts[receipt.operationID.rawValue],
               !Self.sameOperation(existing, receipt) {
                throw CloudDeliveryError.operationIDConflict
            }
            current.receipts[receipt.operationID.rawValue] = Self.newerReceipt(
                receipt, than: current.receipts[receipt.operationID.rawValue])
            if let queued = current.pendingIntents[receipt.operationID.rawValue],
               !Self.matches(receipt, intent: queued) {
                throw CloudDeliveryError.operationIDConflict
            }
            current.pendingIntents.removeValue(forKey: receipt.operationID.rawValue)
            current.outboxOrder.removeAll { $0 == receipt.operationID.rawValue }
            try save(current)
        }
        return current.receipts.values.sorted { $0.serverSequence < $1.serverSequence }
    }

    public func cachedReceipts() throws -> CloudReceiptSnapshot { receiptSnapshot(try loadState()) }

    /// Pages and durably merges receipts, including late results from operations queued to a successor.
    public func refreshReceipts() async throws -> CloudReceiptSnapshot {
        guard !receiptRefreshActive else { throw CloudDeliveryError.operationInProgress }
        receiptRefreshActive = true
        defer { receiptRefreshActive = false }
        var current = try loadState()
        while true {
            try Task.checkCancellation()
            let requestedCursor = current.receiptCursor
            let page = try await client.receipts(scope: scope, afterSequence: requestedCursor)
            current = try loadState()
            guard current.receiptCursor == requestedCursor else {
                throw CloudDeliveryError.receiptsChangedDuringRequest
            }
            if !page.complete, page.nextCursor <= requestedCursor { throw CloudSessionError.invalidResponse }
            for receipt in page.receipts {
                if let pending = current.pendingIntents[receipt.operationID.rawValue],
                   !Self.matches(receipt, intent: pending) {
                    throw CloudDeliveryError.operationIDConflict
                }
                if let existing = current.receipts[receipt.operationID.rawValue],
                   !Self.sameOperation(existing, receipt) {
                    throw CloudDeliveryError.operationIDConflict
                }
                current.receipts[receipt.operationID.rawValue] = Self.newerReceipt(
                    receipt, than: current.receipts[receipt.operationID.rawValue])
                if let pending = current.pendingIntents[receipt.operationID.rawValue],
                   Self.matches(receipt, intent: pending) {
                    current.pendingIntents.removeValue(forKey: receipt.operationID.rawValue)
                    current.outboxOrder.removeAll { $0 == receipt.operationID.rawValue }
                }
            }
            current.receiptCursor = page.nextCursor
            try save(current)
            if page.complete { break }
        }
        return receiptSnapshot(current)
    }

    /// Persists a paused exact-revision record until it can be published via HandoffCoordinator.
    public func storePlaybackProgress(_ position: DevicePlaybackPosition) throws -> CloudPlaybackProgress {
        var current = try loadState()
        guard let item = current.catalogEntries.first(where: { $0.entryID == position.entryID }),
              item.state == .ready, item.revisionID == position.revision, !position.isPlaying else {
            throw CloudDeliveryError.revisionMismatch
        }
        let checkpoint = try CloudPlaybackProgress(scope: scope, position: position)
        let key = CloudDeliveryState.progressKey(position.entryID, position.revision)
        if let existing = current.playbackProgress[key], !Self.isNewer(position, than: existing.position) {
            return existing
        }
        current.playbackProgress[key] = checkpoint
        try save(current)
        return checkpoint
    }

    public func pendingPlaybackProgress() throws -> [CloudPlaybackProgress] {
        try loadState().playbackProgress.values.sorted {
            ($0.position.publishedAt ?? .distantPast) < ($1.position.publishedAt ?? .distantPast)
        }
    }

    /// Removes only the precise checkpoint accepted by the existing handoff transport.
    public func acknowledgePlaybackProgress(_ checkpoint: CloudPlaybackProgress) throws {
        guard checkpoint.scope == scope else { throw CloudDeliveryError.scopeMismatch }
        var current = try loadState()
        let key = CloudDeliveryState.progressKey(checkpoint.entryID, checkpoint.revisionID)
        if current.playbackProgress[key] == checkpoint {
            current.playbackProgress.removeValue(forKey: key)
            try save(current)
        }
    }

    public func exportHandback() throws -> CloudHandbackSnapshot {
        let current = try loadState()
        return try CloudHandbackSnapshot(scope: scope, catalog: catalogSnapshot(current),
            receiptHighWater: current.receiptCursor, receipts: Array(current.receipts.values),
            pendingIntents: current.outboxOrder.compactMap { current.pendingIntents[$0] },
            playbackProgress: Array(current.playbackProgress.values))
    }

    /// Adopts offline operations without rewriting their original expected epoch.
    public func adoptHandback(_ handback: CloudHandbackSnapshot) throws {
        guard handback.scope.ownerID == scope.ownerID,
              handback.scope.projectID == scope.projectID,
              handback.scope.producerID == scope.producerID,
              handback.scope.feedID == scope.feedID,
              scope.epoch >= handback.scope.epoch else { throw CloudDeliveryError.scopeMismatch }
        var current = try loadState()
        if current.catalogEntries.isEmpty { current.catalogEntries = handback.catalog.entries }
        current.catalogCursor = CloudCatalogCursor(afterSequence: 0)
        current.catalogResetRequired = true
        current.receiptCursor = max(current.receiptCursor, handback.receiptHighWater)
        for receipt in handback.receipts {
            if let pending = current.pendingIntents[receipt.operationID.rawValue],
               !Self.matches(receipt, intent: pending) {
                throw CloudDeliveryError.operationIDConflict
            }
            if let existing = current.receipts[receipt.operationID.rawValue],
               !Self.sameOperation(existing, receipt) {
                throw CloudDeliveryError.operationIDConflict
            }
            current.receipts[receipt.operationID.rawValue] = Self.newerReceipt(
                receipt, than: current.receipts[receipt.operationID.rawValue])
        }
        for intent in handback.pendingIntents {
            let forwarded = try intent.forwarded(to: scope)
            let key = forwarded.operationID.rawValue
            if let existing = current.pendingIntents[key], existing != forwarded {
                throw CloudDeliveryError.operationIDConflict
            }
            if let receipt = current.receipts[key] {
                guard Self.matches(receipt, intent: intent) else {
                    throw CloudDeliveryError.operationIDConflict
                }
                current.pendingIntents.removeValue(forKey: key)
                current.outboxOrder.removeAll { $0 == key }
                continue
            }
            current.pendingIntents[key] = forwarded
            if !current.outboxOrder.contains(key) { current.outboxOrder.append(key) }
        }
        for checkpoint in handback.playbackProgress {
            let forwarded = try checkpoint.forwarded(to: scope)
            let key = CloudDeliveryState.progressKey(forwarded.entryID, forwarded.revisionID)
            if let existing = current.playbackProgress[key],
               !Self.isNewer(forwarded.position, than: existing.position) { continue }
            current.playbackProgress[key] = forwarded
        }
        try save(current)
    }

    private func loadState() throws -> CloudDeliveryState {
        if let state { return state }
        let loaded: CloudDeliveryState
        do { loaded = try persistence.load() }
        catch { throw CloudDeliveryError.persistenceFailure }
        state = loaded
        return loaded
    }

    private func save(_ newState: CloudDeliveryState) throws {
        do { try persistence.save(newState) }
        catch { throw CloudDeliveryError.persistenceFailure }
        state = newState
    }

    private func hasCurrentRevision(_ entryID: ItemID, _ descriptor: CloudRevisionDescriptor) -> Bool {
        guard let state, let item = state.catalogEntries.first(where: { $0.entryID == entryID }) else { return false }
        return item.state == .ready && item.revision == descriptor
    }

    private func installIfCurrent(_ temporary: URL, entryID: ItemID,
                                  descriptor: CloudRevisionDescriptor) throws -> URL {
        guard hasCurrentRevision(entryID, descriptor) else { throw CloudMediaError.staleRevision }
        return try mediaCache.install(temporary: temporary, scope: scope, entryID: entryID,
                                      descriptor: descriptor)
    }

    private func catalogSnapshot(_ state: CloudDeliveryState) -> CloudCatalogSnapshot {
        CloudCatalogSnapshot(scope: scope, entries: state.catalogEntries,
                             cursor: state.catalogCursor, resetRequired: state.catalogResetRequired)
    }

    private func receiptSnapshot(_ state: CloudDeliveryState) -> CloudReceiptSnapshot {
        CloudReceiptSnapshot(scope: scope, highWaterSequence: state.receiptCursor,
                             receipts: Array(state.receipts.values))
    }

    private static func applying(_ changes: [CloudCatalogItem], to entries: [CloudCatalogItem]) throws -> [CloudCatalogItem] {
        var merged = Dictionary(entries.map { ($0.entryID, $0) }, uniquingKeysWith: { _, latest in latest })
        for change in changes {
            if let old = merged[change.entryID], old.serverSequence > change.serverSequence { continue }
            if let old = merged[change.entryID], old.revisionID != nil,
               old.revisionID == change.revisionID, old.revision != change.revision {
                throw CloudMediaError.invalidDescriptor
            }
            merged[change.entryID] = change
        }
        return Array(merged.values)
    }

    private static func newerReceipt(_ candidate: CloudIntentReceipt,
                                     than existing: CloudIntentReceipt?) -> CloudIntentReceipt {
        guard let existing else { return candidate }
        return candidate.serverSequence >= existing.serverSequence ? candidate : existing
    }

    private static func matches(_ receipt: CloudIntentReceipt, intent: CloudListenerIntent) -> Bool {
        receipt.operationID == intent.operationID && receipt.entryID == intent.entryID
            && receipt.revisionID == intent.revisionID && receipt.kind == intent.kind
            && receipt.expectedEpoch == intent.expectedEpoch
    }

    private static func sameOperation(_ left: CloudIntentReceipt, _ right: CloudIntentReceipt) -> Bool {
        left.operationID == right.operationID && left.entryID == right.entryID
            && left.revisionID == right.revisionID && left.kind == right.kind
            && left.expectedEpoch == right.expectedEpoch
    }

    private static func isNewer(_ candidate: DevicePlaybackPosition,
                                than existing: DevicePlaybackPosition) -> Bool {
        switch (candidate.publishedAt, existing.publishedAt) {
        case let (left?, right?): return left >= right
        case (_?, nil): return true
        case (nil, _?): return false
        case (nil, nil): return candidate.epoch >= existing.epoch
        }
    }
}

public enum CloudDeliveryError: Error, Equatable, Sendable {
    case persistenceFailure
    case scopeMismatch
    case unknownCatalogItem
    case revisionMismatch
    case operationIDConflict
    case operationInProgress
    case catalogChangedDuringRequest
    case receiptsChangedDuringRequest
}

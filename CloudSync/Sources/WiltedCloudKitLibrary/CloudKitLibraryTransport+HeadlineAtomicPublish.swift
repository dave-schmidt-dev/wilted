import CloudKit
import Foundation
import WiltedCloudKit
import WiltedLibrary

/// What may go in the one atomic request that publishes a headline catalog.
///
/// CloudKit's own guideline is 400 items and 2 MB per request (`CKError.limitExceeded`), and
/// `CKSyncEngine` documents a 250-record batch. These limits stay well under all three. Today's
/// catalog is about 60 records and 350 KB, so there is room to grow before the staged path is needed.
enum CloudKitHeadlineAtomicLimits {
    /// Records saved plus records deleted.
    static let maximumRecords = 150
    /// Estimated payload bytes of the records saved (`estimatedCloudKitRecordBytes`).
    static let maximumBytes: Int64 = 1_000_000
    /// First send, plus one rebuild for a stale record tag and one for a delete of a page that is gone.
    static let maximumAttempts = 3
}

// MARK: - Atomic headline publish

extension CloudKitLibraryTransport {
    private enum AtomicPlan {
        case unchanged
        case tooLarge
        case send(saves: [CKRecord], deletes: [CKRecord.ID])
    }

    /// Publishes `projection` as one atomic request: the new pages and the new index are saved and the
    /// previous generation's pages are deleted together. An interrupted or failed send changes
    /// nothing, so no staging state is needed and readers never see a half-written catalog.
    ///
    /// Both this path and the staged protocol exist because a request has a size limit. A catalog
    /// that fits `CloudKitHeadlineAtomicLimits` (every catalog in practice) takes this path; the
    /// largest legal catalog (4 sections of up to 512 pages) cannot fit one request and keeps the
    /// staged, multi-send protocol. The record formats are identical, so readers cannot tell them apart.
    ///
    /// - Returns: `true` when the catalog is now published (or already was); `false` when the caller
    ///   must use the staged protocol because the driver cannot send atomically, the catalog is too
    ///   large, or CloudKit refused an atomic request on this transport.
    func publishHeadlineAtomically(
        projection: LibraryHeadlineProjection,
        pages: [LibraryHeadlineProjectionPage],
        current: LibraryHeadlineProjectionGeneration,
        stored: LibraryHeadlineProjectionIndex?,
        storedRecord: CKRecord?,
        generation: UInt64,
        owner: String?
    ) async throws -> Bool {
        guard driver.supportsAtomicSend, !atomicHeadlinePublishRefused else { return false }
        let indexName = mapper.headlineProjectionIndexRecordID.recordName
        var stored = stored
        var storedRecord = storedRecord
        var bases: [String: CKRecord] = [:]
        var absent: Set<String> = []
        for attempt in 1...CloudKitHeadlineAtomicLimits.maximumAttempts {
            let plan = try await atomicPlan(
                projection: projection, pages: pages, current: current, stored: stored,
                storedRecord: storedRecord, bases: bases, absent: absent)
            let saves: [CKRecord], deletes: [CKRecord.ID]
            switch plan {
            case .unchanged: return true
            case .tooLarge:
                guard attempt == 1 else {
                    throw LibraryTransportError.transport("headline projection outgrew one request while it was being rebuilt")
                }
                return false
            case let .send(planSaves, planDeletes): (saves, deletes) = (planSaves, planDeletes)
            }

            await acquire()
            let acc: LibrarySendAccumulator
            do {
                defer { release() }
                guard !quarantined else { throw CloudKitSyncError.quarantined }
                try verifyFetchContext(generation: generation, owner: owner)
                try await driver.ensureZone()
                do {
                    acc = try await runSend(saves: saves, deletes: deletes, atomic: true)
                } catch let error as CKError where Self.isAtomicThrownRefusal(error.code) {
                    recordAtomicHeadlineRefusal(code: error.errorCode)
                    return false
                }
                try verifyFetchContext(generation: generation, owner: owner)
            }
            if acc.zoneMissing {
                throw LibraryTransportError.transport("CloudKit zone reset during headline publish")
            }
            // The cache for saved and deleted records was updated by `recordSent`, as for any send.
            if saves.allSatisfy({ acc.saved[$0.recordID.recordName] != nil }) { return true }

            // Atomic: nothing was applied. Rebuild once for each cause CloudKit can report, else give up.
            var rebuild = false
            for save in saves {
                let name = save.recordID.recordName
                guard let failed = acc.failed[name], failed.disposition == .conflict, let server = failed.server else { continue }
                bases[name] = server
                if name == indexName {
                    guard case let .headlineProjectionIndex(value) = try mapper.decode(server) else {
                        throw LibraryRecordMapperError.identityMismatch(name)
                    }
                    stored = value
                    storedRecord = server
                }
                rebuild = true
            }
            for id in deletes where (sendRecordErrors[id.recordName] as? CKError)?.code == .unknownItem {
                absent.insert(id.recordName)
                rebuild = true
            }
            if !rebuild {
                if let error = sendRecordErrors.values.first(where: { !Self.isAtomicRecordRefusal($0) }) {
                    throw error
                }
                let code = sendRecordErrors.values
                    .compactMap { $0 as? CKError }
                    .first { $0.code != .batchRequestFailed }?
                    .errorCode
                    ?? (sendRecordErrors.values.first as? CKError)?.errorCode
                recordAtomicHeadlineRefusal(code: code)
                return false
            }
        }
        throw LibraryTransportError.transport("headline projection publish was not acknowledged after rebuilding")
    }

    private func recordAtomicHeadlineRefusal(code: Int?) {
        atomicHeadlinePublishRefused = true
        let label = code.map(String.init) ?? "none"
        log.notice("Atomic headline publish refused (code=\(label)); falling back to staged protocol")
    }

    private static func isAtomicThrownRefusal(_ code: CKError.Code) -> Bool {
        code == .limitExceeded || code == .invalidArguments || code == .serverRejectedRequest
    }

    private static func isAtomicRecordRefusal(_ error: Error) -> Bool {
        guard let ckError = error as? CKError else { return false }
        return ckError.code == .batchRequestFailed || isAtomicThrownRefusal(ckError.code)
    }

    /// What one atomic request must contain for `stored` (the index as the server holds it).
    private func atomicPlan(
        projection: LibraryHeadlineProjection,
        pages: [LibraryHeadlineProjectionPage],
        current: LibraryHeadlineProjectionGeneration,
        stored: LibraryHeadlineProjectionIndex?,
        storedRecord: CKRecord?,
        bases: [String: CKRecord],
        absent: Set<String>
    ) async throws -> AtomicPlan {
        let keepActive = stored?.generationID == projection.generationID
        if keepActive, let stored, stored.revision != projection.revision {
            throw LibraryTransportError.transport("headline projection revision changed within a generation")
        }
        // Left by the old staged protocol or an interrupted old publish.
        let leftovers = (stored?.retiredGenerations ?? []) + (stored?.stagedGenerations ?? [])
        if keepActive, leftovers.isEmpty { return .unchanged }

        let indexName = mapper.headlineProjectionIndexRecordID.recordName
        let newPageNames = Set(try pages.map {
            try mapper.recordID(headlineProjectionPage: $0.generationID, kind: $0.kind, pageIndex: $0.pageIndex).recordName
        })
        var pageBases = bases
        var deleteIDs: [String: CKRecord.ID] = [:]
        if !leftovers.isEmpty {
            // Rare, so an existence check is fine: deleting a page that is gone would fail the whole request.
            let candidates = try leftovers.flatMap { try Self.pageIDs(for: $0, using: mapper).ids }
            for record in try await fetchPresent(candidates) {
                let name = record.recordID.recordName
                if newPageNames.contains(name) {
                    if pageBases[name] == nil { pageBases[name] = record }
                } else {
                    deleteIDs[name] = record.recordID
                }
            }
        }
        if let stored, !keepActive, stored.generationID != Self.emptyGenerationID {
            // Derived from the stored index's page counts: no read.
            for id in try Self.pageIDs(for: stored, using: mapper).ids where !newPageNames.contains(id.recordName) {
                deleteIDs[id.recordName] = id
            }
        }
        for name in absent { deleteIDs[name] = nil }

        var saves: [CKRecord] = []
        let newIndex: LibraryHeadlineProjectionIndex
        if keepActive, let stored {
            newIndex = try Self.index(matching: stored, retired: [], staged: [])
        } else {
            for page in pages {
                let name = try mapper.recordID(
                    headlineProjectionPage: page.generationID, kind: page.kind, pageIndex: page.pageIndex).recordName
                saves.append(try mapper.record(headlineProjectionPage: page, existing: pageBases[name] ?? serverRecords[name]))
            }
            newIndex = try LibraryHeadlineProjectionIndex(
                generationID: projection.generationID, revision: projection.revision, updatedAt: projection.updatedAt,
                recentPageCount: current.recentPageCount, savedPageCount: current.savedPageCount,
                publisherPageCount: current.publisherPageCount, expiredPageCount: current.expiredPageCount)
        }
        saves.append(try mapper.record(headlineProjectionIndex: newIndex, existing: bases[indexName] ?? storedRecord))

        let bytes = saves.reduce(Int64(0)) { $0 + estimatedCloudKitRecordBytes($1) }
        guard saves.count + deleteIDs.count <= CloudKitHeadlineAtomicLimits.maximumRecords,
              bytes <= CloudKitHeadlineAtomicLimits.maximumBytes else { return .tooLarge }
        return .send(saves: saves, deletes: deleteIDs.values.sorted { $0.recordName < $1.recordName })
    }
}

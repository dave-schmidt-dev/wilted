import CryptoKit
import Foundation
import Darwin

public enum PreparationAuthorityJournalPhase: String, Codable, Sendable {
    case drainingLocal
    case preparingCloud
    case activeCloud
    case returningLocal
    case applyingLocal
}

private struct PreparationAuthorityTestMarker: Codable {
    var version: Int
    var markerID: String
    var used: Bool
    var storeBinding: String?
    var feedHighWater: [String: Int64]
}

private struct PreparationAuthorityConfirmedLocal: Codable, Equatable {
    let journalID: String
    let generation: Int64
    let scope: PreparationAuthorityScope
}

private struct PreparationAuthoritySupplementalSnapshot: Codable, Equatable {
    let generation: Int64
    let snapshot: PreparationAuthoritySnapshot
}

private struct PreparationAuthoritySidecarBody: Codable, Equatable {
    let schemaVersion: Int
    let markerID: String
    let storeBinding: String
    var journals: [String: PreparationAuthorityJournal]
    var confirmedLocal: [String: PreparationAuthorityConfirmedLocal]
    var supplementalSnapshots: [String: PreparationAuthoritySupplementalSnapshot]
}

private struct PreparationAuthoritySidecar: Codable {
    let body: PreparationAuthoritySidecarBody
    let digest: String
}

/// Durable checkpoint for an interrupted ownership transfer. In phases other
/// than an absent file or a confirmed return, Local admission remains closed.
public struct PreparationAuthorityJournal: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let journalID: String
    public let generation: Int64
    public let phase: PreparationAuthorityJournalPhase
    public let scope: PreparationAuthorityScope
    public let transferID: String
    public let snapshot: PreparationAuthoritySnapshot
    public let updatedAtMilliseconds: Int64

    public init(journalID: String = UUID().uuidString.lowercased(), generation: Int64 = 1,
                phase: PreparationAuthorityJournalPhase, scope: PreparationAuthorityScope,
                transferID: String, snapshot: PreparationAuthoritySnapshot,
                updatedAtMilliseconds: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)) throws {
        guard UUID(uuidString: journalID) != nil, generation > 0, !transferID.isEmpty,
              transferID.utf8.count <= 128, updatedAtMilliseconds >= 0 else {
            throw PreparationAuthorityError.damagedJournal
        }
        try snapshot.validate()
        guard Self.scopesMatchForJournal(scope, snapshot.scope) else { throw PreparationAuthorityError.wrongScope }
        self.schemaVersion = 1; self.journalID = journalID.lowercased(); self.generation = generation
        self.phase = phase; self.scope = scope; self.transferID = transferID
        self.snapshot = snapshot; self.updatedAtMilliseconds = updatedAtMilliseconds
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, journalID, generation, phase, scope, transferID, snapshot, updatedAtMilliseconds
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        do {
            let version = try values.decode(Int.self, forKey: .schemaVersion)
            guard version == 1 else { throw PreparationAuthorityError.staleJournal }
            try self.init(journalID: values.decode(String.self, forKey: .journalID),
                          generation: values.decode(Int64.self, forKey: .generation),
                          phase: values.decode(PreparationAuthorityJournalPhase.self, forKey: .phase),
                          scope: values.decode(PreparationAuthorityScope.self, forKey: .scope),
                          transferID: values.decode(String.self, forKey: .transferID),
                          snapshot: values.decode(PreparationAuthoritySnapshot.self, forKey: .snapshot),
                          updatedAtMilliseconds: values.decode(Int64.self, forKey: .updatedAtMilliseconds))
        } catch {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "invalid authority journal"))
        }
    }

    public func advancing(to phase: PreparationAuthorityJournalPhase,
                          scope nextScope: PreparationAuthorityScope? = nil,
                          snapshot nextSnapshot: PreparationAuthoritySnapshot? = nil,
                          at milliseconds: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)) throws -> Self {
        guard generation < Int64.max else { throw PreparationAuthorityError.staleJournal }
        return try Self(journalID: journalID, generation: generation + 1, phase: phase,
                        scope: nextScope ?? scope, transferID: transferID,
                        snapshot: nextSnapshot ?? snapshot, updatedAtMilliseconds: milliseconds)
    }

    fileprivate static func scopesMatchForJournal(_ authority: PreparationAuthorityScope,
                                                   _ snapshot: PreparationAuthorityScope) -> Bool {
        authority.ownerID == snapshot.ownerID && authority.projectID == snapshot.projectID
            && authority.producerID == snapshot.producerID && authority.feedID == snapshot.feedID
            && authority.protocolVersion == snapshot.protocolVersion
            && snapshot.epoch <= authority.epoch && authority.epoch - snapshot.epoch <= 1
    }
}

/// Explicit store mode. Production can operate Local only; synthetic transfer
/// state is confined to a caller-owned temporary directory with a marker.
public struct PreparationAuthorityStoreEnvironment: Sendable {
    fileprivate enum Backing: Sendable { case productionLocal, isolatedSynthetic(URL, String) }
    fileprivate let backing: Backing

    private init(backing: Backing) { self.backing = backing }
    public static let productionLocal = Self(backing: .productionLocal)

    #if DEBUG
    public static func createIsolatedSyntheticDirectory(at url: URL) throws -> Self {
        let standardized = url.standardizedFileURL.resolvingSymlinksInPath()
        let root = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let path = standardized.path
        guard standardized.lastPathComponent.hasPrefix("wilted-authority-test-"),
              path.hasPrefix(root.path + "/"), !FileManager.default.fileExists(atPath: standardized.path) else {
            throw PreparationAuthorityError.activeStoreCannotUseSyntheticTransfer
        }
        try FileManager.default.createDirectory(at: standardized, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let marker = standardized.appendingPathComponent(".wilted-authority-test")
        let markerID = UUID().uuidString.lowercased()
        let data = try JSONEncoder().encode(PreparationAuthorityTestMarker(
            version: 1, markerID: markerID, used: false, storeBinding: nil, feedHighWater: [:]
        ))
        try data.write(to: marker, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)
        let serverMarker = standardized.appendingPathComponent(".wilted-authority-server-test")
        try Data("wilted-authority-sqlite-test-v1\n".utf8).write(to: serverMarker, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: serverMarker.path)
        return Self(backing: .isolatedSynthetic(standardized, markerID))
    }

    /// Reopens only a previously-created synthetic directory for restart tests.
    public static func openIsolatedSyntheticDirectory(at url: URL) throws -> Self {
        let standardized = url.standardizedFileURL.resolvingSymlinksInPath()
        let root = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath()
        guard standardized.lastPathComponent.hasPrefix("wilted-authority-test-"),
              standardized.path.hasPrefix(root.path + "/") else {
            throw PreparationAuthorityError.activeStoreCannotUseSyntheticTransfer
        }
        let markerURL = standardized.appendingPathComponent(".wilted-authority-test")
        guard let marker = try? JSONDecoder().decode(PreparationAuthorityTestMarker.self, from: Data(contentsOf: markerURL)),
              marker.version == 1, UUID(uuidString: marker.markerID) != nil,
              (try markerURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else {
            throw PreparationAuthorityError.activeStoreCannotUseSyntheticTransfer
        }
        return Self(backing: .isolatedSynthetic(standardized, marker.markerID))
    }
    #endif
}

/// Versioned atomic sidecar. It never migrates the SwiftData library schema.
public struct PreparationAuthorityJournalStore: Sendable {
    public let url: URL
    public let environment: PreparationAuthorityStoreEnvironment

    public let libraryURL: URL
    public let feedID: String

    public init(libraryURL: URL, feedID: String, environment: PreparationAuthorityStoreEnvironment = .productionLocal) throws {
        let library = libraryURL.standardizedFileURL.resolvingSymlinksInPath()
        guard PreparationAuthorityEpisode.isIdentity(feedID) else { throw PreparationAuthorityError.invalidScope }
        let sidecar = library.deletingLastPathComponent().appendingPathComponent("preparation-authority.v1.json")
        switch environment.backing {
        case .productionLocal:
            break
        case .isolatedSynthetic(let directory, let markerID):
            let root = directory.standardizedFileURL.resolvingSymlinksInPath()
            let marker = root.appendingPathComponent(".wilted-authority-test")
            let decodedMarker = try? JSONDecoder().decode(PreparationAuthorityTestMarker.self, from: Data(contentsOf: marker))
            guard library.path.hasPrefix(root.path + "/"), decodedMarker?.markerID == markerID,
                  decodedMarker?.version == 1,
                  (try marker.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else {
                throw PreparationAuthorityError.activeStoreCannotUseSyntheticTransfer
            }
        }
        url = sidecar; self.environment = environment; self.libraryURL = library; self.feedID = feedID
        try requireSafeToOpen()
    }

    public func load() throws -> PreparationAuthorityJournal? {
        let sidecar = try loadSidecar()
        return sidecar?.body.journals[feedID]
    }

    /// Compare-and-swap the per-feed journal. The transfer is not sent until
    /// this atomic write has completed and read back successfully.
    public func save(_ journal: PreparationAuthorityJournal, expectedGeneration: Int64) throws {
        try validateWritableEnvironment()
        guard journal.scope.feedID == feedID, expectedGeneration >= 0, expectedGeneration < Int64.max,
              journal.generation == expectedGeneration + 1 else {
            throw PreparationAuthorityError.staleJournal
        }
        let lock = try acquireWriteLock()
        defer { withExtendedLifetime(lock) {} }
        let marker = try readMarker()
        let binding = try storeBinding()
        let existing = try loadSidecar()
        let oldJournal = existing?.body.journals[feedID]
        let oldGeneration = oldJournal?.generation ?? existing?.body.confirmedLocal[feedID]?.generation ?? 0
        guard oldGeneration == expectedGeneration else { throw PreparationAuthorityError.staleJournal }
        if let oldJournal { guard oldJournal.journalID == journal.journalID else { throw PreparationAuthorityError.transferConflict } }
        var journals = existing?.body.journals ?? [:]
        var confirmed = existing?.body.confirmedLocal ?? [:]
        journals[feedID] = journal; confirmed[feedID] = nil
        let body = PreparationAuthoritySidecarBody(schemaVersion: 2, markerID: marker.markerID,
            storeBinding: binding, journals: journals, confirmedLocal: confirmed,
            supplementalSnapshots: existing?.body.supplementalSnapshots ?? [:])
        try writeSidecar(body)
        try markUsed(marker, binding: binding, feedID: feedID, generation: journal.generation)
        guard try load() == journal else { throw PreparationAuthorityError.damagedJournal }
    }

    public func removeAfterConfirmedLocal(_ expectedJournalID: String, confirmedGeneration: Int64,
                                          localScope: PreparationAuthorityScope) throws {
        try validateWritableEnvironment()
        let lock = try acquireWriteLock()
        defer { withExtendedLifetime(lock) {} }
        guard let current = try load(), current.journalID == expectedJournalID,
              current.phase == .applyingLocal else { throw PreparationAuthorityError.staleJournal }
        let marker = try readMarker()
        var sidecar = try loadSidecar().map(\.body) ?? PreparationAuthoritySidecarBody(
            schemaVersion: 2, markerID: marker.markerID, storeBinding: try storeBinding(),
            journals: [:], confirmedLocal: [:], supplementalSnapshots: [:]
        )
        guard current.generation < Int64.max, confirmedGeneration == current.generation + 1,
              current.scope.epoch < Int.max,
              localScope.ownerID == current.scope.ownerID, localScope.projectID == current.scope.projectID,
              localScope.producerID == current.scope.producerID, localScope.feedID == current.scope.feedID,
              localScope.protocolVersion == current.scope.protocolVersion,
              localScope.epoch == current.scope.epoch + 1 else { throw PreparationAuthorityError.staleJournal }
        sidecar.journals[feedID] = nil
        sidecar.confirmedLocal[feedID] = PreparationAuthorityConfirmedLocal(
            journalID: current.journalID, generation: confirmedGeneration, scope: localScope
        )
        sidecar.supplementalSnapshots[feedID] = PreparationAuthoritySupplementalSnapshot(
            generation: confirmedGeneration, snapshot: current.snapshot
        )
        try writeSidecar(sidecar)
        try markUsed(marker, binding: sidecar.storeBinding, feedID: feedID, generation: confirmedGeneration)
    }

    /// Returns the exact server snapshot retained after a confirmed Local handback.
    /// It remains supplemental: callers must not create SwiftData episode or revision rows from it.
    public func confirmedSupplementalSnapshot() throws -> PreparationAuthoritySnapshot? {
        if case .productionLocal = environment.backing {
            guard !FileManager.default.fileExists(atPath: url.path) else {
                throw PreparationAuthorityError.activeStoreCannotUseSyntheticTransfer
            }
            return nil
        }
        guard let sidecar = try loadSidecar() else { return nil }
        if sidecar.body.journals[feedID] != nil { throw PreparationAuthorityError.localWorkFrozen }
        return sidecar.body.supplementalSnapshots[feedID]?.snapshot
    }

    /// Allows a stable re-capture while an opt-in is draining, preserving identities
    /// imported by a prior acknowledged return. Other frozen phases remain unreadable.
    public func supplementalSnapshotForOptInCapture() throws -> PreparationAuthoritySnapshot? {
        if case .productionLocal = environment.backing {
            guard !FileManager.default.fileExists(atPath: url.path) else {
                throw PreparationAuthorityError.activeStoreCannotUseSyntheticTransfer
            }
            return nil
        }
        guard let sidecar = try loadSidecar() else { return nil }
        if let journal = sidecar.body.journals[feedID],
           journal.phase != .drainingLocal && journal.phase != .preparingCloud {
            throw PreparationAuthorityError.localWorkFrozen
        }
        return sidecar.body.supplementalSnapshots[feedID]?.snapshot
    }

    public func requireLocalAdmission() throws {
        if case .productionLocal = environment.backing {
            guard !FileManager.default.fileExists(atPath: url.path) else {
                throw PreparationAuthorityError.activeStoreCannotUseSyntheticTransfer
            }
            return
        }
        guard let sidecar = try loadSidecar() else { return }
        if sidecar.body.journals[feedID] != nil { throw PreparationAuthorityError.localWorkFrozen }
    }

    /// Checks the production single-store fence once, without resolving feed or
    /// episode identities. Synthetic stores return false so callers keep their
    /// exact per-feed checks.
    public func requireLocalAdmissionIfProductionStore() throws -> Bool {
        guard case .productionLocal = environment.backing else { return false }
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw PreparationAuthorityError.activeStoreCannotUseSyntheticTransfer
        }
        return true
    }

    /// Checks a stale episode callback when its SwiftData row has already
    /// disappeared. Production with no sidecar returns immediately; the
    /// isolated synthetic journal searches its bounded per-feed snapshots.
    public func requireLocalAdmission(episodeID: String) throws {
        try requireLocalAdmission(episodeIDs: [episodeID])
    }

    /// Checks missing-row callbacks as one bounded per-feed sidecar read.
    public func requireLocalAdmission(episodeIDs: Set<String>) throws {
        if case .productionLocal = environment.backing {
            guard !FileManager.default.fileExists(atPath: url.path) else {
                throw PreparationAuthorityError.activeStoreCannotUseSyntheticTransfer
            }
            return
        }
        guard let sidecar = try loadSidecar() else { return }
        if sidecar.body.journals.values.contains(where: { journal in
            journal.snapshot.records.contains { $0.kind == .episode && episodeIDs.contains($0.id) }
        }) {
            throw PreparationAuthorityError.localWorkFrozen
        }
    }

    /// Returns the last server-confirmed Local epoch for this feed. Absence
    /// means a never-transferred Local store at epoch zero.
    public func confirmedLocalScope() throws -> PreparationAuthorityScope? {
        if case .productionLocal = environment.backing { return nil }
        guard let sidecar = try loadSidecar(), sidecar.body.journals[feedID] == nil else {
            if try load() != nil { throw PreparationAuthorityError.localWorkFrozen }
            return nil
        }
        return sidecar.body.confirmedLocal[feedID]?.scope
    }

    public func confirmedLocalGeneration() throws -> Int64 {
        if case .productionLocal = environment.backing { return 0 }
        guard let sidecar = try loadSidecar() else { return 0 }
        guard sidecar.body.journals[feedID] == nil else { throw PreparationAuthorityError.localWorkFrozen }
        return sidecar.body.confirmedLocal[feedID]?.generation ?? 0
    }

    /// Completes a marker update left between the atomic journal write and its
    /// acknowledgment. A marker ahead of the envelope remains a stale-backup error.
    public func reconcileMarkerHighWater() throws {
        try validateWritableEnvironment()
        let lock = try acquireWriteLock()
        defer { withExtendedLifetime(lock) {} }
        guard let sidecar = try loadSidecar() else { return }
        let marker = try readMarker()
        for (feed, generation) in marker.feedHighWater {
            let stored = sidecar.body.journals[feed]?.generation ?? sidecar.body.confirmedLocal[feed]?.generation
            guard let stored, stored >= generation else { throw PreparationAuthorityError.staleJournal }
        }
        for (feed, journal) in sidecar.body.journals {
            try markUsed(readMarker(), binding: sidecar.body.storeBinding, feedID: feed, generation: journal.generation)
        }
        for (feed, confirmed) in sidecar.body.confirmedLocal {
            try markUsed(readMarker(), binding: sidecar.body.storeBinding, feedID: feed, generation: confirmed.generation)
        }
    }

    private func requireSafeToOpen() throws {
        if case .productionLocal = environment.backing {
            if FileManager.default.fileExists(atPath: url.path)
                || FileManager.default.fileExists(atPath: url.deletingLastPathComponent().appendingPathComponent(".wilted-authority-test").path) {
                throw PreparationAuthorityError.activeStoreCannotUseSyntheticTransfer
            }
        }
    }

    private func validateWritableEnvironment() throws {
        guard case .isolatedSynthetic = environment.backing else {
            throw PreparationAuthorityError.activeStoreCannotUseSyntheticTransfer
        }
    }

    private func loadSidecar() throws -> PreparationAuthoritySidecar? {
        if case .productionLocal = environment.backing {
            guard !FileManager.default.fileExists(atPath: url.path) else {
                throw PreparationAuthorityError.activeStoreCannotUseSyntheticTransfer
            }
            return nil
        }
        let marker = try readMarker()
        guard FileManager.default.fileExists(atPath: url.path) else {
            guard !marker.used else { throw PreparationAuthorityError.damagedJournal }
            return nil
        }
        let values = try FileManager.default.attributesOfItem(atPath: url.path)
        guard (values[.posixPermissions] as? NSNumber)?.intValue == 0o600,
              (try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else {
            throw PreparationAuthorityError.damagedJournal
        }
        do {
            let sidecar = try JSONDecoder().decode(PreparationAuthoritySidecar.self, from: Data(contentsOf: url))
            guard sidecar.body.schemaVersion == 2, sidecar.body.markerID == marker.markerID,
                  sidecar.body.storeBinding == (try storeBinding()), sidecar.digest == (try Self.digest(sidecar.body)) else {
                throw PreparationAuthorityError.staleJournal
            }
            for (feed, journal) in sidecar.body.journals {
                try journal.snapshot.validate()
                guard PreparationAuthorityJournal.scopesMatchForJournal(journal.scope, journal.snapshot.scope) else {
                    throw PreparationAuthorityError.staleJournal
                }
                if let confirmed = sidecar.body.confirmedLocal[feed], confirmed.generation >= journal.generation {
                    throw PreparationAuthorityError.staleJournal
                }
                guard feed == journal.scope.feedID,
                      journal.generation >= (marker.feedHighWater[feed] ?? 0) else {
                    throw PreparationAuthorityError.staleJournal
                }
            }
            for (feed, confirmed) in sidecar.body.confirmedLocal {
                guard confirmed.scope.feedID == feed,
                      confirmed.generation >= (marker.feedHighWater[feed] ?? 0) else {
                    throw PreparationAuthorityError.staleJournal
                }
            }
            for (feed, supplemental) in sidecar.body.supplementalSnapshots {
                try supplemental.snapshot.validate()
                let acknowledged = sidecar.body.confirmedLocal[feed]
                let pending = sidecar.body.journals[feed]
                let maximumGeneration = max(marker.feedHighWater[feed] ?? 0,
                                            max(acknowledged?.generation ?? 0, pending?.generation ?? 0))
                guard supplemental.generation > 0,
                      supplemental.snapshot.scope.feedID == feed,
                      supplemental.generation <= maximumGeneration,
                      let relatedScope = acknowledged?.scope ?? pending?.scope,
                      Self.isPriorCloudScope(supplemental.snapshot.scope, to: relatedScope,
                                             pendingPhase: pending?.phase) else {
                    throw PreparationAuthorityError.staleJournal
                }
            }
            let manifestFeeds = Set(sidecar.body.journals.keys).union(sidecar.body.confirmedLocal.keys)
            for (feed, generation) in marker.feedHighWater {
                let storedGeneration = sidecar.body.journals[feed]?.generation
                    ?? sidecar.body.confirmedLocal[feed]?.generation
                guard manifestFeeds.contains(feed), let storedGeneration, storedGeneration >= generation else {
                    throw PreparationAuthorityError.staleJournal
                }
            }
            guard marker.storeBinding == nil || marker.storeBinding == sidecar.body.storeBinding else {
                throw PreparationAuthorityError.staleJournal
            }
            return sidecar
        } catch let error as PreparationAuthorityError { throw error }
        catch { throw PreparationAuthorityError.damagedJournal }
    }

    private func readMarker() throws -> PreparationAuthorityTestMarker {
        guard case .isolatedSynthetic(let directory, let markerID) = environment.backing else {
            throw PreparationAuthorityError.activeStoreCannotUseSyntheticTransfer
        }
        let markerURL = directory.appendingPathComponent(".wilted-authority-test")
        guard let marker = try? JSONDecoder().decode(PreparationAuthorityTestMarker.self, from: Data(contentsOf: markerURL)),
              marker.version == 1, marker.markerID == markerID else { throw PreparationAuthorityError.activeStoreCannotUseSyntheticTransfer }
        return marker
    }

    private func storeBinding() throws -> String {
        let attributes = try FileManager.default.attributesOfItem(atPath: libraryURL.path)
        guard let number = attributes[.systemFileNumber] as? NSNumber,
              let volume = attributes[.systemNumber] as? NSNumber,
              let created = attributes[.creationDate] as? Date else { throw PreparationAuthorityError.staleJournal }
        let identity = "\(libraryURL.path)\n\(volume.int64Value)\n\(number.int64Value)\n\(Int64(created.timeIntervalSince1970 * 1_000))"
        return "sha256:" + SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func writeSidecar(_ body: PreparationAuthoritySidecarBody) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let sidecar = PreparationAuthoritySidecar(body: body, digest: try Self.digest(body))
        try encoder.encode(sidecar).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        guard try loadSidecar()?.body == body else { throw PreparationAuthorityError.damagedJournal }
    }

    private func markUsed(_ prior: PreparationAuthorityTestMarker, binding: String) throws {
        try markUsed(prior, binding: binding, feedID: nil, generation: nil)
    }

    private func markUsed(_ prior: PreparationAuthorityTestMarker, binding: String,
                          feedID: String?, generation: Int64?) throws {
        guard case .isolatedSynthetic(let directory, _) = environment.backing else {
            throw PreparationAuthorityError.activeStoreCannotUseSyntheticTransfer
        }
        var highWater = prior.feedHighWater
        if let feedID, let generation {
            highWater[feedID] = max(highWater[feedID] ?? 0, generation)
        }
        let marker = PreparationAuthorityTestMarker(version: 1, markerID: prior.markerID, used: true,
                                                     storeBinding: binding, feedHighWater: highWater)
        let url = directory.appendingPathComponent(".wilted-authority-test")
        try JSONEncoder().encode(marker).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func acquireWriteLock() throws -> PreparationAuthorityWriteLock {
        let lockURL = url.deletingLastPathComponent().appendingPathComponent("preparation-authority.lock")
        return try PreparationAuthorityWriteLock(url: lockURL)
    }

    private static func digest(_ body: PreparationAuthoritySidecarBody) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return "sha256:" + SHA256.hash(data: try encoder.encode(body)).map { String(format: "%02x", $0) }.joined()
    }

    private static func isPriorCloudScope(
        _ prior: PreparationAuthorityScope, to current: PreparationAuthorityScope,
        pendingPhase: PreparationAuthorityJournalPhase?
    ) -> Bool {
        guard prior.ownerID == current.ownerID, prior.projectID == current.projectID,
              prior.producerID == current.producerID, prior.feedID == current.feedID,
              prior.protocolVersion == current.protocolVersion else { return false }
        let expectedDelta = switch pendingPhase {
        case .activeCloud, .returningLocal, .applyingLocal: 2
        case .drainingLocal, .preparingCloud, .none: 1
        }
        guard prior.epoch <= Int.max - expectedDelta else { return false }
        return current.epoch == prior.epoch + expectedDelta
    }
}

private final class PreparationAuthorityWriteLock: @unchecked Sendable {
    private let descriptor: Int32

    init(url: URL) throws {
        descriptor = open(url.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw PreparationAuthorityError.damagedJournal }
        if flock(descriptor, LOCK_EX) != 0 {
            close(descriptor)
            throw PreparationAuthorityError.damagedJournal
        }
    }

    deinit {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}

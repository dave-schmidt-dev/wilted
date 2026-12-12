import Foundation
import WiltedDomain
import WiltedLibrary

#if canImport(WiltedProducer)
import WiltedProducer
#endif

/// Which durable Mac playback positions are worth handing to another device: a queued,
/// unfinished episode that was started, at the revision the Mac would offer as audio.
///
/// Pure over its inputs, so it is testable without a store. The position comes only from the
/// playback checkpoint of that exact revision: a position is never paired with another
/// revision's id.
enum WiltedMacStoredPositions {
    /// Within this many seconds of the end an episode counts as finished, not resumable.
    static let endMargin: Double = 1
    /// How far a stored position may differ from the adopted one and still count as unmoved.
    static let adoptedEchoTolerance: Double = 0.5

    static func derive(
        queue: [ItemID], retired: Set<ItemID>, readyRevisions: [ItemID: RevisionID],
        playbackStates: [String: PlaybackState], completed: Set<ItemID>,
        adoptedPositions: [ItemID: Double] = [:]
    ) -> [HandoffCoordinator.StoredPosition] {
        var seen = Set<ItemID>()
        var positions: [HandoffCoordinator.StoredPosition] = []
        for id in queue where seen.insert(id).inserted {
            guard !retired.contains(id), !completed.contains(id), let revision = readyRevisions[id],
                  let state = playbackStates["\(id.rawValue)|\(revision.rawValue)"],
                  !state.completed, state.positionSeconds.isFinite, state.positionSeconds > 0 else { continue }
            if state.durationSeconds > 0, state.positionSeconds >= state.durationSeconds - endMargin { continue }
            // A position adopted from the phone and not moved since is the phone's, not the Mac's:
            // publishing it would echo it back a minute later as a newer record of the Mac's own.
            if let adopted = adoptedPositions[id], abs(adopted - state.positionSeconds) < adoptedEchoTolerance { continue }
            positions.append(.init(
                entryID: id, revision: revision, positionSeconds: state.positionSeconds, updatedAt: state.updatedAt.date))
        }
        return positions
    }
}

#if canImport(WiltedProducer)
extension WiltedMacModelHandoffPlayer {
    /// One publication-profile snapshot carries both the queue and playback proof; empty when the
    /// read fails, so a bad read publishes nothing and the next pass retries.
    func storedPositions() async -> [HandoffCoordinator.StoredPosition] {
        guard let store = model?.store,
              let snapshot = try? await store.podcastLibrarySnapshot(profile: .publication) else { return [] }
        let local = WiltedMacStoredPositions.derive(
            queue: snapshot.podcastQueue.episodeIDs, retired: Set(snapshot.retiredAtByEpisode.keys),
            readyRevisions: snapshot.readyRevisions.mapValues(\.revision.revisionID),
            playbackStates: snapshot.playbackStates,
            completed: Set(snapshot.listeningStates.values.filter { $0.completedAt != nil }.map(\.episodeID)),
            adoptedPositions: adoptedPositions().mapValues(\.positionSeconds))
        return await model?.cloudStoredPositions(
            merging: local, localReadyRevisions: snapshot.readyRevisions.mapValues(\.revision.revisionID)
        ) ?? local
    }

    func acknowledgeStoredPositions(_ positions: [HandoffCoordinator.StoredPosition]) async throws {
        try await model?.acknowledgeCloudStoredPositions(positions)
    }
}

extension WiltedMacModel {
    func cloudStoredPositions(
        merging local: [HandoffCoordinator.StoredPosition],
        localReadyRevisions: [ItemID: RevisionID]
    ) async -> [HandoffCoordinator.StoredPosition] {
        guard let store, let source = cloudProgressSource() else { return local }
        let delivery = source.delivery
        let catalog = source.catalog
        let requiresLocalRevision = source.requiresLocalRevision
        do {
            let checkpoints = try await delivery.pendingPlaybackProgress()
            guard cloudProgressSource().map({ $0.delivery === delivery }) == true,
                  self.store === store else { return local }
            var merged = Dictionary(local.map { ($0.entryID, $0) }, uniquingKeysWith: { first, _ in first })
            for checkpoint in checkpoints {
                guard checkpoint.scope == delivery.scope,
                      let entry = catalog.entries.first(where: {
                          $0.entryID == checkpoint.entryID && $0.state == .ready
                              && $0.revisionID == checkpoint.revisionID && !$0.isTombstone
                      }), entry.revisionID == checkpoint.position.revision,
                      !checkpoint.position.isPlaying else { continue }
                if let localRevision = localReadyRevisions[checkpoint.entryID],
                   localRevision != checkpoint.revisionID { continue }
                if requiresLocalRevision,
                   localReadyRevisions[checkpoint.entryID] != checkpoint.revisionID { continue }
                let candidate = HandoffCoordinator.StoredPosition(
                    entryID: checkpoint.entryID, revision: checkpoint.revisionID,
                    positionSeconds: checkpoint.position.positionSeconds,
                    updatedAt: checkpoint.position.publishedAt)
                if let existing = merged[checkpoint.entryID] {
                    guard existing.revision == candidate.revision else { continue }
                    if (candidate.updatedAt ?? .distantPast) > (existing.updatedAt ?? .distantPast) {
                        merged[checkpoint.entryID] = candidate
                    }
                } else {
                    merged[checkpoint.entryID] = candidate
                }
            }
            return merged.values.sorted { $0.entryID.rawValue < $1.entryID.rawValue }
        } catch {
            return local
        }
    }

    func acknowledgeCloudStoredPositions(_ resolved: [HandoffCoordinator.StoredPosition]) async throws {
        guard !resolved.isEmpty, let store, let source = cloudProgressSource() else { return }
        let delivery = source.delivery
        let catalog = source.catalog
        let requiresLocalRevision = source.requiresLocalRevision
        let checkpoints = try await delivery.pendingPlaybackProgress()
        guard cloudProgressSource().map({ $0.delivery === delivery }) == true,
              self.store === store else { return }
        for checkpoint in checkpoints {
            guard let position = resolved.first(where: {
                $0.entryID == checkpoint.entryID && $0.revision == checkpoint.revisionID
                    && $0.positionSeconds == checkpoint.position.positionSeconds
                    && $0.updatedAt == checkpoint.position.publishedAt
            }), checkpoint.scope == delivery.scope,
               catalog.entries.contains(where: {
                   $0.entryID == position.entryID && $0.state == .ready
                       && $0.revisionID == position.revision && !$0.isTombstone
               }) else {
                continue
            }
            if requiresLocalRevision,
               try await store.readyRevision(for: position.entryID, revisionID: position.revision) == nil { continue }
            try await delivery.acknowledgePlaybackProgress(checkpoint)
        }
        guard let mirror = source.mirrorDelivery, mirror.scope != delivery.scope else { return }
        for checkpoint in try await mirror.pendingPlaybackProgress() {
            guard let position = resolved.first(where: {
                $0.entryID == checkpoint.entryID && $0.revision == checkpoint.revisionID
                    && $0.positionSeconds == checkpoint.position.positionSeconds
                    && $0.updatedAt == checkpoint.position.publishedAt
            }), checkpoint.scope == mirror.scope,
               catalog.entries.contains(where: {
                   $0.entryID == position.entryID && $0.state == .ready
                       && $0.revisionID == position.revision && !$0.isTombstone
               }) else {
                continue
            }
            guard try await store.readyRevision(for: position.entryID, revisionID: position.revision) != nil else {
                continue
            }
            try await mirror.acknowledgePlaybackProgress(checkpoint)
        }
    }

    private func cloudProgressSource() -> (delivery: CloudDelivery, mirrorDelivery: CloudDelivery?,
                                            catalog: CloudCatalogSnapshot, requiresLocalRevision: Bool)? {
        if let scope = cloudAuthorityScope, let delivery = cloudDelivery,
           delivery.scope == scope, let catalog = cloudCatalogSnapshot, catalog.scope == scope {
            return (delivery, nil, catalog, false)
        }
        if let delivery = cloudDelivery, let handback = cloudHandbackSnapshot,
           handback.scope == delivery.scope, let authority = cloudHandbackAuthority,
           authority.scope.ownerID == handback.scope.ownerID,
           authority.scope.projectID == handback.scope.projectID,
           authority.scope.producerID == handback.scope.producerID,
           authority.scope.feedID == handback.scope.feedID,
           authority.scope.protocolVersion == handback.scope.protocolVersion,
           authority.scope.epoch < Int.max, handback.scope.epoch == authority.scope.epoch + 1 {
            let mirror = cloudHandbackDelivery?.scope == authority.scope ? cloudHandbackDelivery : nil
            return (delivery, mirror, handback.catalog, true)
        }
        if let delivery = cloudHandbackDelivery, let handback = cloudHandbackSnapshot,
           delivery.scope == handback.scope, handback.scope == cloudHandbackAuthority?.scope {
            return (delivery, nil, handback.catalog, true)
        }
        return nil
    }
}
#endif

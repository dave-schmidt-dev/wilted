import Foundation
import SwiftData
import WiltedDomain

/// Counts the committed changes to one library store, so a decoded snapshot can be reused until
/// the next one. Every store method saves through its own `ModelContext`, so the count is advanced
/// by `ModelContext.didSave` for any context on this store's database file, and by hand for the
/// chapter files that live beside it. The count only ever grows.
final class LocalLibraryChangeTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var count: UInt64 = 0
    private var observer: (any NSObjectProtocol)?

    init(container: ModelContainer, url: URL) {
        let path = Self.canonicalPath(url)
        observer = NotificationCenter.default.addObserver(
            forName: ModelContext.didSave, object: nil, queue: nil
        ) { [weak self, weak container] note in
            // A notification from another store's context is not a change here. One that names no
            // context cannot be placed, so it counts.
            if let context = note.object as? ModelContext {
                let other = context.container
                guard other === container || other.configurations.contains(where: { Self.canonicalPath($0.url) == path })
                else { return }
            }
            self?.bump()
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    var generation: UInt64 { lock.withLock { count } }

    func bump() { lock.withLock { count &+= 1 } }

    private static func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }
}

extension LocalLibraryStore {
    typealias PodcastLibraryIdentity = (
        library: PodcastLibrarySnapshot, associations: [PodcastEpisodeAssociation],
        states: [ItemID: PodcastEpisodeLogicalState]
    )

    /// Advances on every committed save to this store and every chapter file write or removal.
    /// Readers compare it before and after a read to know the read saw one unchanged state.
    public nonisolated var changeGeneration: UInt64 { changeTracker.generation }

    /// The publication snapshot, decoded once per store change. An idle sync round that finds the
    /// store unchanged reuses it and decodes nothing. `podcastLibrarySnapshot` itself stays
    /// uncached, so the library screen always reads the store.
    public func cachedPublicationSnapshot() throws -> PodcastLibrarySnapshot {
        let generation = changeTracker.generation
        if let cache = publicationSnapshotCache, cache.generation == generation { return cache.snapshot }
        let snapshot = try podcastLibrarySnapshot(profile: .publication)
        cachedPublicationDecodeCount += 1
        // A save that landed during the decode may or may not be in `snapshot`, so it is not kept.
        if changeTracker.generation == generation { publicationSnapshotCache = (generation, snapshot) }
        return snapshot
    }

    /// `cachedPublicationSnapshot` with the episode associations and their logical states.
    public func cachedPublicationIdentitySnapshot() throws -> (
        library: PodcastLibrarySnapshot, associations: [PodcastEpisodeAssociation],
        states: [ItemID: PodcastEpisodeLogicalState]
    ) {
        let generation = changeTracker.generation
        if let cache = publicationIdentityCache, cache.generation == generation { return cache.value }
        let value = try podcastLibraryIdentitySnapshot(profile: .publication, library: try cachedPublicationSnapshot())
        if changeTracker.generation == generation { publicationIdentityCache = (generation, value) }
        return value
    }
}

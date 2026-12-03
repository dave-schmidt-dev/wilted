import Foundation
import WiltedDomain
import WiltedLibrary
import WiltedProducer

/// Durable account-scoped author evidence and the captured obligation that must be retried.
/// The date is absent until every captured mutation and its sent token are acknowledged.
struct WiltedMacLibraryPublicationPending: Codable, Equatable, Sendable {
    var id: String
    var writerDeviceID: String
    var captured: [LibraryChange]
    var remaining: [LibraryChange]
    var contentAcknowledged = false
    var sentToken: LibraryChangeToken?
    var publishedAt: Date?

    func receipt() throws -> LibraryPublication? {
        guard let publishedAt else { return nil }
        return try LibraryPublication(id: id, publishedAt: publishedAt, writerDeviceID: writerDeviceID)
    }
}

struct WiltedMacLibraryPublicationEnvelope: Codable, Equatable, Sendable {
    var schemaVersion = 1
    var ownerToken: String
    var pending: WiltedMacLibraryPublicationPending?
    var fulfilled: LibraryPublication?

    func validate(for owner: String) throws {
        guard schemaVersion == 1, !owner.isEmpty, ownerToken == owner else {
            throw LibraryTransportError.transport("publication sidecar has an unsupported owner or schema")
        }
        if let pending {
            guard !pending.id.isEmpty, !pending.writerDeviceID.isEmpty,
                  !pending.captured.isEmpty,
                  Set(pending.captured.map(\.key)).count == pending.captured.count,
                  Set(pending.remaining.map(\.key)).count == pending.remaining.count,
                  pending.remaining.allSatisfy({ pending.captured.contains($0) }),
                  pending.contentAcknowledged || !pending.remaining.isEmpty,
                  !pending.contentAcknowledged || pending.remaining.isEmpty,
                  pending.publishedAt == nil || pending.contentAcknowledged else {
                throw LibraryTransportError.transport("publication sidecar contains an invalid obligation")
            }
            _ = try pending.receipt()
        }
    }
}

/// Uses the existing opaque Producer sync-state sidecar, keeping historical accounts separate.
/// Persistence failures propagate; remote receipt acknowledgement alone is never local success.
struct WiltedMacLibraryPublicationStore: Sendable {
    var loadBytes: @Sendable (String) async throws -> Data?
    var saveBytes: @Sendable (String, Data) async throws -> Void

    static func key(for owner: String) -> String { "library-author-publication:\(owner)" }

    static func store(_ store: LocalLibraryStore) -> Self {
        Self(loadBytes: { try await store.syncState(for: $0)?.engineState },
             saveBytes: { try await store.save(syncState: LocalLibrarySyncState(key: $0, engineState: $1)) })
    }

    func load(owner: String) async throws -> WiltedMacLibraryPublicationEnvelope {
        guard !owner.isEmpty else { throw WiltedMacLibraryAccountError.notApproved }
        guard let bytes = try await loadBytes(Self.key(for: owner)) else {
            return WiltedMacLibraryPublicationEnvelope(ownerToken: owner)
        }
        let envelope = try JSONDecoder().decode(WiltedMacLibraryPublicationEnvelope.self, from: bytes)
        try envelope.validate(for: owner)
        return envelope
    }

    /// Display-only read of the last-approved owner. Revalidates the binding after the sidecar awaits.
    func displayPublication(binding: LocalLibraryAccountBinding,
        currentBinding: @Sendable () async throws -> LocalLibraryAccountBinding?) async throws -> LibraryPublication? {
        guard let owner = binding.ownerToken, [.bound, .quarantined].contains(binding.state) else { return nil }
        let value = try await load(owner: owner).fulfilled
        guard try await currentBinding() == binding else { throw LibraryTransportError.superseded }
        return value
    }

    func save(_ envelope: WiltedMacLibraryPublicationEnvelope) async throws {
        try envelope.validate(for: envelope.ownerToken)
        try await saveBytes(Self.key(for: envelope.ownerToken), JSONEncoder().encode(envelope))
    }
}

/// The publisher's view of the server and the fetch position it was read at, saved as one value so
/// the position is never ahead of the baseline it describes. A relaunch fetches only the changes
/// since `token` and applies them to this copy, instead of reading the zone's whole history again.
/// `playbackPairs` are the device and entry pairs the poller knew, which the whole-zone read used to
/// teach it; a resumed launch restores them so an idle device's changed progress is still read.
/// Schema 1 (without pairs) is not trusted and costs one whole-zone read.
struct WiltedMacLibraryPublishedBaseline: Codable, Equatable, Sendable {
    static let currentSchema = 2
    var schemaVersion = Self.currentSchema
    var ownerToken: String
    var token: LibraryChangeToken
    var sources: [LibrarySource]
    var entries: [LibraryEntry]
    var slots: [QueueSlot]
    var listening: [ListeningRecord]
    var notebookEntries: [LibraryNotebookEntry]
    var versions: [LibraryRecordKey: UInt64]
    var playbackPairs: [LibraryPlaybackPair]

    init(ownerToken: String, token: LibraryChangeToken, snapshot: LibrarySnapshot, versions: [LibraryRecordKey: UInt64],
         playbackPairs: Set<LibraryPlaybackPair>) {
        self.playbackPairs = Array(playbackPairs)
        self.ownerToken = ownerToken
        self.token = token
        sources = Array(snapshot.sources.values)
        entries = Array(snapshot.entries.values)
        slots = Array(snapshot.slots.values)
        listening = Array(snapshot.listening.values)
        notebookEntries = Array(snapshot.notebookEntries.values)
        self.versions = versions
    }

    var snapshot: LibrarySnapshot {
        LibrarySnapshot(sources: sources, entries: entries, slots: slots, listening: listening,
                        notebookEntries: notebookEntries)
    }
}

extension WiltedMacLibraryPublicationStore {
    static func baselineKey(for owner: String) -> String { "library-author-baseline:\(owner)" }

    /// The saved baseline for `owner`, or nil when there is none or it cannot be trusted (damaged,
    /// another schema or another account); the caller then seeds from the whole zone once.
    func loadBaseline(owner: String) async -> WiltedMacLibraryPublishedBaseline? {
        guard !owner.isEmpty,
              let bytes = try? await loadBytes(Self.baselineKey(for: owner)), !bytes.isEmpty,
              let value = try? JSONDecoder().decode(WiltedMacLibraryPublishedBaseline.self, from: bytes),
              value.schemaVersion == WiltedMacLibraryPublishedBaseline.currentSchema, value.ownerToken == owner else { return nil }
        return value
    }

    func saveBaseline(_ value: WiltedMacLibraryPublishedBaseline) async throws {
        try await saveBytes(Self.baselineKey(for: value.ownerToken), JSONEncoder().encode(value))
    }
}

extension WiltedMacModel {
    /// Last durable author evidence for the currently approved account, including offline reads.
    /// Later status surfaces may display this date without treating it as mirror equality.
    /// Hydrates saved author evidence without opening the account gate or making a transport call.
    func hydrateSavedLibraryPublication() async {
        guard let store, let controller = librarySyncController, let account = controller.account else { return }
        do {
            guard let binding = try await store.libraryAccountBinding() else { return }
            let value = try await WiltedMacLibraryPublicationStore.store(store).displayPublication(binding: binding,
                currentBinding: { try await store.libraryAccountBinding() })
            guard !Task.isCancelled, !isClosingTemporaryState, librarySyncController === controller,
                  controller.account === account, try await store.libraryAccountBinding() == binding else { return }
            librarySyncActivity.publication = value
            librarySyncActivity.publicationOwner = binding.ownerToken
        } catch { /* Missing/corrupt/superseded author evidence stays unknown; cached library remains. */ }
    }

    func fulfilledLibraryPublication() async throws -> LibraryPublication? {
        try await librarySyncController?.publisher.fulfilledPublication()
    }
}

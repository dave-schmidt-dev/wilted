import Foundation
import WiltedDomain
import WiltedLibrary

/// Per-call counts of what the app asked a `LibraryTransport` to do, keyed by method name
/// (overloads carry their argument label, such as `publish(batch)`).
public struct LibraryTransportCallCounts: Equatable, Sendable, CustomStringConvertible {
    public private(set) var calls: [String: Int] = [:]

    public init() {}

    /// Builds expected counts for assertions; a method absent from `calls` is zero.
    public init(calls: [String: Int]) { self.calls = calls.filter { $0.value != 0 } }

    public subscript(name: String) -> Int { calls[name] ?? 0 }
    public var totalCalls: Int { calls.values.reduce(0, +) }

    mutating func note(_ name: String) { calls[name, default: 0] += 1 }

    /// Counts accumulated since `earlier`.
    public func since(_ earlier: LibraryTransportCallCounts) -> LibraryTransportCallCounts {
        var delta = LibraryTransportCallCounts()
        for (name, count) in calls where count != earlier[name] { delta.calls[name] = count - earlier[name] }
        return delta
    }

    /// `name=count` for every method called, sorted by name.
    public var description: String {
        calls.isEmpty ? "no app calls" : calls.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
    }
}

/// Wraps a `LibraryTransport` and counts each app-level call before forwarding it. Place it
/// after `ThrottledLibraryTransport` to count what the app asks for rather than what the gate admits.
/// Every method is forwarded explicitly, so the protocol's default implementations never mask the
/// wrapped transport.
public final class CountingLibraryTransport: LibraryTransport, @unchecked Sendable {
    public let inner: any LibraryTransport
    private let lock = NSLock()
    private var counts = LibraryTransportCallCounts()

    public init(_ inner: any LibraryTransport) { self.inner = inner }

    public var snapshot: LibraryTransportCallCounts { lock.withLock { counts } }
    public func reset() { lock.withLock { counts = LibraryTransportCallCounts() } }
    private func note(_ name: String) { lock.withLock { counts.note(name) } }

    public var supportsHeadlineProjection: Bool { inner.supportsHeadlineProjection }
    public var notebookCloudWriteMode: NotebookCloudWriteMode { inner.notebookCloudWriteMode }

    public func operationGeneration() async -> UInt64 { note("operationGeneration"); return await inner.operationGeneration() }
    public func verifiedOwnerToken() async -> String? { note("verifiedOwnerToken"); return await inner.verifiedOwnerToken() }
    public func verifyOwner() async throws { note("verifyOwner"); try await inner.verifyOwner() }
    public func expireOwnerLookup() async { note("expireOwnerLookup"); await inner.expireOwnerLookup() }

    public func fetchChanges(since token: LibraryChangeToken?) async throws -> LibraryChangeBatch {
        note("fetchChanges"); return try await inner.fetchChanges(since: token)
    }
    public func push(changes: [PendingLibraryChange]) async throws -> LibraryPushResult {
        note("push"); return try await inner.push(changes: changes)
    }
    public func send(intent: LibraryIntent) async throws { note("send(intent)"); try await inner.send(intent: intent) }
    public func listIntents() async throws -> [LibraryIntent] { note("listIntents"); return try await inner.listIntents() }
    public func publishIntentOutcome(_ outcome: IntentOutcome) async throws {
        note("publishIntentOutcome"); try await inner.publishIntentOutcome(outcome)
    }
    public func send(intents: [LibraryIntent]) async throws -> [String: Result<Void, Error>] {
        note("send(intents)"); return try await inner.send(intents: intents)
    }
    public func publishIntentOutcomes(_ outcomes: [IntentOutcome]) async throws -> [String: Result<Void, Error>] {
        note("publishIntentOutcomes"); return try await inner.publishIntentOutcomes(outcomes)
    }
    public func intentOutcomes() async throws -> [IntentOutcome] { note("intentOutcomes"); return try await inner.intentOutcomes() }
    public func publish(_ record: DevicePlaybackPosition, as channel: PlaybackChannel) async throws {
        note("publish"); try await inner.publish(record, as: channel)
    }
    public func fetchDeviceRecords() async throws -> LibraryDeviceRecords {
        note("fetchDeviceRecords"); return try await inner.fetchDeviceRecords()
    }
    public func fetchDeviceRecords(entries: Set<ItemID>) async throws -> LibraryDeviceRecords {
        note("fetchDeviceRecords(entries)"); return try await inner.fetchDeviceRecords(entries: entries)
    }
    public func publish(_ records: [(record: DevicePlaybackPosition, channel: PlaybackChannel)]) async throws {
        note("publish(batch)"); try await inner.publish(records)
    }
    public func track(devices: [String], entries: [ItemID]) async {
        note("track(devices)"); await inner.track(devices: devices, entries: entries)
    }
    public func track(pairs: Set<LibraryPlaybackPair>) async { note("track(pairs)"); await inner.track(pairs: pairs) }
    public func knownPlaybackPairs() async -> Set<LibraryPlaybackPair> {
        note("knownPlaybackPairs"); return await inner.knownPlaybackPairs()
    }
    public func poll(_ options: LibraryPollOptions) async throws -> LibraryPollResult {
        note("poll"); return try await inner.poll(options)
    }
    public func publishMedia(offer: LibraryMediaOffer, fileURL: URL) async throws {
        note("publishMedia"); try await inner.publishMedia(offer: offer, fileURL: fileURL)
    }
    public func mediaOffers() async throws -> [LibraryMediaOffer] { note("mediaOffers"); return try await inner.mediaOffers() }
    public func fetchMedia(_ offer: LibraryMediaOffer, progress: @escaping MediaProgressHandler) async throws -> URL {
        note("fetchMedia"); return try await inner.fetchMedia(offer, progress: progress)
    }
    public func removeMedia(entryID: ItemID) async throws { note("removeMedia"); try await inner.removeMedia(entryID: entryID) }
    public func publishStats(_ stats: LibraryStats) async throws { note("publishStats"); try await inner.publishStats(stats) }
    public func readStats() async throws -> LibraryStats? { note("readStats"); return try await inner.readStats() }
    public func publishBulletins(_ bulletins: LibraryBulletins) async throws {
        note("publishBulletins"); try await inner.publishBulletins(bulletins)
    }
    public func fetchBulletins() async throws -> LibraryBulletins? { note("fetchBulletins"); return try await inner.fetchBulletins() }
    public func publishHeadlineProjection(_ projection: LibraryHeadlineProjection) async throws {
        note("publishHeadlineProjection"); try await inner.publishHeadlineProjection(projection)
    }
    public func fetchHeadlineProjection() async throws -> LibraryHeadlineProjection? {
        note("fetchHeadlineProjection"); return try await inner.fetchHeadlineProjection()
    }
    public func publishPublication(_ publication: LibraryPublication) async throws {
        note("publishPublication"); try await inner.publishPublication(publication)
    }
    public func readPublication() async throws -> LibraryPublication? { note("readPublication"); return try await inner.readPublication() }
    public func publishTranscript(_ transcript: LibraryTranscript) async throws {
        note("publishTranscript"); try await inner.publishTranscript(transcript)
    }
    public func transcript(entryID: ItemID, revisionID: RevisionID) async throws -> LibraryTranscript? {
        note("transcript"); return try await inner.transcript(entryID: entryID, revisionID: revisionID)
    }
    public func removeTranscript(entryID: ItemID) async throws {
        note("removeTranscript"); try await inner.removeTranscript(entryID: entryID)
    }
    public func announceDevice(_ announcement: LibraryDeviceAnnouncement) async throws {
        note("announceDevice"); try await inner.announceDevice(announcement)
    }
    public func fetchDeviceDirectory() async throws -> LibraryDeviceDirectory? {
        note("fetchDeviceDirectory"); return try await inner.fetchDeviceDirectory()
    }
    public func publishDeviceLink(_ link: LibraryDeviceLink) async throws {
        note("publishDeviceLink"); try await inner.publishDeviceLink(link)
    }
    public func deleteDeviceLink(deviceID: String) async throws {
        note("deleteDeviceLink"); try await inner.deleteDeviceLink(deviceID: deviceID)
    }
    public func fetchDeviceLink() async throws -> LibraryDeviceLink? { note("fetchDeviceLink"); return try await inner.fetchDeviceLink() }
    public func sendPhoneWakeIfDue(now: Date) async throws {
        note("sendPhoneWakeIfDue"); try await inner.sendPhoneWakeIfDue(now: now)
    }
    public func commitFetchedState(_ token: LibraryChangeToken?) async throws {
        note("commitFetchedState"); try await inner.commitFetchedState(token)
    }
    public func commitSentState(_ token: LibraryChangeToken?) async throws {
        note("commitSentState"); try await inner.commitSentState(token)
    }
}

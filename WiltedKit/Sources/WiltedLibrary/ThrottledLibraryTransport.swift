import Foundation
import WiltedDomain

/// A `LibraryTransport` whose every server call goes through one shared `TransportGate`.
///
/// Wrapping the transport once, where it is built, is what makes the gate shared: the poller, the
/// handoff coordinator, the library publisher, intents and media all hold the wrapper, so a rate
/// limit any of them meets pauses all of them, and none of them needs its own retry timer.
/// Local bookkeeping (`operationGeneration`, the two commit calls) never touches the server and is
/// not gated.
public struct ThrottledLibraryTransport: LibraryTransport {
    private let inner: any LibraryTransport
    public let gate: TransportGate
    public var supportsHeadlineProjection: Bool { inner.supportsHeadlineProjection }
    public var notebookCloudWriteMode: NotebookCloudWriteMode { inner.notebookCloudWriteMode }

    public init(wrapping inner: any LibraryTransport, gate: TransportGate) {
        self.inner = inner
        self.gate = gate
    }

    public func operationGeneration() async -> UInt64 { await inner.operationGeneration() }
    public func verifiedOwnerToken() async -> String? { await inner.verifiedOwnerToken() }
    public func verifyOwner() async throws { try await gate.run(priority: .ownerAction) { try await inner.verifyOwner() } }
    public func expireOwnerLookup() async { await inner.expireOwnerLookup() }

    public func fetchChanges(since token: LibraryChangeToken?) async throws -> LibraryChangeBatch {
        try await gate.run(priority: .poll) { try await inner.fetchChanges(since: token) }
    }

    public func push(changes: [PendingLibraryChange]) async throws -> LibraryPushResult {
        try await gate.run(priority: .background) { try await inner.push(changes: changes) }
    }

    public func send(intent: LibraryIntent) async throws {
        try await gate.run(priority: .ownerAction) { try await inner.send(intent: intent) }
    }

    /// One gate admission for the whole batch, so a rate limit it meets closes the gate once.
    public func send(intents: [LibraryIntent]) async throws -> [String: Result<Void, Error>] {
        try await gate.run(priority: .ownerAction) { try await inner.send(intents: intents) }
    }

    public func listIntents() async throws -> [LibraryIntent] {
        try await gate.run(priority: .poll) { try await inner.listIntents() }
    }

    public func publishIntentOutcome(_ outcome: IntentOutcome) async throws {
        try await gate.run(priority: .background) { try await inner.publishIntentOutcome(outcome) }
    }

    public func publishIntentOutcomes(_ outcomes: [IntentOutcome]) async throws -> [String: Result<Void, Error>] {
        try await gate.run(priority: .background) { try await inner.publishIntentOutcomes(outcomes) }
    }

    public func intentOutcomes() async throws -> [IntentOutcome] {
        try await gate.run(priority: .poll) { try await inner.intentOutcomes() }
    }

    public func publish(_ record: DevicePlaybackPosition, as channel: PlaybackChannel) async throws {
        try await gate.run(priority: .handoff) { try await inner.publish(record, as: channel) }
    }

    public func fetchDeviceRecords() async throws -> LibraryDeviceRecords {
        try await gate.run(priority: .handoff) { try await inner.fetchDeviceRecords() }
    }

    public func fetchDeviceRecords(entries: Set<ItemID>) async throws -> LibraryDeviceRecords {
        try await gate.run(priority: .handoff) { try await inner.fetchDeviceRecords(entries: entries) }
    }

    /// Local bookkeeping, not a request: it does not wait at the gate.
    public func track(devices: [String], entries: [ItemID]) async {
        await inner.track(devices: devices, entries: entries)
    }

    /// Local bookkeeping, not a request: it does not wait at the gate.
    public func track(pairs: Set<LibraryPlaybackPair>) async { await inner.track(pairs: pairs) }

    public func knownPlaybackPairs() async -> Set<LibraryPlaybackPair> { await inner.knownPlaybackPairs() }

    public func publish(_ records: [(record: DevicePlaybackPosition, channel: PlaybackChannel)]) async throws {
        try await gate.run(priority: .handoff) { try await inner.publish(records) }
    }

    public func poll(_ options: LibraryPollOptions) async throws -> LibraryPollResult {
        try await gate.run(priority: .poll) { try await inner.poll(options) }
    }

    public func publishMedia(offer: LibraryMediaOffer, fileURL: URL) async throws {
        try await gate.run(priority: .background) { try await inner.publishMedia(offer: offer, fileURL: fileURL) }
    }

    public func mediaOffers() async throws -> [LibraryMediaOffer] {
        try await gate.run(priority: .poll) { try await inner.mediaOffers() }
    }

    public func fetchMedia(_ offer: LibraryMediaOffer, progress: @escaping MediaProgressHandler) async throws -> URL {
        try await gate.run(priority: .ownerAction) { try await inner.fetchMedia(offer, progress: progress) }
    }

    public func removeMedia(entryID: ItemID) async throws {
        try await gate.run(priority: .background) { try await inner.removeMedia(entryID: entryID) }
    }

    public func publishStats(_ stats: LibraryStats) async throws {
        try await gate.run(priority: .background) { try await inner.publishStats(stats) }
    }

    public func readStats() async throws -> LibraryStats? {
        try await gate.run(priority: .poll) { try await inner.readStats() }
    }

    public func publishBulletins(_ bulletins: LibraryBulletins) async throws {
        try await gate.run(priority: .background) { try await inner.publishBulletins(bulletins) }
    }

    public func fetchBulletins() async throws -> LibraryBulletins? {
        try await gate.run(priority: .poll) { try await inner.fetchBulletins() }
    }

    public func publishHeadlineProjection(_ projection: LibraryHeadlineProjection) async throws {
        try await gate.run(priority: .background) { try await inner.publishHeadlineProjection(projection) }
    }

    public func fetchHeadlineProjection() async throws -> LibraryHeadlineProjection? {
        try await gate.run(priority: .poll) { try await inner.fetchHeadlineProjection() }
    }

    public func publishPublication(_ publication: LibraryPublication) async throws {
        try await gate.run(priority: .background) { try await inner.publishPublication(publication) }
    }

    public func readPublication() async throws -> LibraryPublication? {
        try await gate.run(priority: .poll) { try await inner.readPublication() }
    }

    public func publishTranscript(_ transcript: LibraryTranscript) async throws {
        try await gate.run(priority: .background) { try await inner.publishTranscript(transcript) }
    }

    public func transcript(entryID: ItemID, revisionID: RevisionID) async throws -> LibraryTranscript? {
        try await gate.run(priority: .poll) { try await inner.transcript(entryID: entryID, revisionID: revisionID) }
    }

    public func removeTranscript(entryID: ItemID) async throws {
        try await gate.run(priority: .background) { try await inner.removeTranscript(entryID: entryID) }
    }

    public func announceDevice(_ announcement: LibraryDeviceAnnouncement) async throws {
        try await gate.run(priority: .background) { try await inner.announceDevice(announcement) }
    }

    public func fetchDeviceDirectory() async throws -> LibraryDeviceDirectory? {
        try await gate.run(priority: .poll) { try await inner.fetchDeviceDirectory() }
    }

    public func publishDeviceLink(_ link: LibraryDeviceLink) async throws {
        try await gate.run(priority: .background) { try await inner.publishDeviceLink(link) }
    }

    public func deleteDeviceLink(deviceID: String) async throws {
        try await gate.run(priority: .ownerAction) { try await inner.deleteDeviceLink(deviceID: deviceID) }
    }

    public func fetchDeviceLink() async throws -> LibraryDeviceLink? {
        try await gate.run(priority: .poll) { try await inner.fetchDeviceLink() }
    }

    /// Skipped while the gate is closed. The wake check often sends nothing, so it must never be the
    /// probe that reopens a closed gate or take the probe slot from a real request.
    public func sendPhoneWakeIfDue(now: Date) async throws {
        guard await gate.state == nil else { return }
        try await gate.run(priority: .background) { try await inner.sendPhoneWakeIfDue(now: now) }
    }

    @discardableResult
    public func ensurePhoneWakeSubscription() async -> Bool {
        // Skipped while the gate is closed, for the same reason as the wake check.
        guard await gate.state == nil else { return false }
        do {
            return try await gate.run(priority: .background) { await inner.ensurePhoneWakeSubscription() }
        } catch {
            return false
        }
    }

    public func commitFetchedState(_ token: LibraryChangeToken?) async throws {
        try await inner.commitFetchedState(token)
    }

    public func commitSentState(_ token: LibraryChangeToken?) async throws {
        try await inner.commitSentState(token)
    }
}

extension LibraryTransport {
    /// Returns the optional reading-audio service provided by the active library backend.
    public func storyAudioService() throws -> any LibraryStoryAudioTransport {
        guard let service = self as? any LibraryStoryAudioTransport else {
            throw LibraryTransportError.transport("This library connection does not support narrated stories.")
        }
        return service
    }
}

extension ThrottledLibraryTransport: LibraryStoryAudioTransport {
    public func publishStoryAudio(offer: LibraryStoryAudioOffer, fileURL: URL, expectedOwner: String) async throws {
        try await gate.run(priority: .background) {
            try await inner.storyAudioService().publishStoryAudio(offer: offer, fileURL: fileURL, expectedOwner: expectedOwner)
        }
    }

    public func fetchStoryAudio(_ offer: LibraryStoryAudioOffer, expectedOwner: String,
                                progress: @escaping MediaProgressHandler) async throws -> URL {
        try await gate.run(priority: .ownerAction) {
            try await inner.storyAudioService().fetchStoryAudio(offer, expectedOwner: expectedOwner, progress: progress)
        }
    }

    public func removeStoryAudio(_ offer: LibraryStoryAudioOffer, expectedOwner: String) async throws {
        try await gate.run(priority: .background) {
            try await inner.storyAudioService().removeStoryAudio(offer, expectedOwner: expectedOwner)
        }
    }

    public func publishListenNextStatus(_ status: LibraryListenNextStatus, expectedOwner: String) async throws {
        try await gate.run(priority: .background) {
            try await inner.storyAudioService().publishListenNextStatus(status, expectedOwner: expectedOwner)
        }
    }

    public func listenNextStatuses(requestIDs: Set<String>, expectedOwner: String) async throws -> [LibraryListenNextStatus] {
        guard !requestIDs.isEmpty else { return [] }
        return try await gate.run(priority: .poll) {
            try await inner.storyAudioService().listenNextStatuses(requestIDs: requestIDs, expectedOwner: expectedOwner)
        }
    }
}

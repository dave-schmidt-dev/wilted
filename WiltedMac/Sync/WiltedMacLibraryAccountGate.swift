import Foundation
import WiltedDomain
import WiltedLibrary

/// Why a library server call was refused. Carries no account identifier.
enum WiltedMacLibraryAccountError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The account is not approved for sending, so the call never reached the transport.
    case notApproved

    var description: String { "library sync is paused until the iCloud account is confirmed" }
}

// MARK: - Gate

/// The open/closed state every library server call checks, plus the generation that
/// invalidates work admitted before a close. Closing bumps the generation; reopening does not,
/// so a call admitted before a close can never complete after a reopen either.
final class WiltedMacLibraryAccountGate: @unchecked Sendable {
    private let lock = NSLock()
    private var open: Bool
    private var generationValue: UInt64 = 0
    private var invalidationHandlers: [@Sendable () -> Void] = []

    init(open: Bool) { self.open = open }

    var isOpen: Bool { lock.withLock { open } }
    var generation: UInt64 { lock.withLock { generationValue } }

    /// Registers a closure called immediately whenever the gate closes or its generation moves.
    func addInvalidationHandler(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { invalidationHandlers.append(handler) }
    }

    /// Admits one call, returning the generation it must still hold when it finishes.
    func admit() throws -> UInt64 {
        try lock.withLock {
            guard open else { throw WiltedMacLibraryAccountError.notApproved }
            return generationValue
        }
    }

    /// Throws `superseded` when the gate closed (or closed and reopened) since `generation`.
    func verify(_ generation: UInt64) throws {
        try lock.withLock {
            guard open, generationValue == generation else { throw LibraryTransportError.superseded }
        }
    }

    func close() {
        let handlers = lock.withLock { () -> [@Sendable () -> Void] in
            open = false
            generationValue &+= 1
            return invalidationHandlers
        }
        for handler in handlers { handler() }
    }

    func reopen() { lock.withLock { open = true } }
}

/// A `LibraryTransport` whose every call, local commits included, runs only while the account
/// gate is open and returns only if it is still open at the same generation. A result that
/// arrives after an account change is discarded as `superseded`, so nothing it carried is
/// written locally. Wrap it inside `ThrottledLibraryTransport`, so admission happens when the
/// call actually runs, after any throttle wait.
struct WiltedMacAccountGatedLibraryTransport: LibraryTransport {
    let inner: any LibraryTransport
    let gate: WiltedMacLibraryAccountGate
    var supportsHeadlineProjection: Bool { inner.supportsHeadlineProjection }
    var notebookCloudWriteMode: NotebookCloudWriteMode { inner.notebookCloudWriteMode }

    /// Runs `operation` under the gate; used for calls made outside the protocol (discovery).
    func run<Result: Sendable>(_ operation: () async throws -> Result) async throws -> Result {
        let generation = try gate.admit()
        let result = try await operation()
        try gate.verify(generation)
        return result
    }

    /// Changes whenever the inner transport's generation or the account gate's does.
    func operationGeneration() async -> UInt64 { await inner.operationGeneration() &+ gate.generation }
    func verifiedOwnerToken() async -> String? {
        try? await run { await inner.verifiedOwnerToken() }
    }
    func verifyOwner() async throws { try await run { try await inner.verifyOwner() } }

    func fetchChanges(since token: LibraryChangeToken?) async throws -> LibraryChangeBatch {
        try await run { try await inner.fetchChanges(since: token) }
    }
    func push(changes: [PendingLibraryChange]) async throws -> LibraryPushResult {
        try await run { try await inner.push(changes: changes) }
    }
    func send(intent: LibraryIntent) async throws { try await run { try await inner.send(intent: intent) } }
    /// One hold check for the whole batch: admitted once, verified once when it returns.
    func send(intents: [LibraryIntent]) async throws -> [String: Result<Void, Error>] {
        try await run { try await inner.send(intents: intents) }
    }
    func listIntents() async throws -> [LibraryIntent] { try await run { try await inner.listIntents() } }
    func publishIntentOutcome(_ outcome: IntentOutcome) async throws {
        try await run { try await inner.publishIntentOutcome(outcome) }
    }
    func publishIntentOutcomes(_ outcomes: [IntentOutcome]) async throws -> [String: Result<Void, Error>] {
        try await run { try await inner.publishIntentOutcomes(outcomes) }
    }
    func intentOutcomes() async throws -> [IntentOutcome] { try await run { try await inner.intentOutcomes() } }
    func publish(_ record: DevicePlaybackPosition, as channel: PlaybackChannel) async throws {
        try await run { try await inner.publish(record, as: channel) }
    }
    func fetchDeviceRecords() async throws -> LibraryDeviceRecords {
        try await run { try await inner.fetchDeviceRecords() }
    }
    func fetchDeviceRecords(entries: Set<ItemID>) async throws -> LibraryDeviceRecords {
        try await run { try await inner.fetchDeviceRecords(entries: entries) }
    }
    func publish(_ records: [(record: DevicePlaybackPosition, channel: PlaybackChannel)]) async throws {
        let generation = try gate.admit()
        try await inner.publish(records)  // The tuple array is not Sendable, so not through `run`.
        try gate.verify(generation)
    }
    func poll(_ options: LibraryPollOptions) async throws -> LibraryPollResult {
        try await run { try await inner.poll(options) }
    }
    /// Local bookkeeping, not a request, so it is not gated; the publisher verifies its own context.
    func track(pairs: Set<LibraryPlaybackPair>) async { await inner.track(pairs: pairs) }
    func knownPlaybackPairs() async -> Set<LibraryPlaybackPair> { await inner.knownPlaybackPairs() }
    func publishMedia(offer: LibraryMediaOffer, fileURL: URL) async throws {
        try await run { try await inner.publishMedia(offer: offer, fileURL: fileURL) }
    }
    func mediaOffers() async throws -> [LibraryMediaOffer] { try await run { try await inner.mediaOffers() } }
    func fetchMedia(_ offer: LibraryMediaOffer, progress: @escaping MediaProgressHandler) async throws -> URL {
        try await run { try await inner.fetchMedia(offer, progress: progress) }
    }
    func removeMedia(entryID: ItemID) async throws { try await run { try await inner.removeMedia(entryID: entryID) } }
    func publishStats(_ stats: LibraryStats) async throws { try await run { try await inner.publishStats(stats) } }
    func readStats() async throws -> LibraryStats? { try await run { try await inner.readStats() } }
    func publishBulletins(_ bulletins: LibraryBulletins) async throws {
        try await run { try await inner.publishBulletins(bulletins) }
    }
    func sendPhoneWakeIfDue(now: Date) async throws {
        try await run { try await inner.sendPhoneWakeIfDue(now: now) }
    }
    @discardableResult
    func ensurePhoneWakeSubscription() async -> Bool {
        (try? await run { await inner.ensurePhoneWakeSubscription() }) ?? false
    }
    func fetchBulletins() async throws -> LibraryBulletins? { try await run { try await inner.fetchBulletins() } }
    func publishHeadlineProjection(_ projection: LibraryHeadlineProjection) async throws {
        try await run { try await inner.publishHeadlineProjection(projection) }
    }
    func fetchHeadlineProjection() async throws -> LibraryHeadlineProjection? {
        try await run { try await inner.fetchHeadlineProjection() }
    }
    func publishPublication(_ publication: LibraryPublication) async throws {
        try await run { try await inner.publishPublication(publication) }
    }
    func readPublication() async throws -> LibraryPublication? {
        try await run { try await inner.readPublication() }
    }
    func publishTranscript(_ transcript: LibraryTranscript) async throws {
        try await run { try await inner.publishTranscript(transcript) }
    }
    func transcript(entryID: ItemID, revisionID: RevisionID) async throws -> LibraryTranscript? {
        try await run { try await inner.transcript(entryID: entryID, revisionID: revisionID) }
    }
    func removeTranscript(entryID: ItemID) async throws {
        try await run { try await inner.removeTranscript(entryID: entryID) }
    }
    func announceDevice(_ announcement: LibraryDeviceAnnouncement) async throws {
        try await run { try await inner.announceDevice(announcement) }
    }
    func fetchDeviceDirectory() async throws -> LibraryDeviceDirectory? { try await run { try await inner.fetchDeviceDirectory() } }
    func publishDeviceLink(_ link: LibraryDeviceLink) async throws { try await run { try await inner.publishDeviceLink(link) } }
    func deleteDeviceLink(deviceID: String) async throws { try await run { try await inner.deleteDeviceLink(deviceID: deviceID) } }
    func fetchDeviceLink() async throws -> LibraryDeviceLink? { try await run { try await inner.fetchDeviceLink() } }
    func commitFetchedState(_ token: LibraryChangeToken?) async throws {
        try await run { try await inner.commitFetchedState(token) }
    }
    func commitSentState(_ token: LibraryChangeToken?) async throws {
        try await run { try await inner.commitSentState(token) }
    }
}

extension WiltedMacAccountGatedLibraryTransport: LibraryStoryAudioTransport {
    func publishStoryAudio(offer: LibraryStoryAudioOffer, fileURL: URL, expectedOwner: String) async throws {
        try await run { try await inner.storyAudioService().publishStoryAudio(offer: offer, fileURL: fileURL, expectedOwner: expectedOwner) }
    }

    func fetchStoryAudio(_ offer: LibraryStoryAudioOffer, expectedOwner: String,
                         progress: @escaping MediaProgressHandler) async throws -> URL {
        let generation = try gate.admit()
        let file = try await inner.storyAudioService().fetchStoryAudio(offer, expectedOwner: expectedOwner, progress: progress)
        do {
            try gate.verify(generation)
            return file
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    func removeStoryAudio(_ offer: LibraryStoryAudioOffer, expectedOwner: String) async throws {
        try await run { try await inner.storyAudioService().removeStoryAudio(offer, expectedOwner: expectedOwner) }
    }

    func publishListenNextStatus(_ status: LibraryListenNextStatus, expectedOwner: String) async throws {
        try await run { try await inner.storyAudioService().publishListenNextStatus(status, expectedOwner: expectedOwner) }
    }

    func listenNextStatuses(requestIDs: Set<String>, expectedOwner: String) async throws -> [LibraryListenNextStatus] {
        try await run { try await inner.storyAudioService().listenNextStatuses(requestIDs: requestIDs, expectedOwner: expectedOwner) }
    }
}

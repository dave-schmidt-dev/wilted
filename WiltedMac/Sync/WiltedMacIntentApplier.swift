import Foundation
import OSLog
import WiltedDomain
import WiltedLibrary
import WiltedProducer

private let applierLog = Logger(subsystem: "com.zerodelta.wilted", category: "MacIntentApplier")

enum WiltedMacDatedDecisionResult { case applied, superseded, failed, notApplicable }

// MARK: - Host

/// What the Mac knows about one entry, as far as a phone decision is concerned.
enum WiltedMacDecisionEntryState: Equatable, Sendable {
    case unknown
    /// On the Mac's lists: `queued` when it holds a Larder slot, `started` when listening began.
    case live(queued: Bool, started: Bool)
    case retired
    case dismissed
}

/// What a phone reorder came to on the Mac: the store's answer, or a storage or owner-Keep failure
/// that is not a queue precondition failing (the phone must not record it as a final rejection).
enum WiltedMacQueueMoveOutcome: Equatable {
    case result(PodcastQueueMoveResult)
    case failed
}

/// The Mac model's decision surface. Each mutating call goes through the model's existing
/// method (so preparation withdrawal, download-on-keep, playback stop and the in-memory refresh
/// all happen), waits for that method's durable work, and answers whether the entry ended in the
/// requested state. Nothing here writes producer state directly (W-INV-005).
@MainActor
protocol WiltedMacDecisionHost: AnyObject {
    /// The durable write-ahead receipt ledger for generic decisions; nil keeps them in memory only.
    var decisionReceipts: (any DecisionIntentReceipting)? { get }
    /// What `applyOwnerIntent` would answer, decided without changing anything; nil when the host
    /// has no dated path for the intent. `.applied` means the effect would go ahead.
    func preflightOwnerIntent(_ intent: LibraryIntent) async -> WiltedMacDatedDecisionResult?
    func applyOwnerIntent(_ intent: LibraryIntent) async -> WiltedMacDatedDecisionResult?
    func decisionState(of entryID: ItemID) -> WiltedMacDecisionEntryState
    func keepEntry(_ entryID: ItemID) async -> Bool
    func skipEntry(_ entryID: ItemID) async -> Bool
    func markEntryDone(_ entryID: ItemID) async -> Bool
    /// Takes a queued entry off the Larder through the row's Remove from Larder; true once it is off.
    func removeEntryFromLarder(_ entryID: ItemID) async -> Bool
    func restoreEntry(_ entryID: ItemID) async -> Bool
    /// Moves `entryID` (every queued member of its group) just after `anchor`, or to the front
    /// when nil, in one awaited durable save. `.moved` and `.unchanged` have recorded the entry's
    /// owner Keep; `.notApplicable` changed nothing; `.failed` is a store or Keep failure.
    func reorderQueueEntry(_ entryID: ItemID, after anchor: ItemID?) async -> WiltedMacQueueMoveOutcome
    /// The same move for a receipted phone reorder: the store marks the reorder's begun receipt in the
    /// move's own save, and a resumed reorder (`moveCompleted`) skips the move and only records the
    /// owner Keep, dated at the intent's original choice time.
    func reorderQueueEntry(
        _ entryID: ItemID, after anchor: ItemID?, receipt: WiltedMacReorderReceipt?
    ) async -> WiltedMacQueueMoveOutcome
    /// Classifies `url` and, when it is a podcast feed with audio, subscribes through the model's
    /// subscription intake; answers what became of it. Persists nothing unless it answers `.added`.
    func subscribeFeed(_ url: URL) async -> WiltedMacAddResult
    /// Classifies `url` and, when it is not a feed, starts the single-article path; answers what
    /// became of it. `.added` means the Mac accepted the article and began preparing it.
    func addArticleLink(_ url: URL) async -> WiltedMacAddResult
    /// Classifies one pasted link and sends it to the matching article or podcast intake.
    func addLink(_ url: URL) async -> WiltedMacAddResult
    /// Files one `adFeedback` intent in the review inbox; true once it is saved (or was already).
    func recordAdFeedback(_ intent: LibraryIntent) async -> Bool
    /// Rechecks and commits a phone Keep or Skip only while the Mac still projects the item as New.
    func commitNewEpisodeIntent(_ intent: LibraryIntent, decidedAt: Date) async -> IntentOutcome?
}

/// The receipt facts a reorder needs: the intent (its id names the begun receipt the move's save
/// marks; its time dates the owner Keep) and whether the receipt already shows the move landed.
struct WiltedMacReorderReceipt: Equatable, Sendable {
    let intent: LibraryIntent
    let moveCompleted: Bool

    var marker: DecisionReorderMarker { DecisionReorderMarker(intentID: intent.id) }
}

extension WiltedMacDecisionHost {
    var decisionReceipts: (any DecisionIntentReceipting)? { nil }
    func preflightOwnerIntent(_ intent: LibraryIntent) async -> WiltedMacDatedDecisionResult? { nil }
    func reorderQueueEntry(
        _ entryID: ItemID, after anchor: ItemID?, receipt: WiltedMacReorderReceipt?
    ) async -> WiltedMacQueueMoveOutcome {
        await reorderQueueEntry(entryID, after: anchor)
    }
    func applyOwnerIntent(_ intent: LibraryIntent) async -> WiltedMacDatedDecisionResult? { nil }
    func recordAdFeedback(_ intent: LibraryIntent) async -> Bool { false }
    func commitNewEpisodeIntent(_ intent: LibraryIntent, decidedAt: Date) async -> IntentOutcome? { nil }
}

/// What the Mac's add path concluded for one phone request.
enum WiltedMacAddResult: Equatable, Sendable {
    case added
    case alreadyFollowed
    case alreadyAdded
    case notAPodcastFeed
    case isAFeed
    case noAudio
    case failed
}

// MARK: - Outcome book

/// Durable record of the outcome the Mac reached for each decision intent, and whether it
/// reached the transport. It exists so a crash between applying an intent and publishing its
/// answer neither re-applies the intent (the ledger prevents that) nor leaves the phone waiting
/// forever: the saved outcome is republished. An outcome is immutable, so a republish is safe.
actor WiltedMacIntentOutcomeBook {
    static let retention: TimeInterval = 30 * 24 * 60 * 60

    struct Entry: Codable, Equatable, Sendable {
        var outcome: IntentOutcome
        var published: Bool
    }

    private struct Stored: Codable {
        var version = 1
        var entries: [String: Entry]
    }

    /// Writes the book's bytes to its file and reports whether the folder sync is certain.
    typealias Writer = @Sendable (Data, URL) throws -> DurableFile.ReplacementResult

    private let fileURL: URL?
    let now: @Sendable () -> Date
    private let writeBytes: Writer
    private var entries: [String: Entry] = [:]

    /// `fileURL` nil keeps the book in memory only (tests). `write` is replaced only by tests
    /// that inject a failed save.
    init(
        fileURL: URL?, now: @escaping @Sendable () -> Date = { Date() },
        write: @escaping Writer = { try DurableFile.replace($0, to: $1) }
    ) {
        self.fileURL = fileURL
        self.now = now
        self.writeBytes = write
        if let fileURL, let data = try? Data(contentsOf: fileURL) {
            if let stored = try? JSONDecoder().decode(Stored.self, from: data) {
                entries = stored.entries
            } else {
                let aside = fileURL.appendingPathExtension("corrupt")
                try? FileManager.default.removeItem(at: aside)
                try? FileManager.default.moveItem(at: fileURL, to: aside)
                applierLog.error("Intent outcome book was unreadable and was set aside")
            }
        }
        let cutoff = now().addingTimeInterval(-Self.retention)
        entries = entries.filter { $0.value.outcome.decidedAt > cutoff }
    }

    func entry(for intentID: String) -> Entry? { entries[intentID] }

    func save(_ outcome: IntentOutcome, published: Bool) throws {
        try persist(entries.merging([outcome.intentID: Entry(outcome: outcome, published: published)]) { _, new in new })
    }

    func markPublished(_ intentID: String) throws {
        guard var entry = entries[intentID], !entry.published else { return }
        entry.published = true
        try persist(entries.merging([intentID: entry]) { _, new in new })
    }

    /// Saves the book and adopts `next` whenever the replacement landed. A directory sync that
    /// stays uncertain after the primitive's retry is logged: the outcome is on disk for a clean
    /// restart, and a power loss may lose it, but it is not a failed save.
    private func persist(_ next: [String: Entry]) throws {
        let cutoff = now().addingTimeInterval(-Self.retention)
        let kept = next.filter { $0.value.outcome.decidedAt > cutoff }
        if let fileURL {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(Stored(entries: kept))
            let result = try writeBytes(data, fileURL)
            if case let .replacedDirectorySyncUncertain(failure) = result {
                applierLog.warning("Intent outcome book landed but its folder sync is uncertain: \(failure.description, privacy: .public)")
            }
        }
        entries = kept
    }
}

// MARK: - Applier

/// Applies the phone's decision intents (`keep`, `skip`, `markDone`, `removeFromLarder`, `restore`, `reorder`,
/// `subscribe`, `addArticle`, `addLink`) on the Mac and answers each with an `IntentOutcome`.
///
/// A phone decision on an entry (`keep`, `skip`, `markDone`, `removeFromLarder`, `restore`,
/// `reorder`) is receipted write-ahead in the producer store; see `WiltedMacIntentApplier+Receipts`.
/// The add flows keep the older ledger: an id goes into it before anything is applied, so it is
/// applied at most once even across a restart.
///
/// An intent older than `IntentRetention.maximumAge` is answered `expired` and not applied; an
/// entry the Mac does not know is answered `unknownEntry`; a state the decision cannot apply to is
/// `notApplicable`. The outcome is saved, then published; when publishing fails `apply` throws so
/// the sink retries, and the retry republishes the saved outcome without applying again.
///
/// The poller hands over intents one at a time, in order, so reorders see earlier keeps.
@MainActor
final class WiltedMacIntentApplier {
    /// Reasons for the add-flow rejections; the phone shows any text it does not know as opaque.
    static let reasonAlreadyFollowed = "alreadyFollowed"
    static let reasonAlreadyAdded = "alreadyAdded"
    static let reasonNotAPodcastFeed = "notAPodcastFeed"
    static let reasonIsAFeed = "isAFeed"
    static let reasonNoAudio = "noAudio"

    weak var host: (any WiltedMacDecisionHost)?
    let ledger: WiltedMacIntentLedger
    let book: WiltedMacIntentOutcomeBook
    let transport: any LibraryTransport
    /// Used when the host has no durable receipt ledger (tests, fixtures).
    let fallbackReceipts = InMemoryDecisionIntentReceipts()
    private let headlineCatalog: WiltedMacHeadlineCatalogStore?
    let now: @Sendable () -> Date
    let onApplied: (@MainActor () -> Void)?
    private let onHeadlineCommandApplied: (@MainActor () -> Void)?
    private let listenNextHandler: (@MainActor (LibraryIntent) async throws -> IntentOutcome)?
    private let notebookEntryHandler: (@MainActor (LibraryNotebookEntry, WiltedMacNotebookWriteAuthority) async throws -> Bool)?
    private var notebookAuthorityProvider: (@MainActor @Sendable (ItemID) async throws -> WiltedMacNotebookWriteAuthority)?

    /// `onApplied` runs after a decision changed the Mac's state, to trigger a republish.
    init(
        host: any WiltedMacDecisionHost, ledger: WiltedMacIntentLedger, book: WiltedMacIntentOutcomeBook,
        transport: any LibraryTransport, headlineCatalog: WiltedMacHeadlineCatalogStore? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        onApplied: (@MainActor () -> Void)? = nil,
        onHeadlineCommandApplied: (@MainActor () -> Void)? = nil,
        listenNextHandler: (@MainActor (LibraryIntent) async throws -> IntentOutcome)? = nil,
        notebookEntryHandler: (@MainActor (LibraryNotebookEntry, WiltedMacNotebookWriteAuthority) async throws -> Bool)? = nil
    ) {
        self.host = host
        self.ledger = ledger
        self.book = book
        self.transport = transport
        self.headlineCatalog = headlineCatalog
        self.now = now
        self.onApplied = onApplied
        self.onHeadlineCommandApplied = onHeadlineCommandApplied
        self.listenNextHandler = listenNextHandler
        self.notebookEntryHandler = notebookEntryHandler
    }

    /// Applies one decision intent; other intents are ignored.
    func apply(_ intent: LibraryIntent) async throws {
        guard intent.action.isDecision else { return }
        if Self.isHeadlineCommand(intent.action) {
            try await applyHeadlineCommand(intent)
            return
        }
        if case .listenNext = intent.action {
            try await applyListenNext(intent)
            return
        }
        if case .requestBulletinAudio = intent.action {
            try await applyListenNext(intent)
            return
        }
        if case .cancelListenNext = intent.action {
            try await applyListenNext(intent)
            return
        }
        if case .decideNewEpisode = intent.action {
            try await applyNewEpisodeIntent(intent)
            return
        }
        if case .setNotebookEntry = intent.action {
            try await applyNotebookEntry(intent)
            return
        }
        if Self.isReceiptedDecision(intent.action) {
            try await applyReceiptedDecision(intent)
            return
        }
        if let saved = await book.entry(for: intent.id) {
            if !saved.published { try await publish(saved.outcome) }
            return
        }
        let at = now()
        let outcome: IntentOutcome
        if let expired = try IntentRetention.expiryOutcome(for: intent, now: at) {
            outcome = expired
        } else if try await ledger.recordIfNew(intent.id) {
            outcome = try await decide(intent, at: at)
        } else {
            // An earlier run began this intent and never saved an answer, so whether it took effect
            // is unknown. It is not applied again; the phone reads the next publish for the truth.
            applierLog.error("Intent \(intent.id, privacy: .public) was begun earlier without an outcome")
            outcome = try .rejected(for: intent, reason: IntentOutcome.reasonFailed, at: at)
        }
        try await book.save(outcome, published: false)
        if outcome.isApplied { onApplied?() }
        try await publish(outcome)
    }

    /// Applies offline Save and publisher mute commands against the Mac's current field revision.
    private func applyHeadlineCommand(_ intent: LibraryIntent) async throws {
        if let saved = await book.entry(for: intent.id) {
            if !saved.published { try await publish(saved.outcome) }
            return
        }
        let at = now()
        let outcome: IntentOutcome
        if let headlineCatalog, let result = try headlineCatalog.apply(intent, at: at) {
            switch result {
            case .applied:
                outcome = try .applied(for: intent, at: at)
            case .staleRevision:
                outcome = try .rejected(for: intent, reason: IntentOutcome.reasonStaleRevision, at: at)
            case let .rejected(reason):
                outcome = try .rejected(for: intent, reason: reason, at: at)
            }
        } else {
            outcome = try .rejected(for: intent, reason: IntentOutcome.reasonFailed, at: at)
        }
        try await book.save(outcome, published: false)
        // A save or mute sent from the phone is an owner action: its catalog change skips the spacing.
        onHeadlineCommandApplied?()
        onApplied?()
        try await publish(outcome)
    }

    /// Uses the Listen next store as its admission ledger so the ticket survives a crash before
    /// the immutable intent outcome is written. A replay calls the idempotent handler again.
    private func applyListenNext(_ intent: LibraryIntent) async throws {
        if let saved = await book.entry(for: intent.id) {
            if !saved.published { try await publish(saved.outcome) }
            return
        }
        let at = now()
        let outcome: IntentOutcome
        if let expired = try IntentRetention.expiryOutcome(for: intent, now: at) {
            outcome = expired
        } else if let listenNextHandler {
            do { outcome = try await listenNextHandler(intent) }
            catch {
                applierLog.error("Listen next request handling failed: \(String(describing: error), privacy: .private)")
                outcome = try .rejected(for: intent, reason: IntentOutcome.reasonFailed, at: at)
            }
        } else {
            outcome = try .rejected(for: intent, reason: IntentOutcome.reasonFailed, at: at)
        }
        try await book.save(outcome, published: false)
        if outcome.isApplied { onApplied?() }
        try await publish(outcome)
    }

    /// Applies an offline Notebook edit only against the publisher's current
    /// server version and with no competing local write for that record.
    private func applyNotebookEntry(_ intent: LibraryIntent) async throws {
        if let saved = await book.entry(for: intent.id) {
            if !saved.published { try await publish(saved.outcome) }
            return
        }
        let at = now()
        let outcome: IntentOutcome
        if let expired = try IntentRetention.expiryOutcome(for: intent, now: at) {
            outcome = expired
        } else if transport.notebookCloudWriteMode != .development {
            outcome = try .rejected(for: intent, reason: IntentOutcome.reasonUnsupportedAction, at: at)
        } else if case let .setNotebookEntry(entry, baseVersion) = intent.action,
                  let notebookAuthorityProvider, let notebookEntryHandler {
            do {
                let authority = try await notebookAuthorityProvider(entry.id)
                if !authority.hasPendingMutation, authority.serverVersion == baseVersion,
                   try await notebookEntryHandler(entry, authority) {
                    outcome = try .applied(for: intent, at: at)
                } else {
                    outcome = try .rejected(for: intent, reason: IntentOutcome.reasonStaleRevision, at: at)
                }
            } catch {
                outcome = try .rejected(for: intent, reason: IntentOutcome.reasonFailed, at: at)
            }
        } else {
            outcome = try .rejected(for: intent, reason: IntentOutcome.reasonFailed, at: at)
        }
        try await book.save(outcome, published: false)
        if outcome.isApplied { onApplied?() }
        try await publish(outcome)
    }

    /// The publisher is created after this applier because the inbound sink
    /// calls the applier. Install its version authority before polling starts.
    func setNotebookAuthorityProvider(
        _ provider: (@MainActor @Sendable (ItemID) async throws -> WiltedMacNotebookWriteAuthority)?
    ) {
        notebookAuthorityProvider = provider
    }

    /// Conditional New episode requests use the producer transaction receipt as their
    /// replay source. The generic begin-ledger would turn a crash after that transaction
    /// into a generic failure instead of returning its committed outcome.
    private func applyNewEpisodeIntent(_ intent: LibraryIntent) async throws {
        if let saved = await book.entry(for: intent.id) {
            if !saved.published { try await publish(saved.outcome) }
            return
        }
        let at = now()
        let outcome: IntentOutcome
        if let host, let committed = await host.commitNewEpisodeIntent(intent, decidedAt: at) {
            outcome = committed
        } else if let expired = try IntentRetention.expiryOutcome(for: intent, now: at) {
            // A production host consults its transaction receipt before applying expiry. This
            // fallback is only for an older or unavailable host implementation.
            outcome = expired
        } else {
            outcome = try .rejected(for: intent, reason: IntentOutcome.reasonFailed, at: at)
        }
        try await book.save(outcome, published: false)
        if outcome.isApplied { onApplied?() }
        try await publish(outcome)
    }

    /// Publishes through the batched call, so the caller sees this outcome's own failure. A failed
    /// publish throws: the sink forgets the intent and the next poll republishes the saved outcome.
    func publish(_ outcome: IntentOutcome) async throws {
        switch try await transport.publishIntentOutcomes([outcome])[outcome.intentID] {
        case .success?: break
        case let .failure(error)?: throw error
        case nil: throw LibraryTransportError.transport("the outcome was not acknowledged")
        }
        try await book.markPublished(outcome.intentID)
    }

    // MARK: - Decisions

    private func decide(_ intent: LibraryIntent, at: Date) async throws -> IntentOutcome {
        func applied() throws -> IntentOutcome { try .applied(for: intent, at: at) }
        func rejected(_ reason: String) throws -> IntentOutcome { try .rejected(for: intent, reason: reason, at: at) }
        func result(_ took: Bool) throws -> IntentOutcome { try took ? applied() : rejected(IntentOutcome.reasonFailed) }
        func linkResult(_ value: WiltedMacAddResult) throws -> IntentOutcome {
            switch value {
            case .added: return try applied()
            case .alreadyFollowed: return try rejected(Self.reasonAlreadyFollowed)
            case .alreadyAdded: return try rejected(Self.reasonAlreadyAdded)
            case .notAPodcastFeed: return try rejected(Self.reasonNotAPodcastFeed)
            case .isAFeed: return try rejected(Self.reasonIsAFeed)
            case .noAudio: return try rejected(Self.reasonNoAudio)
            case .failed: return try rejected(IntentOutcome.reasonFailed)
            }
        }

        if case .unsupported = intent.action { return try rejected(IntentOutcome.reasonUnsupportedAction) }
        if case .listenNext = intent.action { return try rejected(IntentOutcome.reasonFailed) }
        if case .requestBulletinAudio = intent.action { return try rejected(IntentOutcome.reasonFailed) }
        if case .cancelListenNext = intent.action { return try rejected(IntentOutcome.reasonFailed) }
        if case .setNotebookEntry = intent.action { return try rejected(IntentOutcome.reasonFailed) }
        guard let host else { return try rejected(IntentOutcome.reasonFailed) }
        switch intent.action {
        case let .subscribe(feedURL):
            switch await host.subscribeFeed(feedURL) {
            case .added: return try applied()
            case .alreadyFollowed, .alreadyAdded: return try rejected(Self.reasonAlreadyFollowed)
            case .notAPodcastFeed, .isAFeed: return try rejected(Self.reasonNotAPodcastFeed)
            case .noAudio: return try rejected(Self.reasonNoAudio)
            case .failed: return try rejected(IntentOutcome.reasonFailed)
            }
        case let .addArticle(url):
            switch await host.addArticleLink(url) {
            case .added: return try applied()
            case .alreadyAdded, .alreadyFollowed: return try rejected(Self.reasonAlreadyAdded)
            case .isAFeed, .notAPodcastFeed, .noAudio: return try rejected(Self.reasonIsAFeed)
            case .failed: return try rejected(IntentOutcome.reasonFailed)
            }
        case let .addLink(url):
            return try linkResult(await host.addLink(url))
        case .adFeedback:
            // Feedback belongs to an episode that may have left the Larder already.
            return try result(await host.recordAdFeedback(intent))
        default:
            // The receipted decisions never reach here; any other action has nothing to apply.
            return try rejected(IntentOutcome.reasonNotApplicable)
        }
    }

    private static func isHeadlineCommand(_ action: LibraryIntent.Action) -> Bool {
        switch action {
        case .setHeadlineSaved, .setHeadlinePublisherMuted: true
        default: false
        }
    }
}

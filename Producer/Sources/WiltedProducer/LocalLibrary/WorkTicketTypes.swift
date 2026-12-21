import CryptoKit
import Foundation
import SwiftData
import WiltedDomain

/// What kind of background work a `WorkTicket` tracks.
public enum WorkTicketKind: String, Codable, Equatable, Sendable, CaseIterable {
    case podcastDownload
    case podcastPreparation
    case articlePreparation
}

/// A ticket's lifecycle. `isTerminal` covers the three states a ticket
/// cannot leave once reached. A subsequent request re-admits the same durable
/// row with a newer request sequence; it does not transition this attempt
/// backward.
public enum WorkTicketState: String, Codable, Equatable, Sendable {
    case pending
    case deferred
    case running
    case succeeded
    case failed
    case cancelled

    public var isTerminal: Bool {
        switch self {
        case .succeeded, .failed, .cancelled: return true
        case .pending, .deferred, .running: return false
        }
    }

    /// This state's tier in the ticket's forward lifecycle: admitted (0),
    /// running (1), terminal (2). Two writers racing to record the same
    /// subject's transitions (e.g. `registerPreparationRequest`'s `.pending`
    /// and `consumePreparationRequest`'s `.running`, dispatched from separate
    /// `Task`s with no ordering guarantee between them) must not let
    /// whichever call happens to land second drag the ticket backward.
    private var tier: Int {
        switch self {
        case .pending, .deferred: return 0
        case .running: return 1
        case .succeeded, .failed, .cancelled: return 2
        }
    }

    /// Whether a ticket may move from `self` to `next`. Same-state writes are
    /// always a no-op-safe idempotent duplicate. Otherwise a transition is
    /// only legal if it does not move the ticket to an earlier tier than the
    /// one it already occupies -- a terminal ticket (tier 2) never leaves,
    /// and a `.running` ticket (tier 1) cannot be dragged back to `.pending`
    /// or `.deferred` (tier 0) by a late-arriving admission write.
    public func canTransition(to next: WorkTicketState) -> Bool {
        if next == self { return true }
        return next.tier >= tier
    }
}

/// One durable request for background work -- a podcast download, podcast
/// preparation, or article preparation -- keyed by kind and subject so a
/// retry or relaunch finds the existing ticket instead of issuing a
/// duplicate. `requestSequence` orders tickets across kinds by intake order
/// and identifies the current attempt in the one durable row for this kind
/// and subject.
public struct WorkTicket: Codable, Equatable, Sendable {
    public let kind: WorkTicketKind
    public let subjectID: String
    public var resolvedItemID: String?
    public var requestSequence: Int
    public var state: WorkTicketState
    public var attemptCount: Int
    public var failureKind: String?
    public var lastFailureMessage: String?
    public var nextEligibleAt: Timestamp?
    public var policySnapshot: Data?
    public var processingPolicy: Data?
    public var runID: String?
    public var requestedAt: Timestamp
    public var updatedAt: Timestamp
    /// When `deferRunningWorkTicket` first parked this request; nil until it
    /// has. A wait limit is measured from here, not from the latest deferral.
    public var firstDeferredAt: Timestamp?
    /// How many times this request has been deferred; nil until the first.
    public var deferralCount: Int?
    /// How many times a speech-service outage parked this request; 0 until the
    /// first. Unlike `deferralCount` it never changes `attemptCount` or the
    /// labeller accounting; every attempt cap subtracts it as well, so waiting
    /// for the service never spends an attempt.
    public var serviceWaitCount: Int = 0

    /// `"<kind>|<subjectID>"`, matching the persisted record's unique key.
    public var id: String { "\(kind.rawValue)|\(subjectID)" }

    public init(kind: WorkTicketKind, subjectID: String, resolvedItemID: String? = nil,
                requestSequence: Int, state: WorkTicketState = .pending, attemptCount: Int = 0,
                failureKind: String? = nil, lastFailureMessage: String? = nil,
                nextEligibleAt: Timestamp? = nil, policySnapshot: Data? = nil,
                processingPolicy: Data? = nil, runID: String? = nil,
                requestedAt: Timestamp, updatedAt: Timestamp,
                firstDeferredAt: Timestamp? = nil, deferralCount: Int? = nil,
                serviceWaitCount: Int = 0) {
        self.kind = kind; self.subjectID = subjectID; self.resolvedItemID = resolvedItemID
        self.requestSequence = requestSequence; self.state = state; self.attemptCount = attemptCount
        self.failureKind = failureKind; self.lastFailureMessage = lastFailureMessage
        self.nextEligibleAt = nextEligibleAt; self.policySnapshot = policySnapshot
        self.processingPolicy = processingPolicy; self.runID = runID
        self.requestedAt = requestedAt; self.updatedAt = updatedAt
        self.firstDeferredAt = firstDeferredAt; self.deferralCount = deferralCount
        self.serviceWaitCount = serviceWaitCount
    }
}

extension WorkTicket {
    /// How many worker attempts an interrupted preparation may spend before
    /// reconciliation fails it. Deferral resumes do not count; see
    /// `LocalLibraryStore.reconcileWorkTickets`.
    public static let maximumPreparationWorkerAttempts = 3

    /// The bounded backoffs, in seconds, recorded in `nextEligibleAt` after a
    /// startup-interrupted admitted attempt: 15 minutes after the first, 60
    /// after the second. A third startup-interrupted attempt exhausts
    /// `maximumPreparationWorkerAttempts` and is failed instead of parked.
    /// Provider waits subtracted from the attempt count (as reconciliation
    /// does) shorten the climb: an attempt that already waited on the
    /// labeller uses the earlier backoff of the remainder.
    public static let startupInterruptionBackoffSeconds: [TimeInterval] = [15 * 60, 60 * 60]
}

/// Why a preparation ticket was parked after its worker's interpreter was
/// interrupted at startup. Stored in the ticket's `failureKind` by
/// `LocalLibraryStore.deferRunningWorkTicketForStartupInterruption`. Its raw
/// value deliberately is not a `WorkTicketDeferralReason` (or any
/// `PodcastDownloadFailureKind` or `WorkTicketFailure`): reconciliation reads
/// those vocabularies there, and `LabellingWait` refuses anything that does
/// not parse as a deferral reason, so a startup wait never shows a
/// labeller-specific reason anywhere.
public enum WorkTicketStartupInterruption: String, Codable, Equatable, Sendable {
    case interrupted = "startup-interrupted"
}

/// Why a preparation ticket is parked while the speech service is down. Stored
/// in the ticket's `failureKind` by
/// `LocalLibraryStore.parkRunningWorkTicketForSpeechService`. Like
/// `WorkTicketStartupInterruption` it is not a `WorkTicketDeferralReason`, so
/// no labeller wait label or counter ever sees it. Only the speech probe
/// (never a timer, relaunch or auto-prepare pass) resumes such a ticket.
public enum WorkTicketSpeechWait: String, Codable, Equatable, Sendable {
    case waiting = "speech-service-waiting"
}

extension WorkTicket {
    /// How long a speech-parked ticket stays ineligible before the first
    /// probe may resume it.
    public static let speechServiceWaitSeconds: TimeInterval = 5 * 60

    /// Whether this ticket is parked waiting for the speech service.
    public var isSpeechServiceWaiting: Bool {
        state == .deferred && failureKind == WorkTicketSpeechWait.waiting.rawValue
    }

    /// Attempts that count toward `maximumPreparationWorkerAttempts`: provider
    /// waits and speech-service waits are not failures.
    public var cappedAttemptCount: Int {
        attemptCount - (deferralCount ?? 0) - serviceWaitCount
    }
}

/// Named reasons `reconcileWorkTickets` can fail a ticket outright, distinct
/// from `PodcastDownloadFailureKind`: that vocabulary classifies why a
/// download's bytes stopped; this one names why reconciliation itself gave
/// up on a ticket rather than retrying it.
public enum WorkTicketFailure: String, Codable, Equatable, Sendable {
    case interrupted
}

/// Why `deferRunningWorkTicket` parked a running request. Stored in the
/// ticket's `failureKind`, so no value may equal a `PodcastDownloadFailureKind`
/// or `WorkTicketFailure` raw value: reconciliation reads `terminal` and
/// `interrupted` there, and a deferral must never be read as either.
public enum WorkTicketDeferralReason: String, Codable, Equatable, Sendable, CaseIterable {
    /// The labelling provider asked the caller to slow down.
    case providerRateLimited = "deferred-rate-limited"
    /// The labelling provider failed in a way that may pass on its own.
    case providerUnavailable = "deferred-provider-unavailable"
    /// The provider account's usage limit was reached.
    case providerUsageLimit = "deferred-usage-limit"
    /// This device's own daily request cap was reached.
    case dailyRequestCap = "deferred-daily-cap"

    /// The reason shown while a podcast waits for its next ad check.
    public var waitLabel: String {
        switch self {
        case .providerUnavailable: "Service unavailable"
        case .providerRateLimited: "Too many requests"
        case .providerUsageLimit: "Provider usage limit"
        case .dailyRequestCap: "Daily ad-check limit reached"
        }
    }
}

/// One preferences-held deferred automatic preparation, translated into the
/// store's vocabulary by the caller before it crosses into the actor.
/// `policySnapshot`/`processingPolicy` are pre-encoded because their source
/// types (`WiltedAutomationProcessingPolicy`, and whatever the caller pairs
/// with `PodcastPreparationPolicySnapshot`) are not something this package
/// -- or, for the former, any package below the app target -- necessarily
/// knows how to decode; `WorkTicket` already carries both fields as opaque
/// `Data`, so reconciliation only needs to carry them the same way.
public struct WorkTicketImportedDeferral: Sendable {
    public let subjectID: String
    public let policySnapshot: Data?
    public let processingPolicy: Data?
    /// The request sequence the preference deferral was paired with, when it
    /// recorded one. Reconciliation requires it to match the durable ticket:
    /// a legacy or mismatched preference cannot overwrite, adopt settings
    /// from, or double-start a pending reservation a newer authority owns.
    public let requestSequence: Int?
    /// The earliest date this preference permits admission.
    public let nextEligibleAt: Timestamp?

    public init(subjectID: String, policySnapshot: Data? = nil, processingPolicy: Data? = nil,
                requestSequence: Int? = nil, nextEligibleAt: Timestamp? = nil) {
        self.subjectID = subjectID
        self.policySnapshot = policySnapshot
        self.processingPolicy = processingPolicy
        self.requestSequence = requestSequence
        self.nextEligibleAt = nextEligibleAt
    }
}

/// What one `reconcileWorkTickets` pass did, so a caller (and a test) can
/// see the counts without re-deriving them from a full `workTickets()` diff.
public struct WorkTicketReconciliation: Equatable, Sendable {
    public let importedDeferralCount: Int
    public let skippedDeferralSubjectIDs: Set<String>
    public let adoptedDownloadCount: Int
    public let closedRunCount: Int
    public let collapsedDuplicateCount: Int
    public let prunedCount: Int
    public let errors: [LocalLibraryStore.WorkTicketReconciliationError]

    public init(
        importedDeferralCount: Int, adoptedDownloadCount: Int, closedRunCount: Int,
        collapsedDuplicateCount: Int = 0, prunedCount: Int,
        skippedDeferralSubjectIDs: Set<String> = [],
        errors: [LocalLibraryStore.WorkTicketReconciliationError] = []
    ) {
        self.importedDeferralCount = importedDeferralCount
        self.skippedDeferralSubjectIDs = skippedDeferralSubjectIDs
        self.adoptedDownloadCount = adoptedDownloadCount
        self.closedRunCount = closedRunCount
        self.collapsedDuplicateCount = collapsedDuplicateCount
        self.prunedCount = prunedCount
        self.errors = errors
    }

    public var totalCount: Int {
        importedDeferralCount + adoptedDownloadCount + closedRunCount
            + collapsedDuplicateCount + prunedCount + errors.count
    }
}

/// What one `reconcileEpisodeRemovals` pass did, so a caller (and a test) can
/// tell a real migration from a no-op rerun.
public struct EpisodeRemovalReconciliation: Equatable, Sendable {
    /// Pre-V13 rows with `retiredAt` set now also carry `removalKind = .retired`.
    public let backfilledRetirementCount: Int
    /// Dismissal tombstones folded onto an episode row (existing or placeholder)
    /// and then deleted.
    public let convertedDismissalCount: Int
}

import Foundation
import SwiftData
import WiltedDomain
import WiltedLibrary

/// Why a decision receipt could not be read or written.
public enum DecisionIntentReceiptError: Error, Equatable, Sendable {
    /// An intent id came back with different content than the receipt that holds it.
    case intentIDReused
    /// No receipt exists for the id.
    case missing
    /// The stored ledger has a version this build does not know.
    case unsupportedVersion
    /// The stored ledger bytes could not be decoded; a receipt may be hiding in them.
    case unreadableLedger
}

/// The write-ahead record of one phone decision on the Mac: the intent, the outcome the Mac
/// decided before it touched anything, and how far the effect chain got.
///
/// A receipt is `begun` while its effects may still be owed and `complete` once its outcome is
/// final. A complete receipt never changes again, so a replay publishes the same first answer.
public struct DecisionIntentReceipt: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable { case begun, complete }

    public let intent: LibraryIntent
    /// The answer to publish once the receipt is complete.
    public internal(set) var outcome: IntentOutcome
    public internal(set) var phase: Phase
    /// Set in the same save as the queue move of a `reorder`, so a resumed reorder never moves again.
    public internal(set) var reorderMoved: Bool
    /// How many times the effect chain failed (threw, or reported it did not take). It is saved
    /// when a failure happens, so it survives a relaunch. A crash with no failure does not count.
    public internal(set) var failures: Int

    public var isComplete: Bool { phase == .complete }

    /// The third failure completes the receipt as failed.
    public static let maximumEffectFailures = DecisionIntentReceiptLedger.maximumEffectFailures
}

/// The pure receipt ledger: every mutation here is applied to a decoded copy and saved by the caller.
struct DecisionIntentReceiptLedger: Codable, Equatable {
    static let currentVersion = 1
    /// The failure that brings the count to this value completes the receipt as failed.
    static let maximumEffectFailures = 3
    /// Complete receipts older than this are dropped; the intent is expired by then anyway.
    static let retention: TimeInterval = 30 * 24 * 60 * 60

    let version: Int
    var receipts: [String: DecisionIntentReceipt]

    init(receipts: [String: DecisionIntentReceipt] = [:]) {
        version = Self.currentVersion
        self.receipts = receipts
    }

    func lookup(_ intent: LibraryIntent) throws -> DecisionIntentReceipt? {
        guard let existing = receipts[intent.id] else { return nil }
        guard existing.intent == intent else { throw DecisionIntentReceiptError.intentIDReused }
        return existing
    }

    /// Adds the receipt, or returns the one already stored for `intent`.
    mutating func begin(
        _ intent: LibraryIntent, outcome: IntentOutcome, completed: Bool, now: Date
    ) throws -> DecisionIntentReceipt {
        if let existing = try lookup(intent) { return existing }
        let cutoff = now.addingTimeInterval(-Self.retention)
        receipts = receipts.filter { !($0.value.isComplete && $0.value.outcome.decidedAt <= cutoff) }
        let receipt = DecisionIntentReceipt(
            intent: intent, outcome: outcome, phase: completed ? .complete : .begun,
            reorderMoved: false, failures: 0)
        receipts[intent.id] = receipt
        return receipt
    }

    /// Completes a begun receipt, optionally with a final outcome that replaces the begun one.
    mutating func complete(_ intentID: String, outcome: IntentOutcome?) throws -> DecisionIntentReceipt {
        guard var receipt = receipts[intentID] else { throw DecisionIntentReceiptError.missing }
        guard !receipt.isComplete else { return receipt }
        if let outcome { receipt.outcome = outcome }
        receipt.phase = .complete
        receipts[intentID] = receipt
        return receipt
    }

    /// Counts one failed effect (saved after it failed); the third completes the receipt as
    /// `failedOutcome`. A complete receipt is returned as it is. Nothing is counted for a crash, and
    /// nothing completes a receipt as failed just because the count is high.
    mutating func recordFailure(_ intentID: String, failedOutcome: IntentOutcome) throws -> DecisionIntentReceipt {
        guard var receipt = receipts[intentID] else { throw DecisionIntentReceiptError.missing }
        guard !receipt.isComplete else { return receipt }
        receipt.failures += 1
        if receipt.failures >= Self.maximumEffectFailures {
            receipt.outcome = failedOutcome
            receipt.phase = .complete
        }
        receipts[intentID] = receipt
        return receipt
    }

    /// Marks the move step of a begun reorder done. A complete receipt stays as it is.
    mutating func markReorderMoved(_ intentID: String) throws {
        guard var receipt = receipts[intentID] else { throw DecisionIntentReceiptError.missing }
        guard !receipt.isComplete, !receipt.reorderMoved else { return }
        receipt.reorderMoved = true
        receipts[intentID] = receipt
    }
}

/// Names the begun receipt whose reorder step a queue move marks done in its own save, so a
/// resumed reorder never moves twice. The receipt exists before the move; the move only marks it.
public struct DecisionReorderMarker: Equatable, Sendable {
    public let intentID: String

    public init(intentID: String) { self.intentID = intentID }
}

/// The durable receipt ledger the Mac's decision applier writes through.
public protocol DecisionIntentReceipting: Sendable {
    /// The receipt for `intent`, or nil. Throws `.intentIDReused` when the id holds other content.
    func decisionIntentReceipt(for intent: LibraryIntent) async throws -> DecisionIntentReceipt?
    /// Stores a receipt before any effect (`completed: false`), or a final one in one step
    /// (`completed: true`, for rejections and expiry). Returns the receipt already stored when there is one.
    func beginDecisionIntentReceipt(
        _ intent: LibraryIntent, outcome: IntentOutcome, completed: Bool, now: Date
    ) async throws -> DecisionIntentReceipt
    /// Completes a begun receipt, with a final outcome that replaces the begun one when given.
    func completeDecisionIntentReceipt(intentID: String, outcome: IntentOutcome?) async throws -> DecisionIntentReceipt
    /// Counts and saves one failed effect; the receipt completes as `failedOutcome` on the third.
    func recordDecisionIntentFailure(intentID: String, failedOutcome: IntentOutcome) async throws -> DecisionIntentReceipt
}

/// A receipt ledger that lives only in memory, for hosts with no store (tests, fixtures).
public actor InMemoryDecisionIntentReceipts: DecisionIntentReceipting {
    private var ledger = DecisionIntentReceiptLedger()

    public init() {}

    public func decisionIntentReceipt(for intent: LibraryIntent) throws -> DecisionIntentReceipt? {
        try ledger.lookup(intent)
    }

    public func beginDecisionIntentReceipt(
        _ intent: LibraryIntent, outcome: IntentOutcome, completed: Bool, now: Date
    ) throws -> DecisionIntentReceipt {
        try ledger.begin(intent, outcome: outcome, completed: completed, now: now)
    }

    public func completeDecisionIntentReceipt(intentID: String, outcome: IntentOutcome?) throws -> DecisionIntentReceipt {
        try ledger.complete(intentID, outcome: outcome)
    }

    public func recordDecisionIntentFailure(
        intentID: String, failedOutcome: IntentOutcome
    ) throws -> DecisionIntentReceipt {
        try ledger.recordFailure(intentID, failedOutcome: failedOutcome)
    }
}

extension LocalLibraryStore: DecisionIntentReceipting {
    /// The sync-state row that holds the generic decision receipts. It is its own row with its own
    /// version, beside (and never inside) the New episodes ledger row, so an older build, which
    /// reads only the keys it knows, ignores it. Keeping it in `SyncStateRecord` adds no schema version.
    public static let decisionIntentReceiptsKey = "decision-intent-receipts-v1"

    public func decisionIntentReceipt(for intent: LibraryIntent) throws -> DecisionIntentReceipt? {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        return try Self.decodeDecisionReceiptLedger(row: Self.decisionReceiptRow(in: context)).lookup(intent)
    }

    public func beginDecisionIntentReceipt(
        _ intent: LibraryIntent, outcome: IntentOutcome, completed: Bool, now: Date
    ) throws -> DecisionIntentReceipt {
        try mutateDecisionReceipts { try $0.begin(intent, outcome: outcome, completed: completed, now: now) }
    }

    public func completeDecisionIntentReceipt(intentID: String, outcome: IntentOutcome?) throws -> DecisionIntentReceipt {
        try mutateDecisionReceipts { try $0.complete(intentID, outcome: outcome) }
    }

    public func recordDecisionIntentFailure(
        intentID: String, failedOutcome: IntentOutcome
    ) throws -> DecisionIntentReceipt {
        try mutateDecisionReceipts { try $0.recordFailure(intentID, failedOutcome: failedOutcome) }
    }

    /// Applies `change` to the decoded ledger and saves it in one transaction, writing nothing when
    /// the change left the ledger as it was.
    private func mutateDecisionReceipts<T>(_ change: (inout DecisionIntentReceiptLedger) throws -> T) throws -> T {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        defer { if context.hasChanges { context.rollback() } }
        let row = try Self.decisionReceiptRow(in: context)
        let before = try Self.decodeDecisionReceiptLedger(row: row)
        var ledger = before
        let result = try change(&ledger)
        if ledger != before {
            try Self.persistDecisionReceiptLedger(ledger, row: row, in: context)
            try context.save()
        }
        return result
    }

    /// Stages the move mark of a begun reorder (see `DecisionReorderMarker`) inside the caller's
    /// transaction, so it commits in the same save as the queue move.
    static func stageDecisionReorderMarker(_ marker: DecisionReorderMarker, in context: ModelContext) throws {
        let row = try decisionReceiptRow(in: context)
        var ledger = try decodeDecisionReceiptLedger(row: row)
        let before = ledger
        try ledger.markReorderMoved(marker.intentID)
        if ledger != before { try persistDecisionReceiptLedger(ledger, row: row, in: context) }
    }

    private static func decisionReceiptRow(in context: ModelContext) throws -> LocalLibrarySchemaV3Models.SyncStateRecord? {
        try context.fetch(FetchDescriptor<LocalLibrarySchemaV3Models.SyncStateRecord>())
            .first { $0.key == decisionIntentReceiptsKey }
    }

    private static func decodeDecisionReceiptLedger(
        row: LocalLibrarySchemaV3Models.SyncStateRecord?
    ) throws -> DecisionIntentReceiptLedger {
        guard let row else { return DecisionIntentReceiptLedger() }
        let ledger: DecisionIntentReceiptLedger
        do {
            ledger = try JSONDecoder().decode(DecisionIntentReceiptLedger.self, from: row.engineState)
        } catch {
            // A damaged ledger cannot be discarded: a receipt in it may prove an effect already ran.
            throw DecisionIntentReceiptError.unreadableLedger
        }
        guard ledger.version == DecisionIntentReceiptLedger.currentVersion else {
            throw DecisionIntentReceiptError.unsupportedVersion
        }
        return ledger
    }

    private static func persistDecisionReceiptLedger(
        _ ledger: DecisionIntentReceiptLedger, row: LocalLibrarySchemaV3Models.SyncStateRecord?, in context: ModelContext
    ) throws {
        let data = try JSONEncoder().encode(ledger)
        if let row {
            row.engineState = data
            row.schemaVersion = LocalLibrarySchemaVersion.current.rawValue
        } else {
            context.insert(LocalLibrarySchemaV3Models.SyncStateRecord(
                LocalLibrarySyncState(key: decisionIntentReceiptsKey, engineState: data)
            ))
        }
    }
}

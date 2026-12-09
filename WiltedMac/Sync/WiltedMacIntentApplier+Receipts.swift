import Foundation
import OSLog
import WiltedDomain
import WiltedLibrary
import WiltedProducer

private let receiptLog = Logger(subsystem: "com.zerodelta.wilted", category: "MacDecisionReceipts")

/// Generic phone decisions under a write-ahead receipt in the producer store.
///
/// The flow for one intent:
/// 1. A stored receipt is looked up first, so a stored answer survives expiry and a state change.
///    An answer an older build left only in the outcome book is first copied into a complete receipt.
/// 2. Expiry, an intent an older build began without saving an answer, and a refused precondition
///    are each written as one complete receipt. Rejections are decided here, before any effect, and
///    only here.
/// 3. Otherwise the decided outcome (`applied`) is written as a begun receipt before any effect.
/// 4. The effect chain runs. Every step is idempotent under the store's dated owner-choice guards,
///    so running it again after a crash changes nothing. A reorder's move marks its step in the
///    move's own save. A failure (the chain throws or does not take) is counted in the receipt row.
/// 5. The receipt completes with its stored outcome. Only a complete receipt is published, and it
///    never changes again.
///
/// A begun receipt's outcome is final. The phone's decision was admitted at step 3; if a newer owner
/// choice overtakes it afterwards (or the goal state changed), the effect is skipped as a no-op and
/// the stored outcome still completes. That is the first answer the Mac decided, and a replay after
/// a crash cannot tell "the effect landed" from "a later choice overrode it", so it never replaces
/// the stored answer with a rejection. The one other way a begun receipt ends with a different
/// answer is the failure limit: the third failure completes it as failed. A crash with no failure
/// counts for nothing, so a replay resumes and completes the stored outcome.
extension WiltedMacIntentApplier {
    static let reasonSuperseded = "superseded"

    /// Whether `action` is one of the generic decisions that run under a write-ahead receipt.
    static func isReceiptedDecision(_ action: LibraryIntent.Action) -> Bool {
        switch action {
        case .keep, .skip, .markDone, .removeFromLarder, .restore, .reorder: true
        default: false
        }
    }

    /// An effect that did not take yet: the receipt stays begun and a later poll runs it again.
    struct EffectPending: Error, Equatable {
        let intentID: String
        let failures: Int
    }

    private enum Plan { case apply, reject(String) }
    private enum EffectResult { case done, failed }

    private var receipts: any DecisionIntentReceipting { host?.decisionReceipts ?? fallbackReceipts }

    func applyReceiptedDecision(_ intent: LibraryIntent) async throws {
        let saved = await book.entry(for: intent.id)
        guard let outcome = try await receiptedOutcome(intent, at: now(), saved: saved) else { return }
        if let saved, saved.outcome == outcome {
            if !saved.published { try await publish(outcome) }
            return
        }
        try await book.save(outcome, published: false)
        if outcome.isApplied { onApplied?() }
        try await publish(outcome)
    }

    /// The final outcome of one receipted decision, or nil when the id came back with other content
    /// (nothing is answered). `saved` is the outcome book's entry, which only a build without
    /// receipts, or a finished receipt, can have left.
    private func receiptedOutcome(
        _ intent: LibraryIntent, at: Date, saved: WiltedMacIntentOutcomeBook.Entry?
    ) async throws -> IntentOutcome? {
        do {
            var receipt = try await receipts.decisionIntentReceipt(for: intent)
            if let begun = receipt, !begun.isComplete, let saved {
                // A saved answer with an unfinished receipt: the answer was decided elsewhere, so
                // the receipt closes on it and no effect runs again.
                receipt = try await receipts.completeDecisionIntentReceipt(intentID: intent.id, outcome: saved.outcome)
            } else if receipt == nil {
                if let saved {
                    // An answer saved by a build without receipts is that build's final word. It is
                    // copied into one complete receipt before it is published.
                    receipt = try await receipts.beginDecisionIntentReceipt(
                        intent, outcome: saved.outcome, completed: true, now: at)
                } else {
                    receipt = try await admit(intent, at: at)
                }
            }
            guard let stored = receipt else { return nil }
            if stored.isComplete { return stored.outcome }
            return try await run(intent, at: at)
        } catch DecisionIntentReceiptError.intentIDReused {
            receiptLog.error("Intent \(intent.id, privacy: .public) came back with different content and is not answered")
            return nil
        }
    }

    /// The first durable write for an intent with no receipt: a complete receipt for expiry, an
    /// intent an older build began, or a refusal; a begun one for a decision that goes ahead.
    private func admit(_ intent: LibraryIntent, at: Date) async throws -> DecisionIntentReceipt {
        func complete(_ outcome: IntentOutcome) async throws -> DecisionIntentReceipt {
            try await receipts.beginDecisionIntentReceipt(intent, outcome: outcome, completed: true, now: at)
        }
        if let expired = try IntentRetention.expiryOutcome(for: intent, now: at) { return try await complete(expired) }
        if await ledger.contains(intent.id) {
            // An older build began this intent and never saved an answer, so whether it took effect
            // is unknown. It is not applied again; the phone reads the next publish for the truth.
            receiptLog.error("Intent \(intent.id, privacy: .public) was begun earlier without an outcome")
            return try await complete(.rejected(for: intent, reason: IntentOutcome.reasonFailed, at: at))
        }
        switch try await plan(intent) {
        case let .reject(reason):
            return try await complete(.rejected(for: intent, reason: reason, at: at))
        case .apply:
            return try await receipts.beginDecisionIntentReceipt(
                intent, outcome: .applied(for: intent, at: at), completed: false, now: at)
        }
    }

    /// Runs the effect chain once and completes the receipt with its stored outcome when it finishes.
    /// A failure is counted in the receipt row and leaves the receipt begun for a later poll, until
    /// the third failure completes it as failed.
    private func run(_ intent: LibraryIntent, at: Date) async throws -> IntentOutcome {
        switch await perform(intent, receipt: try await currentReceipt(intent)) {
        case .done:
            return try await receipts.completeDecisionIntentReceipt(intentID: intent.id, outcome: nil).outcome
        case .failed:
            let failed = try IntentOutcome.rejected(for: intent, reason: IntentOutcome.reasonFailed, at: at)
            let counted = try await receipts.recordDecisionIntentFailure(intentID: intent.id, failedOutcome: failed)
            if counted.isComplete { return counted.outcome }
            throw EffectPending(intentID: intent.id, failures: counted.failures)
        }
    }

    private func currentReceipt(_ intent: LibraryIntent) async throws -> DecisionIntentReceipt {
        guard let receipt = try await receipts.decisionIntentReceipt(for: intent) else {
            throw DecisionIntentReceiptError.missing
        }
        return receipt
    }

    /// Decides, without changing anything, whether the decision goes ahead or is rejected.
    private func plan(_ intent: LibraryIntent) async throws -> Plan {
        guard let host else { throw EffectPending(intentID: intent.id, failures: 0) }
        if let dated = await host.preflightOwnerIntent(intent) {
            switch dated {
            case .applied: return .apply
            case .superseded: return .reject(Self.reasonSuperseded)
            case .failed: return .reject(IntentOutcome.reasonFailed)
            case .notApplicable: return .reject(IntentOutcome.reasonNotApplicable)
            }
        }
        let state = host.decisionState(of: intent.action.entryID)
        if state == .unknown { return .reject(IntentOutcome.reasonUnknownEntry) }
        let notApplicable = Plan.reject(IntentOutcome.reasonNotApplicable)
        switch intent.action {
        case .keep:
            if case .live = state { return .apply }
            return notApplicable
        case .skip:
            switch state {
            case .retired, .live(queued: false, _): return .apply
            // A queued entry is one the Mac kept; Skip belongs to New only.
            default: return notApplicable
            }
        case .markDone:
            // The listening may have happened on the phone, which the Mac's own saved position
            // cannot show, so any live entry the phone marks done is completed here.
            switch state {
            case .retired, .live: return .apply
            default: return notApplicable
            }
        case .removeFromLarder, .restore:
            return .apply
        case let .reorder(entryID, afterEntryID):
            guard case .live(queued: true, _) = state else { return notApplicable }
            // The anchor is checked here, before the begun write, so a refusal is a preflight rejection.
            if let anchor = afterEntryID {
                guard anchor != entryID, case .live(queued: true, _) = host.decisionState(of: anchor) else { return notApplicable }
            }
            return .apply
        default:
            return notApplicable
        }
    }

    /// Runs the effect chain through the host's existing model methods. A dated effect that finds
    /// itself overtaken, or a reorder whose move is refused after the begun write, is a no-op that
    /// counts as done: the receipt's stored outcome stands (see the type's notes).
    private func perform(_ intent: LibraryIntent, receipt: DecisionIntentReceipt) async -> EffectResult {
        guard let host else { return .failed }
        func took(_ ok: Bool) -> EffectResult { ok ? .done : .failed }
        if let dated = await host.applyOwnerIntent(intent) {
            switch dated {
            case .applied, .superseded, .notApplicable: return .done
            case .failed: return .failed
            }
        }
        let entryID = intent.action.entryID
        switch intent.action {
        case .keep: return took(await host.keepEntry(entryID))
        case .skip: return took(await host.skipEntry(entryID))
        case .markDone: return took(await host.markEntryDone(entryID))
        case .removeFromLarder: return took(await host.removeEntryFromLarder(entryID))
        case .restore: return took(await host.restoreEntry(entryID))
        case let .reorder(_, afterEntryID):
            let marker = WiltedMacReorderReceipt(intent: intent, moveCompleted: receipt.reorderMoved)
            switch await host.reorderQueueEntry(entryID, after: afterEntryID, receipt: marker) {
            case .result(.moved), .result(.unchanged), .result(.notApplicable): return .done
            case .failed: return .failed
            }
        default:
            return .failed
        }
    }
}

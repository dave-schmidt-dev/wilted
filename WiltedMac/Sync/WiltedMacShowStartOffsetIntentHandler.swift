import Foundation
import WiltedDomain
import WiltedLibrary

/// Applies the revisioned offset intent outside the generic decision ledger.
/// The offset store writes its idempotency receipt in the same sync-state save.
actor WiltedMacShowStartOffsetIntentHandler {
    static let conflictReason = LibraryShowStartOffset.conflictReason

    private let store: WiltedMacShowStartOffsetStore
    private let transport: any LibraryTransport
    private let ownerProvider: @Sendable () async -> String?
    private let feedValidator: @Sendable (ItemID) async throws -> Bool
    private let now: @Sendable () -> Date
    private let onApplied: @Sendable () async -> Void
    private let liveSession: WiltedMacShowSettingCommandFence.Source?

    /// - Parameter sessionSource: reads the owner, generation and sync-session identity running now.
    ///   Production passes the model's live session so a sync restart supersedes a command that
    ///   began under the old one; without it the fence follows `transport` (tests, fixtures).
    init(
        store: WiltedMacShowStartOffsetStore,
        transport: any LibraryTransport,
        ownerProvider: @escaping @Sendable () async -> String?,
        feedValidator: @escaping @Sendable (ItemID) async throws -> Bool = { _ in true },
        now: @escaping @Sendable () -> Date = { Date() },
        onApplied: @escaping @Sendable () async -> Void = {},
        sessionSource: WiltedMacShowSettingCommandFence.Source? = nil
    ) {
        self.liveSession = sessionSource
        self.store = store
        self.transport = transport
        self.ownerProvider = ownerProvider
        self.feedValidator = feedValidator
        self.now = now
        self.onApplied = onApplied
    }

    /// Returns false for every other action so the regular sink can route it.
    /// The outcome comes only from the store's complete receipt. A failed publish throws, so the
    /// sink releases the intent and the next poll republishes the receipt's stored outcome.
    func applyIfOffset(_ intent: LibraryIntent) async throws -> Bool {
        guard case let .setShowStartOffset(feedID, seconds, basedOnRevision) = intent.action else { return false }
        let fence = try await WiltedMacShowSettingCommandFence.capture(source: sessionSource)
        try await fence.check()
        guard try await feedValidator(feedID) else {
            try await fence.check()
            let rejected = try IntentOutcome.rejected(for: intent, reason: IntentOutcome.reasonNotApplicable, at: now())
            try await transport.publishIntentOutcome(rejected)
            try await fence.check()
            return true
        }
        try await fence.check()
        let result = try await store.apply(
            commandID: intent.id, owner: fence.owner, feedID: feedID,
            seconds: seconds, basedOnRevision: basedOnRevision, fence: fence)
        try await fence.check()
        let outcome: IntentOutcome
        switch result {
        case .applied:
            outcome = try .applied(for: intent, at: now())
            await onApplied()
        case .conflict:
            outcome = try .rejected(for: intent, reason: Self.conflictReason, at: now())
        }
        try await fence.check()
        try await transport.publishIntentOutcome(outcome)
        try await fence.check()
        return true
    }

    private var sessionSource: WiltedMacShowSettingCommandFence.Source {
        if let liveSession { return liveSession }
        let transport = transport
        let ownerProvider = ownerProvider
        return { .init(owner: await ownerProvider(), generation: await transport.operationGeneration(), identity: nil) }
    }
}

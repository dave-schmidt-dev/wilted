import Foundation
import SwiftData
import WiltedDomain

/// The one scheduled attempt allowed to send a request or commit results.
/// The task-local scope follows the shared pipeline across actor hops. Other
/// callers, including foreground preparation, have no after-Quit handoff.
public struct BackgroundPreparationGuard: Sendable {
    @TaskLocal public static var current: Self?

    let episodeID: ItemID
    let attempt: PreparationAttemptIdentity
    let stopRequested: @Sendable () -> Bool

    public init(
        episodeID: ItemID, attempt: PreparationAttemptIdentity, stopRequested: @escaping @Sendable () -> Bool
    ) {
        self.episodeID = episodeID
        self.attempt = attempt
        self.stopRequested = stopRequested
    }
}

extension LocalLibraryStore {
    /// Check inside the save's actor turn as well as immediately before
    /// provider dispatch. A worker can return normally after Stop.
    @discardableResult
    func checkBackgroundPreparation(for itemID: ItemID) throws -> WorkTicket? {
        guard let run = BackgroundPreparationGuard.current else { return nil }
        try Task.checkCancellation()
        guard run.episodeID == itemID,
              let ticket = try workTicket(kind: .podcastPreparation, subjectID: itemID.rawValue),
              ticket.requestSequence == run.attempt.requestSequence,
              ticket.attemptCount == run.attempt.attemptCount,
              ticket.state == .running, !run.stopRequested() else { throw CancellationError() }
        return ticket
    }

    /// A persisted Stop can race with the provider or startup backoff.
    /// Cancel only that exact attempt, even if it has just been parked.
    public func stopBackgroundPreparation(
        subjectID: String, attempt: PreparationAttemptIdentity, at now: Timestamp
    ) throws {
        guard let ticket = try workTicket(kind: .podcastPreparation, subjectID: subjectID),
              ticket.requestSequence == attempt.requestSequence,
              ticket.attemptCount == attempt.attemptCount,
              ticket.state == .running || ticket.state == .deferred else { return }
        _ = try applyWorkTicketTransition(
            kind: .podcastPreparation, subjectID: subjectID,
            requestSequence: attempt.requestSequence, to: .cancelled, at: now
        )
    }

    /// Claims one saved podcast-preparation admission for an after-quit run.
    /// The sequence, state, deadline, authority, and attempt increment are
    /// checked and saved in one actor turn, so a duplicate pass cannot spend
    /// the same attempt twice.
    @discardableResult
    public func beginBackgroundPodcastPreparation(
        subjectID: String, requestSequence: Int, expectedAttemptCount: Int, at now: Timestamp
    ) throws -> WorkTicket? {
        let itemID = try ItemID(rawValue: subjectID)
        try requirePodcastEpisodeLocalAdmission(episodeID: itemID)
        let heldIDs = try podcastEpisodeIdentityReviewHeldIDs()
        let forcedRedownload = try requiresForcedRedownload(for: itemID)
        guard !heldIDs.contains(itemID), try removalKind(for: itemID) == nil,
              try cloudPreparationImportState(for: itemID) == .none,
              !forcedRedownload,
              let download = try download(for: itemID), download.status == .completed,
              let localURL = download.localURL, FileManager.default.fileExists(atPath: localURL.path) else {
            return nil
        }
        let context = ModelContext(container)
        let id = "\(WorkTicketKind.podcastPreparation.rawValue)|\(subjectID)"
        guard let record = try workTicketRecord(id: id, in: context),
              var ticket = Self.decodeWorkTicket(record),
              ticket.requestSequence == requestSequence,
              ticket.state == .pending || ticket.state == .deferred,
              ticket.attemptCount + 1 == expectedAttemptCount,
              ticket.nextEligibleAt.map({ $0 <= now }) ?? true,
              ticket.attemptCount - (ticket.deferralCount ?? 0) < WorkTicket.maximumPreparationWorkerAttempts else {
            return nil
        }

        ticket.state = .running
        ticket.attemptCount += 1
        ticket.failureKind = nil
        ticket.lastFailureMessage = nil
        ticket.nextEligibleAt = nil
        ticket.runID = nil
        ticket.updatedAt = now
        record.apply(ticket)
        try context.save()
        return Self.decodeWorkTicket(record)
    }
}

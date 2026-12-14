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
    private static func offPeakPolicyObject(_ data: Data?) -> [String: Any]? {
        guard let data,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["kind"] as? String == "offPeak",
              object["window"] as? [String: Any] != nil else { return nil }
        return object
    }

    private static func admissionTime(in policy: [String: Any]) -> Date? {
        guard let raw = policy["admittedAt"] as? NSNumber, raw.doubleValue.isFinite else { return nil }
        return Date(timeIntervalSince1970: raw.doubleValue)
    }

    private static func sameInstant(_ first: Date, _ second: Date) -> Bool {
        abs(first.timeIntervalSince(second)) < 0.001
    }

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

    /// Atomically starts one foreground or helper member from a sealed local
    /// Off-peak opening. Both the ready input and its original admission must
    /// be ready by the opening. Later deadlines wait for the next batch.
    @discardableResult
    public func beginOffPeakPodcastPreparation(
        subjectID: String,
        requestSequence: Int,
        expectedAttemptCount: Int,
        opening: Date,
        contentHash: String,
        policySnapshot: Data,
        processingPolicy: Data,
        admittedAt: Date,
        foreground: Bool,
        at now: Timestamp
    ) throws -> WorkTicket? {
        let itemID = try ItemID(rawValue: subjectID)
        try requirePodcastEpisodeLocalAdmission(episodeID: itemID)
        guard admittedAt <= opening,
              let incomingPolicy = Self.offPeakPolicyObject(processingPolicy),
              let encodedAdmission = Self.admissionTime(in: incomingPolicy),
              Self.sameInstant(encodedAdmission, admittedAt) else { return nil }

        let heldIDs = try podcastEpisodeIdentityReviewHeldIDs()
        guard !heldIDs.contains(itemID), try removalKind(for: itemID) == nil,
              try cloudPreparationImportState(for: itemID) == .none,
              try requiresForcedRedownload(for: itemID) == false,
              let download = try download(for: itemID), download.status == .completed,
              download.updatedAt.date <= opening, download.contentHash == contentHash,
              let localURL = download.localURL,
              FileManager.default.fileExists(atPath: localURL.path) else { return nil }

        let context = ModelContext(container)
        let id = "\(WorkTicketKind.podcastPreparation.rawValue)|\(subjectID)"
        guard let record = try workTicketRecord(id: id, in: context),
              var ticket = Self.decodeWorkTicket(record),
              ticket.requestSequence == requestSequence,
              ticket.requestedAt.date <= opening,
              ticket.state == .pending || ticket.state == .deferred,
              ticket.attemptCount + 1 == expectedAttemptCount,
              ticket.nextEligibleAt.map({ $0.date <= opening }) ?? true,
              ticket.attemptCount - (ticket.deferralCount ?? 0) < WorkTicket.maximumPreparationWorkerAttempts,
              ticket.policySnapshot == nil || ticket.policySnapshot == policySnapshot else { return nil }

        if let existing = Self.offPeakPolicyObject(ticket.processingPolicy) {
            var oldComparable = existing
            var newComparable = incomingPolicy
            let oldAdmission = oldComparable.removeValue(forKey: "admittedAt")
            let newAdmission = newComparable.removeValue(forKey: "admittedAt")
            guard oldComparable as NSDictionary == newComparable as NSDictionary,
                  oldAdmission == nil || (oldAdmission as? NSNumber).map({
                      Self.sameInstant(Date(timeIntervalSince1970: $0.doubleValue), admittedAt)
                  }) == true,
                  (newAdmission as? NSNumber).map({
                      Self.sameInstant(Date(timeIntervalSince1970: $0.doubleValue), admittedAt)
                  }) == true else { return nil }
        } else if ticket.processingPolicy != nil {
            return nil
        }

        guard let episode = try podcastEpisode(for: itemID),
              let subscription = try subscription(for: episode.feedID), subscription.enabled,
              try feedAutomationPolicy(for: episode.feedID).autoPrepare != .off else { return nil }
        if let ready = try readyRevision(for: itemID) {
            let source = try resolvePodcastRevision(itemID: itemID, contentHash: contentHash)
            guard ready.revisionID == source,
                  try preparationOutcome(for: itemID, revisionID: source)?.eligibility != .current else { return nil }
            if ticket.attemptCount == 0 {
                let requestID = PodcastPreparationPipeline.requestID(for: itemID)
                let journal = try preparationJournal(for: requestID)
                guard !journal.contains(where: { entry in
                    guard entry.status.terminal, let result = entry.status.terminalResult else { return false }
                    return result.outcome == .succeeded && result.revisionID == source
                }) else { return nil }
            }
        }

        ticket.state = .running
        ticket.attemptCount += 1
        ticket.failureKind = foreground ? WorkTicketForegroundAttemptMarker.automaticOffPeak.rawValue : nil
        ticket.lastFailureMessage = nil
        ticket.nextEligibleAt = nil
        ticket.runID = nil
        if ticket.policySnapshot == nil { ticket.policySnapshot = policySnapshot }
        ticket.processingPolicy = processingPolicy
        ticket.updatedAt = now
        record.apply(ticket)
        try context.save()
        return Self.decodeWorkTicket(record)
    }
}

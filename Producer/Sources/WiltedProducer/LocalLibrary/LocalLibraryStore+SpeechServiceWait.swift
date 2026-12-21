import Foundation
import SwiftData
import WiltedDomain

extension LocalLibraryStore {
    /// Parks one running preparation attempt because the speech service stayed
    /// down for the worker's whole wait budget. W-INV-056: nothing here counts
    /// as a failure or as one of the ticket's attempts.
    ///
    /// Generation-checked exactly like `deferRunningWorkTicket`: a ticket that
    /// is no longer running, or whose `(requestSequence, attemptCount)` differs,
    /// belongs to a newer request or attempt and is left untouched (nil).
    /// On success the ticket is `.deferred` with `failureKind`
    /// `speech-service-waiting`, `serviceWaitCount` adds one and
    /// `nextEligibleAt` is five minutes out. `attemptCount`, `deferralCount`
    /// and `firstDeferredAt` are not touched, so the labeller's accounting is
    /// unchanged and a resumed run takes a new attempt identity through the
    /// ordinary admission write.
    ///
    /// Only the app's speech probe resumes a parked ticket
    /// (`resumeSpeechServiceWaitingWorkTicket`). Every cap site subtracts
    /// `serviceWaitCount` (`WorkTicket.cappedAttemptCount`).
    @discardableResult
    public func parkRunningWorkTicketForSpeechService(
        subjectID: String, requestSequence: Int, attemptCount: Int,
        at now: Timestamp = Timestamp(Date())
    ) throws -> WorkTicket? {
        try requirePodcastEpisodeLocalAdmission(episodeID: ItemID(rawValue: subjectID))
        let context = ModelContext(container)
        let id = "\(WorkTicketKind.podcastPreparation.rawValue)|\(subjectID)"
        guard let record = try workTicketRecord(id: id, in: context),
              record.requestSequence == requestSequence, record.attemptCount == attemptCount,
              record.state == WorkTicketState.running.rawValue,
              var ticket = Self.decodeWorkTicket(record) else { return nil }
        ticket.state = .deferred
        ticket.failureKind = WorkTicketSpeechWait.waiting.rawValue
        ticket.lastFailureMessage = nil
        ticket.serviceWaitCount += 1
        ticket.nextEligibleAt = Timestamp(now.date.addingTimeInterval(WorkTicket.speechServiceWaitSeconds))
        ticket.updatedAt = now
        record.apply(ticket)
        try context.save()
        return ticket
    }

    /// Every podcast preparation ticket parked for the speech service.
    public func speechServiceWaitingWorkTickets() throws -> [WorkTicket] {
        try deferredWorkTickets(kind: .podcastPreparation).filter(\.isSpeechServiceWaiting)
    }

    /// Un-parks one ticket for the probe's dispatch: clears `failureKind` and
    /// `nextEligibleAt` and leaves it `.deferred` on its own request sequence,
    /// so the ordinary admission write that follows spends the new attempt.
    /// Returns nil, changing nothing, unless the ticket is still parked on
    /// exactly `requestSequence` (a newer request or a cancel wins).
    @discardableResult
    public func resumeSpeechServiceWaitingWorkTicket(
        subjectID: String, requestSequence: Int, at now: Timestamp = Timestamp(Date())
    ) throws -> WorkTicket? {
        let context = ModelContext(container)
        let id = "\(WorkTicketKind.podcastPreparation.rawValue)|\(subjectID)"
        guard let record = try workTicketRecord(id: id, in: context),
              record.requestSequence == requestSequence,
              var ticket = Self.decodeWorkTicket(record), ticket.isSpeechServiceWaiting else { return nil }
        ticket.failureKind = nil
        ticket.nextEligibleAt = nil
        ticket.updatedAt = now
        record.apply(ticket)
        try context.save()
        return ticket
    }
}

import Foundation

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedProducer

extension WiltedMacModel {
    /// Closes the exact attempt the helper recorded before regular launch
    /// reconciliation can admit anything else. A committed, current revision
    /// wins over a missing ticket terminal; every uncertain attempt is made
    /// terminal so it cannot automatically send the same request again.
    static func recoverBackgroundEpisode(
        _ run: WiltedBackgroundRun, stopped: Bool, in store: LocalLibraryStore
    ) async throws -> WiltedBackgroundHistory.Outcome {
        guard run.event.kind == .episode,
              let episodeID = run.episodeID,
              let sequence = run.sequence,
              let attemptCount = run.attempt,
              let itemID = try? ItemID(rawValue: episodeID),
              let attempt = try? PreparationAttemptIdentity(
                requestSequence: sequence, attemptCount: attemptCount
              ) else { return .interrupted }

        guard let ticket = try await store.workTicket(kind: .podcastPreparation, subjectID: episodeID) else {
            return stopped ? .stopped : .interrupted
        }
        let sameAttempt = ticket.requestSequence == sequence && ticket.attemptCount == attemptCount
        if sameAttempt,
           let ready = try await store.readyRevision(for: itemID),
           let outcome = try await store.preparationOutcome(for: itemID, revisionID: ready.revisionID),
           outcome.eligibility == .current,
           outcome.producedAt.date >= run.event.startedAt {
            if ticket.state == .running {
                _ = try await store.finishPreparationAttempt(
                    subjectID: episodeID, attempt: attempt, state: .succeeded, at: Timestamp(Date())
                )
            }
            if ticket.state == .running || ticket.state == .succeeded { return .completed }
        }
        guard sameAttempt else { return stopped ? .stopped : .interrupted }
        if ticket.state.isTerminal {
            if ticket.state == .succeeded { return .completed }
            if ticket.state == .cancelled { return .stopped }
            return .interrupted
        }

        if stopped {
            try await store.stopBackgroundPreparation(
                subjectID: episodeID, attempt: attempt, at: Timestamp(Date())
            )
            return .stopped
        }
        if ticket.state == .deferred { return .waiting }

        if ticket.state == .running {
            _ = try await store.finishPreparationAttempt(
                subjectID: episodeID, attempt: attempt, state: .failed,
                failureKind: WorkTicketFailure.interrupted.rawValue,
                lastFailureMessage: "Preparation was interrupted after Wilted quit.",
                at: Timestamp(Date())
            )
        }
        return .interrupted
    }
}
#endif

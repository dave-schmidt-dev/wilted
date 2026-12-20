import Foundation
import os

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedProducer

@MainActor
struct WiltedOffPeakDispatchContext {
    let opening: Date
    let member: WiltedOffPeakBatch.Member
    let admittedAt: Date
    let policySnapshotData: Data
    let processingPolicyData: Data
    let now: @MainActor () -> Date
}

@MainActor
private enum WiltedOffPeakOpeningFlights {
    static var keys: Set<String> = []
}

/// Bound foreground/background episode identity for window outcome writes.
struct WiltedOffPeakEpisodeRecord: Sendable {
    let directory: URL
    let opening: Date?
    let itemID: String
    let title: String

    @MainActor
    func finish(
        _ outcome: WiltedWindowRecord.Outcome,
        startedAt: Date? = nil,
        reason: String? = nil,
        finishedAt: Date,
        transcriptionSeconds: Double? = nil,
        location: WiltedWindowRecord.Location? = nil
    ) async {
        guard let opening else { return }
        await WiltedOffPeakWindowWriters.recordEpisode(
            directory: directory, opening: opening, itemID: itemID, title: title,
            startedAt: startedAt, finishedAt: finishedAt, outcome: outcome,
            failureReason: reason, transcriptionSeconds: transcriptionSeconds, location: location
        )
    }
}

extension WiltedMacModel {
    private static let offPeakLog = Logger(subsystem: "com.zerodelta.wilted.mac", category: "OffPeak")

    /// Encodes the saved Off-peak policy with its immutable admission time.
    /// The extra key is ignored by the existing policy decoder.
    static func encodeOffPeakProcessingPolicy(
        _ policy: WiltedAutomationProcessingPolicy, admittedAt: Date
    ) -> Data? {
        guard policy.isOffPeak,
              let policyData = try? JSONEncoder().encode(policy),
              var object = try? JSONSerialization.jsonObject(with: policyData) as? [String: Any] else {
            return nil
        }
        object["admittedAt"] = admittedAt.timeIntervalSince1970
        return try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    /// Reads the optional immutable admission time from current ticket metadata.
    static func offPeakAdmissionTime(from data: Data?) -> Date? {
        guard let data,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = object["admittedAt"] as? NSNumber,
              raw.doubleValue.isFinite else { return nil }
        return Date(timeIntervalSince1970: raw.doubleValue)
    }

    /// Captures and executes exactly one saved Off-peak opening for both owners.
    /// Only an alarm caller may invoke this method; a repeated call can resume
    /// the sealed member list but can never expand it.
    func runOffPeakOpening(
        _ opening: Date,
        session: WiltedBackgroundSession?,
        now: @escaping @MainActor () -> Date = { Date() }
    ) async throws {
        guard store != nil, session?.isEnabled() != false else { return }
        let directory = libraryURL.deletingLastPathComponent()
        if let session, session.directory.standardizedFileURL != directory.standardizedFileURL { return }
        let settings = Self.loadAutomationSettings(from: preferences)
        guard case let .offPeak(window) = settings.processingPolicy,
              WiltedOffPeakSchedule.currentOpening(for: window, at: now()) == opening else { return }

        let ledger = WiltedOffPeakLedger(directory: directory)
        guard try await ledger.signalAtAlarm(
            opening: opening, window: window, now: now(), afterQuit: session != nil
        ) != nil else { return }
        try await continueOffPeakBatch(
            opening: opening, window: window, ledger: ledger, session: session, now: now
        )
    }

    /// Continues only a pending or sealed opening already written by an alarm.
    /// Bootstrap/reopen never creates a new check.
    func resumeOffPeakBatchIfNeeded(at date: Date) async {
        guard store != nil else { return }
        let settings = Self.loadAutomationSettings(from: preferences)
        guard case let .offPeak(window) = settings.processingPolicy else { return }
        let ledger = WiltedOffPeakLedger(directory: libraryURL.deletingLastPathComponent())
        do {
            guard let opening = WiltedOffPeakSchedule.currentOpening(for: window, at: date) else { return }
            try await continueOffPeakBatch(
                opening: opening,
                window: window, ledger: ledger, session: nil, now: { Date() }
            )
        } catch {
            Self.offPeakLog.warning("Saved opening could not be resumed: \(LogSafeError.describe(error), privacy: .public)")
        }
    }

    private func continueOffPeakBatch(
        opening: Date,
        window: WiltedAutomationOffPeakWindow,
        ledger: WiltedOffPeakLedger,
        session: WiltedBackgroundSession?,
        now: @escaping @MainActor () -> Date
    ) async throws {
        guard let store else { return }
        let key = "\(libraryURL.deletingLastPathComponent().standardizedFileURL.path)|\(opening.timeIntervalSince1970)"
        guard WiltedOffPeakOpeningFlights.keys.insert(key).inserted else { return }
        defer { WiltedOffPeakOpeningFlights.keys.remove(key) }

        guard !isClosingTemporaryState, session?.shouldYield != true,
              openingIsCurrent(opening, window: window, at: now()) else { return }
        let readAt = now()
        guard let batch = try await ledger.perform({ try $0.current(window: window, now: readAt) }),
              batch.opening == opening, !isClosingTemporaryState, session?.shouldYield != true,
              openingIsCurrent(opening, window: window, at: now()) else { return }
        let directory = libraryURL.deletingLastPathComponent()

        let candidates: [WiltedBackgroundPreparationCandidate]
        if let members = batch.members {
            await WiltedOffPeakWindowWriters.admit(
                directory: directory, opening: opening, now: now(),
                memberIDs: members.map(\.episodeID),
                windowEndsAt: WiltedOffPeakWindowWriters.windowEnd(opening: opening, window: window)
            )
            // Reopening after an empty check has no work and no new history.
            guard !members.isEmpty else { return }
            candidates = try await savedOffPeakPreparationCandidates(
                in: store, opening: opening, window: window, session: session,
                now: now(), members: members
            )
        } else {
            candidates = try await savedOffPeakPreparationCandidates(
                in: store, opening: opening, window: window, session: session,
                now: now(), members: nil
            )
            guard !isClosingTemporaryState, session?.shouldYield != true,
                  openingIsCurrent(opening, window: window, at: now()) else { return }
            let members = candidates.map(\.member)
            let sealedAt = now()
            guard try await ledger.perform({
                try $0.seal(opening: opening, window: window, members: members, now: sealedAt)
            }) else { return }
            await WiltedOffPeakWindowWriters.admit(
                directory: directory, opening: opening, now: sealedAt,
                memberIDs: members.map(\.episodeID),
                windowEndsAt: WiltedOffPeakWindowWriters.windowEnd(opening: opening, window: window)
            )
            if members.isEmpty {
                try recordEmptyOffPeakOpening(opening, afterQuit: session != nil)
                return
            }
        }

        guard !isClosingTemporaryState, session?.shouldYield != true,
              openingIsCurrent(opening, window: window, at: now()) else { return }

        if let session {
            configurePreparationPipeline(store, background: true)
            guard let pipeline = podcastPreparationPipeline else { return }
            episodes = candidates.map(\.episode)
            for candidate in candidates {
                guard !session.shouldYield,
                      openingIsCurrent(opening, window: window, at: now()) else { return }
                try await runBackgroundPreparation(
                    candidate, pipeline: pipeline, store: store,
                    session: session, now: now
                )
            }
            await WiltedOffPeakWindowWriters.closeIfComplete(
                directory: directory, opening: opening, at: now()
            )
            return
        }

        for candidate in candidates {
            guard !isClosingTemporaryState,
                  openingIsCurrent(opening, window: window, at: now()) else { break }
            if await automaticWorkIsHeldFresh(candidate.episode.id) {
                await Self.recordOffPeakWindowOutcome(
                    directory: directory, opening: opening, itemID: candidate.episode.id,
                    title: candidate.episode.title, startedAt: nil, finishedAt: now(),
                    outcome: .skipped, reason: "held"
                )
                continue
            }
            adoptAdmittedPreparation(sequence: candidate.ticket.requestSequence, for: candidate.episode.id)
            let episode = episodes.first(where: { $0.id == candidate.episode.id }) ?? candidate.episode
            let dispatch = WiltedOffPeakDispatchContext(
                opening: opening, member: candidate.member, admittedAt: candidate.admittedAt,
                policySnapshotData: candidate.policyData, processingPolicyData: candidate.processingPolicyData, now: now
            )
            if prepareEpisode(
                episode, policySnapshot: candidate.policy, automatic: true,
                processingPolicy: .offPeak(window), at: opening,
                offPeakDispatch: dispatch
            ) {
                removeDeferredAutomaticPreparation(
                    episode.id, leaveQueue: false, preservePreference: true
                )
            } else {
                await Self.recordOffPeakWindowOutcome(
                    directory: directory, opening: opening, itemID: episode.id,
                    title: episode.title, startedAt: nil, finishedAt: now(),
                    outcome: .skipped, reason: "not-started"
                )
                preparationQueue.enter(WiltedMacWaitingPreparation(
                    id: episode.id, title: episode.title, source: episode.feedTitle
                ))
            }
        }
        await WiltedOffPeakWindowWriters.closeIfComplete(
            directory: directory, opening: opening, at: now()
        )
    }

    func openingIsCurrent(
        _ opening: Date, window: WiltedAutomationOffPeakWindow, at date: Date
    ) -> Bool {
        guard case let .offPeak(currentWindow) = Self.loadAutomationSettings(from: preferences).processingPolicy,
              currentWindow == window else { return false }
        return WiltedOffPeakSchedule.currentOpening(for: window, at: date) == opening
    }

    func offPeakMemberIsCurrent(
        _ context: WiltedOffPeakDispatchContext,
        subjectID: String,
        processingPolicy: WiltedAutomationProcessingPolicy,
        at date: Date
    ) -> Bool {
        guard processingPolicy.isOffPeak,
              context.member.episodeID == subjectID,
              context.member.requestSequence > 0,
              context.member.attemptCount >= 0,
              !context.member.contentHash.isEmpty,
              context.admittedAt <= context.opening,
              case let .offPeak(currentWindow) = Self.loadAutomationSettings(from: preferences).processingPolicy,
              processingPolicy == .offPeak(currentWindow),
              WiltedOffPeakSchedule.currentOpening(for: currentWindow, at: date) == context.opening else {
            return false
        }
        return true
    }

    nonisolated static func recordOffPeakWindowOutcome(
        directory: URL,
        opening: Date?,
        itemID: String,
        title: String,
        startedAt: Date?,
        finishedAt: Date,
        outcome: WiltedWindowRecord.Outcome,
        reason: String? = nil,
        transcriptionSeconds: Double? = nil,
        location: WiltedWindowRecord.Location? = nil
    ) async {
        guard let opening else { return }
        await WiltedOffPeakWindowWriters.recordEpisode(
            directory: directory, opening: opening, itemID: itemID, title: title,
            startedAt: startedAt, finishedAt: finishedAt, outcome: outcome,
            failureReason: reason, transcriptionSeconds: transcriptionSeconds, location: location
        )
    }

    private func recordEmptyOffPeakOpening(_ opening: Date, afterQuit: Bool) throws {
        let seconds = Int64(opening.timeIntervalSince1970.rounded(.down))
        let suffix = String(format: "%012llx", UInt64(max(0, seconds)))
        let eventID = UUID(uuidString: "00000000-0000-5000-8000-\(suffix)") ?? UUID()
        let event = WiltedBackgroundHistory.Event(
            id: eventID, kind: .schedule, title: "Off-peak check", startedAt: opening,
            finishedAt: opening, outcome: .skipped, reason: .noWork, afterQuit: afterQuit
        )
        try WiltedBackgroundHistory(directory: libraryURL.deletingLastPathComponent()).record(event)
    }
}
#endif

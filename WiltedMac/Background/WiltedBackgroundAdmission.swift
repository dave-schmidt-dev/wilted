import Foundation

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedProducer

extension WiltedMacModel {
    /// Collects only inputs and admissions already ready at one real opening.
    /// A sealed member list narrows recovery to the exact frozen identities.
    func savedOffPeakPreparationCandidates(
        in store: LocalLibraryStore,
        opening: Date,
        window: WiltedAutomationOffPeakWindow,
        session: WiltedBackgroundSession?,
        now: Date,
        members: [WiltedOffPeakBatch.Member]?
    ) async throws -> [WiltedBackgroundPreparationCandidate] {
        guard case let .offPeak(currentWindow) = Self.loadAutomationSettings(from: preferences).processingPolicy,
              currentWindow == window,
              WiltedOffPeakSchedule.currentOpening(for: window, at: now) == opening,
              session?.shouldYield != true else { return [] }

        let savedJobs = Self.loadDeferredAutomaticPreparations(from: preferences)
        let withdrawals = Self.deferredPreparationWithdrawals(from: preferences)
        let savedTickets: [WorkTicket]
        if let members {
            var exact: [WorkTicket] = []
            for member in members.sorted(by: { $0.requestSequence < $1.requestSequence }) {
                if let ticket = try await store.workTicket(
                    kind: .podcastPreparation, subjectID: member.episodeID
                ) { exact.append(ticket) }
            }
            savedTickets = exact
        } else {
            savedTickets = try await store.workTickets()
                .filter { $0.kind == .podcastPreparation }
                .sorted {
                    if $0.requestSequence != $1.requestSequence { return $0.requestSequence < $1.requestSequence }
                    return $0.subjectID < $1.subjectID
                }
        }
        preparationRequestSequence = max(
            preparationRequestSequence, savedTickets.map(\.requestSequence).max() ?? 0
        )

        let queue = try await store.podcastQueueState()
        let queueIDs = Set(queue.episodeIDs.map(\.rawValue))
        let heldIDs = Set(try await store.podcastEpisodeIdentityReviewHeldIDs().map(\.rawValue))
        podcastQueueIDs = queue.episodeIDs.map(\.rawValue)
        possibleDuplicateHeldIDs = heldIDs

        var result: [WiltedBackgroundPreparationCandidate] = []
        for original in savedTickets {
            // A Google request belongs to the app that tracks it, never to a local run.
            if original.hasCloudPreparationMark { continue }
            guard session?.shouldYield != true,
                  original.state == .pending || original.state == .deferred,
                  original.requestedAt.date <= opening,
                  original.nextEligibleAt.map({ $0.date <= opening }) ?? true,
                  original.cappedAttemptCount < WorkTicket.maximumPreparationWorkerAttempts,
                  !withdrawals[original.subjectID, default: []].contains(original.requestSequence) else { continue }

            let saved = savedJobs.first {
                $0.episodeID == original.subjectID && $0.requestSequence == original.requestSequence
            }
            guard saved?.notBefore.map({ $0 <= opening }) ?? true else { continue }
            let alreadyAdmitted = saved != nil
                || (original.policySnapshot != nil && original.processingPolicy != nil)
            guard queueIDs.contains(original.subjectID) || alreadyAdmitted else { continue }
            let recordedAdmission = Self.offPeakAdmissionTime(from: original.processingPolicy)
                ?? saved?.admittedAt

            let policyData: Data
            let processingData: Data
            if let saved {
                if original.policySnapshot == nil {
                    guard original.state == .pending, original.attemptCount == 0 else { continue }
                    guard let encoded = try? JSONEncoder().encode(saved.policySnapshot) else { continue }
                    policyData = encoded
                } else {
                    guard let existingSnapshot = original.policySnapshot else { continue }
                    policyData = existingSnapshot
                    guard (try? JSONDecoder().decode(
                        PodcastPreparationPolicySnapshot.self, from: policyData
                    )) == saved.policySnapshot else { continue }
                }
                if let existing = original.processingPolicy {
                    guard let decoded = try? JSONDecoder().decode(
                        WiltedAutomationProcessingPolicy.self, from: existing
                    ), decoded == saved.processingPolicy else { continue }
                    if let recordedAdmission, let savedAdmission = saved.admittedAt,
                       abs(recordedAdmission.timeIntervalSince(savedAdmission)) >= 0.001 { continue }
                    processingData = existing
                } else {
                    guard original.state == .pending, original.attemptCount == 0 else { continue }
                    guard let encoded = try? JSONEncoder().encode(saved.processingPolicy) else { continue }
                    processingData = encoded
                }
            } else {
                guard let existingPolicy = original.policySnapshot,
                      let existingProcessing = original.processingPolicy else { continue }
                policyData = existingPolicy
                processingData = existingProcessing
            }
            guard !policyData.isEmpty, !processingData.isEmpty,
                  let policy = try? JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: policyData),
                  let processing = try? JSONDecoder().decode(WiltedAutomationProcessingPolicy.self, from: processingData),
                  case .offPeak = processing else { continue }

            guard members == nil || members?.contains(where: {
                $0.episodeID == original.subjectID
                    && $0.requestSequence == original.requestSequence
                    && $0.attemptCount == original.attemptCount
            }) == true else { continue }
            guard let itemID = try? ItemID(rawValue: original.subjectID),
                  let record = try await store.podcastEpisode(for: itemID),
                  let subscription = try await store.subscription(for: record.feedID),
                  subscription.enabled,
                  try await store.removalKind(for: itemID) == nil,
                  !heldIDs.contains(original.subjectID),
                  try await store.cloudPreparationImportState(for: itemID) == .none,
                  try await store.requiresForcedRedownload(for: itemID) == false,
                  let download = try await store.download(for: itemID),
                  download.status == .completed, download.updatedAt.date <= opening,
                  let sourceURL = download.localURL, FileManager.default.fileExists(atPath: sourceURL.path),
                  let contentHash = download.contentHash, !contentHash.isEmpty,
                  try await backgroundInputIsUnprepared(
                    itemID, contentHash: contentHash, ticket: original, in: store
                  ) else { continue }
            let admittedAt = recordedAdmission
                ?? max(original.requestedAt.date, download.updatedAt.date)
            guard admittedAt <= opening else { continue }
            let admittedProcessingData = Self.encodeOffPeakProcessingPolicy(
                processing, admittedAt: admittedAt
            ) ?? processingData
            guard members == nil || members?.contains(where: {
                $0.episodeID == original.subjectID && $0.contentHash == contentHash
            }) == true else { continue }
            do { try await store.requirePodcastEpisodeLocalAdmission(episodeID: itemID) }
            catch { continue }

            let feedPolicy = try await store.feedAutomationPolicy(for: record.feedID)
            guard !EpisodeAdmissionService.suppressesAutomaticPreparation(feedPolicy) else { continue }
            let feed = try await store.podcastFeed(for: record.feedID)
            let episode = WiltedMacEpisode(
                id: original.subjectID,
                title: record.title,
                feedTitle: feed?.title ?? record.author ?? "Podcast",
                summary: record.notes?.components(separatedBy: .newlines).first ?? record.title,
                notes: record.notes,
                artworkURL: record.artworkURL,
                releasedAt: record.publishedTime?.date ?? record.createdAt.date,
                publishedAt: record.publishedTime?.date,
                sourceDurationSeconds: record.durationSeconds,
                durationSeconds: record.durationSeconds,
                playbackSeconds: 0,
                downloadState: .completed,
                feedID: record.feedID.rawValue,
                feedURL: record.feedURL,
                episodeLink: record.episodeLink,
                enclosureURL: record.enclosureURL
            )

            guard let current = try await store.workTicket(
                kind: .podcastPreparation, subjectID: original.subjectID
            ), current.requestSequence == original.requestSequence,
               current.attemptCount == original.attemptCount,
               current.policySnapshot == original.policySnapshot,
               current.processingPolicy == original.processingPolicy,
               current.state == .pending || current.state == .deferred,
               current.requestedAt.date <= opening,
               current.nextEligibleAt.map({ $0.date <= opening }) ?? true,
               !hasDeferredPreparationWithdrawal(current.subjectID, sequence: current.requestSequence) else { continue }

            let member = WiltedOffPeakBatch.Member(
                episodeID: current.subjectID,
                requestSequence: current.requestSequence,
                attemptCount: current.attemptCount,
                contentHash: contentHash
            )
            if let members, !members.contains(member) { continue }

            result.append(WiltedBackgroundPreparationCandidate(
                ticket: current, episode: episode, policy: policy, policyData: policyData, processing: processing,
                processingPolicyData: admittedProcessingData, admittedAt: admittedAt,
                member: member, opening: opening
            ))
        }

        result.sort {
            if $0.ticket.requestSequence != $1.ticket.requestSequence {
                return $0.ticket.requestSequence < $1.ticket.requestSequence
            }
            return $0.ticket.subjectID < $1.ticket.subjectID
        }
        for candidate in result {
            preparationRequestSequences[candidate.ticket.subjectID] = candidate.ticket.requestSequence
        }
        return result
    }
}
#endif

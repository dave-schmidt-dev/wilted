import Foundation

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedProducer

private struct WiltedBackgroundProvisionalCandidate {
    let ticket: WorkTicket
    let policyData: Data
    let processingData: Data
    let policy: PodcastPreparationPolicySnapshot
    let processing: WiltedAutomationProcessingPolicy
    let needsPolicyBackfill: Bool
}

extension WiltedMacModel {
    /// Resolves saved Off-peak admissions before projecting any episode rows.
    /// Bare reservations are bridged only after the exact saved preference,
    /// deadline, authority, duplicate hold and current downloaded input pass.
    func savedBackgroundPreparationCandidates(
        in store: LocalLibraryStore, session: WiltedBackgroundSession, now: Date
    ) async throws -> [WiltedBackgroundPreparationCandidate] {
        let savedJobs = Self.loadDeferredAutomaticPreparations(from: preferences)
        let withdrawals = Self.deferredPreparationWithdrawals(from: preferences)
        let savedTickets = try await store.workTickets()
            .filter { $0.kind == .podcastPreparation }
            .sorted {
                if $0.requestSequence != $1.requestSequence { return $0.requestSequence < $1.requestSequence }
                return $0.subjectID < $1.subjectID
            }
        preparationRequestSequence = max(
            preparationRequestSequence, savedTickets.map(\.requestSequence).max() ?? 0
        )

        var provisional: [WiltedBackgroundProvisionalCandidate] = []
        for original in savedTickets where original.state == .pending || original.state == .deferred {
            guard !withdrawals[original.subjectID, default: []].contains(original.requestSequence),
                  original.nextEligibleAt.map({ $0.date <= now }) ?? true,
                  original.attemptCount - (original.deferralCount ?? 0) < WorkTicket.maximumPreparationWorkerAttempts else {
                continue
            }
            let saved = savedJobs.first(where: {
                $0.episodeID == original.subjectID && $0.requestSequence == original.requestSequence
            })
            if saved?.notBefore.map({ $0 > now }) == true { continue }
            let backfill = original.policySnapshot == nil
            let snapshotData: Data
            let processingData: Data
            if backfill {
                guard original.state == .pending, original.attemptCount == 0,
                      original.processingPolicy == nil, let saved,
                      saved.notBefore.map({ $0 <= now }) ?? true,
                      let encodedPolicy = try? JSONEncoder().encode(saved.policySnapshot),
                      let encodedProcessing = try? JSONEncoder().encode(saved.processingPolicy) else { continue }
                snapshotData = encodedPolicy
                processingData = encodedProcessing
            } else {
                guard let existingSnapshot = original.policySnapshot,
                      let existingProcessing = original.processingPolicy else { continue }
                snapshotData = existingSnapshot
                processingData = existingProcessing
            }
            guard let snapshot = try? JSONDecoder().decode(
                      PodcastPreparationPolicySnapshot.self, from: snapshotData
                  ),
                  let processing = try? JSONDecoder().decode(
                      WiltedAutomationProcessingPolicy.self, from: processingData
                  ), case .offPeak = processing,
                  WiltedAutomationCoordinator.preparationPlan(
                      processingPolicy: processing, at: now
                  ) == .prepareNow else { continue }
            provisional.append(WiltedBackgroundProvisionalCandidate(
                ticket: original, policyData: snapshotData, processingData: processingData,
                policy: snapshot, processing: processing, needsPolicyBackfill: backfill
            ))
        }
        guard !provisional.isEmpty else {
            preparationRequestSequences = [:]
            return []
        }

        // These small targeted reads are delayed until an explicit saved
        // Off-peak job is due. Waiting outside hours does not write history.
        let queue = try await store.podcastQueueState()
        let heldIDs = Set(try await store.podcastEpisodeIdentityReviewHeldIDs().map(\.rawValue))
        let subscriptions = Dictionary(
            uniqueKeysWithValues: try await store.subscriptions().map { ($0.feedID.rawValue, $0) }
        )
        podcastQueueIDs = queue.episodeIDs.map(\.rawValue)
        possibleDuplicateHeldIDs = heldIDs

        var result: [WiltedBackgroundPreparationCandidate] = []
        for candidate in provisional {
            guard !session.shouldYield else { break }
            let id = candidate.ticket.subjectID
            guard !withdrawals[id, default: []].contains(candidate.ticket.requestSequence),
                  let itemID = try? ItemID(rawValue: id),
                  let record = try await store.podcastEpisode(for: itemID),
                  subscriptions[record.feedID.rawValue]?.enabled == true,
                  try await store.removalKind(for: itemID) == nil else { continue }
            guard !heldIDs.contains(id) else {
                recordBackgroundSkip(session, title: record.title, reason: .held, at: now)
                continue
            }
            guard try await store.cloudPreparationImportState(for: itemID) == .none else {
                recordBackgroundSkip(session, title: record.title, reason: .changedOwner, at: now)
                continue
            }
            guard try await store.requiresForcedRedownload(for: itemID) == false,
                  let download = try await store.download(for: itemID), download.status == .completed,
                  let sourceURL = download.localURL, FileManager.default.fileExists(atPath: sourceURL.path),
                  let contentHash = download.contentHash, !contentHash.isEmpty else {
                recordBackgroundSkip(session, title: record.title, reason: .missingAudio, at: now)
                continue
            }
            do { try await store.requirePodcastEpisodeLocalAdmission(episodeID: itemID) }
            catch {
                recordBackgroundSkip(session, title: record.title, reason: .changedOwner, at: now)
                continue
            }
            guard try await backgroundInputIsUnprepared(
                itemID, contentHash: contentHash, ticket: candidate.ticket, in: store
            ) else {
                recordBackgroundSkip(session, title: record.title, reason: .noWork, at: now)
                continue
            }
            if candidate.needsPolicyBackfill {
                guard let current = try await store.workTicket(
                    kind: .podcastPreparation, subjectID: candidate.ticket.subjectID
                ), current.requestSequence == candidate.ticket.requestSequence,
                   current.state == .pending, current.attemptCount == 0,
                   current.policySnapshot == nil, current.processingPolicy == nil,
                   !hasDeferredPreparationWithdrawal(current.subjectID, sequence: current.requestSequence) else {
                    continue
                }
                do {
                    _ = try await store.applyWorkTicketTransition(
                        kind: .podcastPreparation, subjectID: current.subjectID,
                        requestSequence: current.requestSequence,
                        policySnapshot: candidate.policyData, processingPolicy: candidate.processingData,
                        to: .pending, at: Timestamp(now)
                    )
                } catch {
                    recordBackgroundSkip(session, title: record.title, reason: .changedOwner, at: now)
                    continue
                }
                if hasDeferredPreparationWithdrawal(current.subjectID, sequence: current.requestSequence) {
                    _ = try? await store.applyWorkTicketTransition(
                        kind: .podcastPreparation, subjectID: current.subjectID,
                        requestSequence: current.requestSequence, to: .cancelled, at: Timestamp(now)
                    )
                    continue
                }
            }
            guard let refreshed = try await store.workTicket(
                kind: .podcastPreparation, subjectID: candidate.ticket.subjectID
            ), refreshed.requestSequence == candidate.ticket.requestSequence,
               refreshed.policySnapshot == candidate.policyData,
               refreshed.processingPolicy == candidate.processingData,
               refreshed.state == .pending || refreshed.state == .deferred,
               !hasDeferredPreparationWithdrawal(refreshed.subjectID, sequence: refreshed.requestSequence) else {
                continue
            }
            let feed = try await store.podcastFeed(for: record.feedID)
            let episode = WiltedMacEpisode(
                id: candidate.ticket.subjectID,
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
            result.append(WiltedBackgroundPreparationCandidate(
                ticket: refreshed, episode: episode, policy: candidate.policy, processing: candidate.processing
            ))
        }
        preparationRequestSequences = Dictionary(
            result.map { ($0.ticket.subjectID, $0.ticket.requestSequence) },
            uniquingKeysWith: { _, newer in newer }
        )
        return result
    }
}
#endif

import Foundation
import SwiftData
import WiltedDomain

extension LocalLibraryStore {
    /// Snapshot of whether an episode is currently eligible for a cloud-prepared save.
    struct CloudSavePreflight: Sendable {
        let episode: PodcastEpisode?
        let isKept: Bool
        let hasReadyOrCompletedMedia: Bool
    }

    /// Commits a Cloud-prepared episode's revision, completed download, transcript,
    /// outcome, lifetime statistics, journal entries and succeeded work ticket in
    /// one atomic save.
    ///
    /// Every precondition is verified inside this actor turn with no suspension
    /// points so a late, cancelled, replaced, skipped or already-downloaded
    /// episode is refused as `.superseded` without writing.
    @discardableResult
    public func saveCloudPrepared(
        requestID: String,
        revision: AudioRevision,
        mediaURL: URL,
        transcript: Transcript,
        download: PodcastDownload,
        outcome: PodcastPreparationOutcome,
        lifetimeStatistics: [LifetimeStatisticContribution] = [],
        journalEntries: [PreparationJournalEntry] = [],
        at now: Timestamp
    ) throws -> WorkTicket {
        do {
            try requirePodcastEpisodeLocalAdmission(episodeID: revision.itemID)
        } catch {
            throw PodcastCloudSaveError.superseded
        }
        try validatePreparedRecords(
            revision: revision, mediaURL: mediaURL, transcript: transcript,
            download: download, outcome: outcome)
        // A save that lost a race may find its file already removed; never record
        // a revision that has no audio.
        guard PodcastCloudRequestMark.isLowercaseUUID(requestID),
              FileManager.default.fileExists(atPath: mediaURL.path) else {
            throw PodcastCloudSaveError.superseded
        }

        let context = ModelContext(container)
        context.autosaveEnabled = false
        defer { if context.hasChanges { context.rollback() } }

        let rawEpisodeID = revision.itemID.rawValue
        var episodeQuery = FetchDescriptor<LocalLibrarySchemaV13Models.PodcastEpisodeRecord>(
            predicate: #Predicate { $0.id == rawEpisodeID }
        )
        episodeQuery.fetchLimit = 1
        guard let episodeRecord = try context.fetch(episodeQuery).first,
              episodeRecord.removalKind == nil else {
            throw PodcastCloudSaveError.superseded
        }

        var decisionQuery = FetchDescriptor<LocalLibrarySchemaV16Models.EpisodeDecisionRecord>(
            predicate: #Predicate { $0.episodeID == rawEpisodeID }
        )
        decisionQuery.fetchLimit = 1
        guard let decisionRecord = try context.fetch(decisionQuery).first,
              decisionRecord.decision == EpisodeDecision.keep.rawValue else {
            throw PodcastCloudSaveError.superseded
        }

        let ticketID = "\(WorkTicketKind.podcastPreparation.rawValue)|\(rawEpisodeID)"
        guard let ticketRecord = try workTicketRecord(id: ticketID, in: context),
              var ticket = Self.decodeWorkTicket(ticketRecord),
              ticket.state == .pending,
              let snapshotData = ticket.policySnapshot,
              let snapshot = try? JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: snapshotData),
              snapshot.cloudRequest?.requestID == requestID else {
            throw PodcastCloudSaveError.superseded
        }

        let existingRevisions = try context.fetch(
            FetchDescriptor<LocalLibrarySchemaV3Models.RevisionRecord>(
                predicate: #Predicate { $0.itemID == rawEpisodeID }
            )
        )
        guard !existingRevisions.contains(where: { $0.mediaURL != nil }) else {
            throw PodcastCloudSaveError.superseded
        }

        var downloadQuery = FetchDescriptor<LocalLibrarySchemaV10Models.PodcastDownloadRecord>(
            predicate: #Predicate { $0.episodeID == rawEpisodeID }
        )
        downloadQuery.fetchLimit = 1
        if let existingDownload = try context.fetch(downloadQuery).first,
           existingDownload.status == PodcastDownloadStatus.completed.rawValue {
            throw PodcastCloudSaveError.superseded
        }

        try upsertRevisionRecord(revision, mediaURL: mediaURL, site: .readyRevisionWithOutcome, in: context)
        try upsert(transcript, in: context)
        try upsertDownloadRecord(download, in: context)
        try upsertPreparationOutcome(outcome, in: context)
        try appendLifetimeStatistics(lifetimeStatistics, in: context)

        ticket.state = .succeeded
        // PreparationAttemptIdentity requires attemptCount >= 1 so journal rows stay bound.
        ticket.attemptCount = max(1, ticket.attemptCount)
        ticket.failureKind = nil
        ticket.lastFailureMessage = nil
        ticket.nextEligibleAt = nil
        ticket.runID = nil
        ticket.updatedAt = now
        ticketRecord.apply(ticket)

        let encoder = JSONEncoder()
        for entry in journalEntries where entry.itemID == revision.itemID {
            let recordID = entry.id
            var descriptor = FetchDescriptor<LocalLibrarySchemaV3Models.PreparationRecord>(
                predicate: #Predicate { $0.id == recordID }
            )
            descriptor.fetchLimit = 1
            if let existing = try context.fetch(descriptor).first {
                guard entry.status.emittedAt.date >= existing.emittedAt else { continue }
                existing.itemID = entry.itemID.rawValue
                existing.requestID = entry.requestID
                existing.statusData = try encoder.encode(entry.status)
                existing.emittedAt = entry.status.emittedAt.date
            } else {
                context.insert(try LocalLibrarySchemaV3Models.PreparationRecord(entry))
            }
        }

        try context.save()
        return ticket
    }

    /// Replaces a pending preparation ticket's stored snapshot only while it still
    /// holds `old`. `old == new` refreshes the snapshot. Leaves `requestSequence`,
    /// `attemptCount` and `requestedAt` untouched.
    @discardableResult
    public func rebindCloudRequest(
        episodeID: ItemID,
        old: String,
        new: String,
        policy: PodcastPreparationPolicySnapshot,
        at now: Timestamp
    ) throws -> Bool {
        try requirePodcastEpisodeLocalAdmission(episodeID: episodeID)
        guard PodcastCloudRequestMark.isLowercaseUUID(old),
              PodcastCloudRequestMark.isLowercaseUUID(new),
              policy.cloudRequest?.requestID == new else {
            return false
        }
        let encoded = try JSONEncoder().encode(policy)
        let context = ModelContext(container)
        let ticketID = "\(WorkTicketKind.podcastPreparation.rawValue)|\(episodeID.rawValue)"
        guard let record = try workTicketRecord(id: ticketID, in: context),
              let ticket = Self.decodeWorkTicket(record),
              ticket.state == .pending,
              let snapshotData = ticket.policySnapshot,
              let currentPolicy = try? JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: snapshotData),
              currentPolicy.cloudRequest?.requestID == old else {
            return false
        }
        record.policySnapshot = encoded
        record.updatedAt = now.date
        try context.save()
        return true
    }

    /// Turns the pending ticket that still holds `requestID` into ordinary work
    /// for this Mac, in one save. Nil when the ticket was cancelled, replaced or
    /// handed over meanwhile, so late work never revives an episode.
    public func replaceCloudRequest(
        episodeID: ItemID, requestID: String, with policy: PodcastPreparationPolicySnapshot,
        processingPolicy: Data?, requestSequence: Int, at now: Timestamp
    ) throws -> WorkTicket? {
        guard policy.cloudRequest == nil else { return nil }
        let ticketID = "\(WorkTicketKind.podcastPreparation.rawValue)|\(episodeID.rawValue)"
        guard let record = try workTicketRecord(id: ticketID, in: ModelContext(container)),
              let ticket = Self.decodeWorkTicket(record), ticket.state == .pending,
              ticket.requestSequence < requestSequence,
              ticket.cloudPreparationMark?.requestID == requestID else { return nil }
        return try transitionWorkTicket(
            kind: .podcastPreparation, subjectID: episodeID.rawValue, requestSequence: requestSequence,
            resolvedItemID: episodeID.rawValue, policySnapshot: try JSONEncoder().encode(policy),
            processingPolicy: processingPolicy, to: .pending, at: now, reAdmitting: true)
    }

    /// Lists every pending preparation ticket that carries a valid Cloud request mark,
    /// ordered by request sequence.
    public func cloudRequestTickets() throws -> [(episodeID: ItemID, requestID: String, ticket: WorkTicket)] {
        let context = ModelContext(container)
        let kindRaw = WorkTicketKind.podcastPreparation.rawValue
        let pendingRaw = WorkTicketState.pending.rawValue
        let query = FetchDescriptor<LocalLibraryCurrentWorkTicketRecord>(
            predicate: #Predicate { $0.kind == kindRaw && $0.state == pendingRaw },
            sortBy: [SortDescriptor(\.requestSequence, order: .forward)]
        )
        let records = try context.fetch(query)
        let decoder = JSONDecoder()
        var result: [(episodeID: ItemID, requestID: String, ticket: WorkTicket)] = []
        for record in records {
            guard let ticket = Self.decodeWorkTicket(record),
                  let episodeID = try? ItemID(rawValue: ticket.subjectID),
                  let snapshotData = ticket.policySnapshot,
                  let snapshot = try? decoder.decode(PodcastPreparationPolicySnapshot.self, from: snapshotData),
                  let mark = snapshot.cloudRequest else { continue }
            result.append((episodeID: episodeID, requestID: mark.requestID, ticket: ticket))
        }
        return result
    }

    /// Fast preflight so `saveCloudResult` does no spelling or chapter work for a
    /// skipped or already-downloaded episode before the final fenced save.
    func cloudSavePreflight(for episodeID: ItemID) throws -> CloudSavePreflight {
        let context = ModelContext(container)
        let rawEpisodeID = episodeID.rawValue
        var episodeQuery = FetchDescriptor<LocalLibrarySchemaV13Models.PodcastEpisodeRecord>(
            predicate: #Predicate { $0.id == rawEpisodeID }
        )
        episodeQuery.fetchLimit = 1
        let episodeRecord = try context.fetch(episodeQuery).first
        var decisionQuery = FetchDescriptor<LocalLibrarySchemaV16Models.EpisodeDecisionRecord>(
            predicate: #Predicate { $0.episodeID == rawEpisodeID }
        )
        decisionQuery.fetchLimit = 1
        let decisionRecord = try context.fetch(decisionQuery).first
        let isKept = episodeRecord != nil && episodeRecord?.removalKind == nil
            && decisionRecord?.decision == EpisodeDecision.keep.rawValue

        let existingRevisions = try context.fetch(
            FetchDescriptor<LocalLibrarySchemaV3Models.RevisionRecord>(
                predicate: #Predicate { $0.itemID == rawEpisodeID }
            )
        )
        var downloadQuery = FetchDescriptor<LocalLibrarySchemaV10Models.PodcastDownloadRecord>(
            predicate: #Predicate { $0.episodeID == rawEpisodeID }
        )
        downloadQuery.fetchLimit = 1
        let hasDownload = try context.fetch(downloadQuery).first?.status
            == PodcastDownloadStatus.completed.rawValue
        let hasMedia = hasDownload || existingRevisions.contains(where: { $0.mediaURL != nil })
        let episode = try podcastEpisode(for: episodeID)
        return CloudSavePreflight(episode: episode, isKept: isKept, hasReadyOrCompletedMedia: hasMedia)
    }

    /// Whether any store record (revision, download, or artwork) currently names `url`.
    func isMediaURLReferenced(_ url: URL) throws -> Bool {
        let reachable = try storedMediaPaths().reachable
        return !reachable.isDisjoint(with: MediaPathIdentity.keys(for: url))
    }
}

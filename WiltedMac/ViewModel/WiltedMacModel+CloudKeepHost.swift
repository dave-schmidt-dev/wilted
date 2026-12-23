import Foundation
import WiltedDomain
import WiltedProducer

enum WiltedCloudPrepareHostError: Error {
    case unavailable
    case ticketChanged
}

/// The model side of `WiltedCloudPrepareHost`: builds starts from the ticket's
/// saved policy, saves results through the pipeline, and hands a ticket over
/// to this Mac when Google will not do it.
extension WiltedMacModel {
    func makeCloudPrepareHost() -> WiltedCloudPrepareHost {
        WiltedCloudPrepareHost(
            makeStart: { [weak self] episodeID, requestID, audioSeconds in
                guard let self else { throw CancellationError() }
                return try await self.cloudMakeStart(
                    episodeID: episodeID, requestID: requestID, audioSeconds: audioSeconds)
            },
            rebind: { [weak self] episodeID, old, new in
                guard let self else { throw CancellationError() }
                return try await self.cloudRebind(episodeID: episodeID, old: old, new: new)
            },
            askWorker: { [weak self] request in
                guard let self else { throw CancellationError() }
                return try await self.cloudAskWorker(request)
            },
            save: { [weak self] episodeID, requestID, answer in
                guard let self else { throw CancellationError() }
                return try await self.cloudSave(episodeID: episodeID, requestID: requestID, answer: answer)
            },
            handOver: { [weak self] episodeID, requestID, route in
                guard let self else { return }
                await self.cloudHandOver(episodeID: episodeID, requestID: requestID, route: route)
            },
            report: { [weak self] episodeID, requestID, state in
                guard let self else { return }
                await self.cloudReport(episodeID: episodeID, requestID: requestID, state: state)
            })
    }

    // MARK: Start and rebind

    /// Nil when the ticket no longer waits. A failed read throws, so the tracker
    /// retries instead of treating the request as withdrawn.
    private func ticketPolicy(for episodeID: String, store: LocalLibraryStore) async throws -> (
        ticket: WorkTicket, policy: PodcastPreparationPolicySnapshot
    )? {
        guard let ticket = try await store.workTicket(kind: .podcastPreparation, subjectID: episodeID),
              ticket.state == .pending, let data = ticket.policySnapshot,
              let policy = try? JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: data)
        else { return nil }
        return (ticket, policy)
    }

    func cloudMakeStart(
        episodeID: String, requestID: String, audioSeconds: Double
    ) async throws -> WiltedCloudPrepareStart {
        guard let store, let pipeline = podcastPreparationPipeline,
              let itemID = try? ItemID(rawValue: episodeID),
              let current = try await ticketPolicy(for: episodeID, store: store),
              current.policy.cloudRequest?.requestID == requestID else {
            throw WiltedCloudPrepareHostError.unavailable
        }
        let consent = WiltedGoogleAIConsent.isSaved(in: preferences)
        let start = try await pipeline.cloudRequest(
            episodeID: itemID, requestID: requestID, policy: current.policy,
            audioSeconds: audioSeconds, cloudConsent: consent)
        let rebound = try await pipeline.rebindCloudRequest(
            episodeID: itemID, old: requestID, new: requestID, policy: start.policy)
        guard rebound else { throw WiltedCloudPrepareHostError.ticketChanged }
        return try cloudStart(from: start)
    }

    func cloudRebind(episodeID: String, old: String, new: String) async throws -> Bool {
        guard let store, let pipeline = podcastPreparationPipeline,
              let itemID = try? ItemID(rawValue: episodeID) else {
            throw WiltedCloudPrepareHostError.unavailable
        }
        guard let current = try await ticketPolicy(for: episodeID, store: store),
              let mark = current.policy.cloudRequest else { return false }
        if old == new {
            return mark.requestID == new
        }
        guard mark.requestID == old else { return false }
        let stated = try await store.podcastEpisode(for: itemID)?.durationSeconds
        let reserved = WiltedCloudPreparePricing.reservedAudioSeconds(statedAudioSeconds: stated)
        let consent = WiltedGoogleAIConsent.isSaved(in: preferences)
        let start = try await pipeline.cloudRequest(
            episodeID: itemID, requestID: new, policy: current.policy,
            audioSeconds: reserved, cloudConsent: consent)
        return try await pipeline.rebindCloudRequest(
            episodeID: itemID, old: old, new: new, policy: start.policy)
    }

    private func cloudStart(from start: PodcastCloudPrepareStart) throws -> WiltedCloudPrepareStart {
        let config = start.cloud
        let transcript: [String: Any] = [
            "bucket": config.bucket, "job": config.job, "region": config.region,
            "imageDigest": config.imageDigest, "project": config.project,
            "storeDirectory": config.storeDirectory,
        ]
        return WiltedCloudPrepareStart(
            requestID: start.requestID, prepareRequest: start.prepareRequest,
            modelRequests: start.modelRequests, cloudTranscript: transcript)
    }

    // MARK: Worker, save and report

    func cloudAskWorker(_ request: Data) async throws -> Data {
        if let override = cloudPrepareAskWorkerOverride { return try await override(request) }
        let runner: any PodcastPipelineRunning = podcastPipelineRunnerFactory?()
            ?? SubprocessPodcastPipelineRunner()
        return try await runner.run(request: request, onProgress: { _ in })
    }

    func cloudSave(episodeID: String, requestID: String, answer: Data) async throws -> WiltedCloudPrepareSaveOutcome {
        guard let pipeline = podcastPreparationPipeline,
              let itemID = try? ItemID(rawValue: episodeID) else {
            throw WiltedCloudPrepareHostError.unavailable
        }
        do {
            let result = try await pipeline.saveCloudResult(
                episodeID: itemID, requestID: requestID, answer: answer)
            await refreshAfterCloudPrepared(episodeID: episodeID, itemID: itemID, result: result)
            return .saved
        } catch let error as PodcastCloudSaveError {
            switch error {
            case .superseded: return .superseded
            case .malformed: return .unusable
            }
        } catch {
            throw error
        }
    }

    func refreshAfterCloudPrepared(
        episodeID: String, itemID: ItemID, result: PodcastPreparationResult
    ) async {
        if cloudPreparationOpenRequestIDs[episodeID] != nil { cloudPreparationOpenRequestIDs.removeValue(forKey: episodeID) }
        clearCloudPrepareRowState(for: episodeID)
        let title = episodes.first(where: { $0.id == episodeID })?.title ?? "Episode"
        podcastOperationMessage = "\(title): \(result.summary)"
        await refreshAfterPreparedEpisode(episodeID: episodeID, itemID: itemID)
        librarySyncController?.requestPublish()
        refreshProcessorRuns()
        startMorningReportSchedule()
    }

    // MARK: Hand-over

    /// Google will not do it: the same ticket becomes an unmarked local or
    /// upload run, so it can never return to Google by itself for this Keep.
    func cloudHandOver(episodeID: String, requestID: String, route: WiltedCloudPrepareHandOver) async {
        guard let store,
              let ticket = try? await store.workTicket(kind: .podcastPreparation, subjectID: episodeID),
              ticket.state == .pending, let data = ticket.policySnapshot,
              let policy = try? JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: data),
              let mark = policy.cloudRequest, mark.requestID == requestID else { return }
        let ordinary: PodcastPreparationPolicySnapshot
        let processing: WiltedAutomationProcessingPolicy
        switch route {
        case .uploadPath:
            ordinary = policy.withCloudRequest(nil).withKeptRoute(.uploadPath)
            processing = .immediate
        case .thisMac, .limitTakeover:
            let takeoverModel = await resolveLocalTakeoverModel()
            // Read after the wait, so a change made meanwhile counts.
            let settings = automationSettings
            ordinary = policy.withCloudRequest(nil).resolvedForRun(
                transcriptionModel: takeoverModel.podcastModel,
                precision: settings.transcriptionPrecision.podcastPrecision,
                cloudTranscription: nil, cloudLimitTakeover: true
            ).withKeptRoute(route == .thisMac ? .thisMac : .limitTakeover)
            processing = settings.processingPolicy
        }
        await saveKeptRoute(
            ordinary, processing: processing, over: ticket, requestID: requestID,
            episodeID: episodeID, store: store)
    }
}

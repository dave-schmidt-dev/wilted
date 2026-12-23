import Foundation

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedProducer

enum WiltedMacControlEpisodeLookup {
    case episode(WiltedMacEpisode)
    case failure(WiltedMacControlResponse)
}

extension WiltedMacControlCommands {
    func lookupEpisode(_ query: String) -> WiltedMacControlEpisodeLookup {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // Only what `episodes` lists: a removed or finished row has no buttons in the app.
        let listed = model.episodes.filter(isListed)
        if let exact = listed.first(where: { $0.id == trimmed }) {
            return .episode(exact)
        }
        let matches = listed.filter { $0.title.localizedCaseInsensitiveContains(trimmed) }
        guard !matches.isEmpty else {
            return .failure(.error(.notFound, "Episode not found."))
        }
        guard matches.count == 1 else {
            let names = matches.prefix(5).map { "\($0.title) (\($0.id))" }.joined(separator: ", ")
            let more = matches.count > 5 ? ", ..." : ""
            return .failure(.error(
                .badRequest,
                "\(matches.count) episodes match \"\(trimmed)\": \(names)\(more)."
            ))
        }
        return .episode(matches[0])
    }

    private func isListed(_ episode: WiltedMacEpisode) -> Bool {
        !model.hiddenEpisodeIDs.contains(episode.id)
            && episode.retiredAt == nil
            && episode.removalKind == nil
            && !model.isEpisodeFinished(episode)
    }

    /// The app's own reason for refusing, only when this command caused it. The message line
    /// keeps the last thing any operation said, which may be about another episode.
    private func refusal(since before: String?, otherwise fallback: String) -> String {
        guard let message = model.podcastOperationMessage, message != before else { return fallback }
        return message
    }

    func runEpisodes(
        feed: String?,
        state: WiltedMacControlEpisodeState?,
        search: String?,
        limit: Int
    ) async -> WiltedMacControlResponse {
        var feedID: String?
        if let feed {
            guard let subscription = resolveFeed(feed) else {
                return .error(.notFound, "Feed not found.")
            }
            feedID = subscription.id
        }

        var rows = model.episodes.filter(isListed)
        if let feedID {
            rows = rows.filter { $0.feedID == feedID }
        }
        if let state {
            rows = rows.filter { Self.episodeState(for: $0) == state }
        }
        let needle = search?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !needle.isEmpty {
            rows = rows.filter {
                $0.title.localizedCaseInsensitiveContains(needle)
                    || $0.feedTitle.localizedCaseInsensitiveContains(needle)
            }
        }
        rows.sort { lhs, rhs in
            let left = lhs.publishedAt ?? lhs.releasedAt
            let right = rhs.publishedAt ?? rhs.releasedAt
            if left != right { return left > right }
            if lhs.title != rhs.title {
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
            return lhs.id < rhs.id
        }

        let matched = rows.count
        let selected = Array(rows.prefix(limit))
        let payload = selected.map { episodeRow(for: $0) }
        let message: String
        if selected.count < matched {
            message = "Showing \(selected.count) of \(matched) episodes."
        } else {
            message = matched == 1 ? "1 episode." : "\(matched) episodes."
        }
        return .ok(message, episodes: payload)
    }

    func runDownload(episode query: String) async -> WiltedMacControlResponse {
        let episode: WiltedMacEpisode
        switch lookupEpisode(query) {
        case let .failure(response): return response
        case let .episode(value): episode = value
        }
        guard episode.downloadState != .completed else {
            return .error(.badRequest, "\(episode.title) is already downloaded.")
        }
        let hadTask = model.podcastDownloadTasks[episode.id] != nil
        guard !hadTask, !episode.downloadState.isInFlight else {
            return .error(.badRequest, "\(episode.title) is already downloading.")
        }
        guard !model.hasActiveCloudPreparation(episode.id), !episode.preparationState.isRunning else {
            return .error(.badRequest, "\(episode.title) is already being prepared on Google Cloud.")
        }
        let messageBefore = model.podcastOperationMessage
        model.downloadEpisode(episode)
        let current = model.episodes.first(where: { $0.id == episode.id })
        let accepted = model.podcastDownloadTasks[episode.id] != nil
            && current?.downloadState.isInFlight == true
        guard accepted else {
            return .error(
                .failed,
                refusal(since: messageBefore, otherwise: "Could not start downloading \(episode.title).")
            )
        }
        return .ok("Started downloading \(episode.title).")
    }

    func runPrepare(episode query: String) async -> WiltedMacControlResponse {
        let episode: WiltedMacEpisode
        switch lookupEpisode(query) {
        case let .failure(response): return response
        case let .episode(value): episode = value
        }
        guard !episode.preparationState.isPrepared else {
            return .error(
                .badRequest,
                "\(episode.title) is already prepared. Use prepare-again to prepare it again."
            )
        }
        guard model.podcastPreparationTasks[episode.id] == nil,
              !model.hasActiveCloudPreparation(episode.id),
              !episode.preparationState.isRunning else {
            return .error(.badRequest, "\(episode.title) is already being prepared.")
        }
        if episode.downloadState != .completed {
            guard model.automationSettings.transcriptionModel.isCloud,
                  model.preparesWithoutLocalAudio(episode) else {
                return .error(.badRequest, "\(episode.title) is not downloaded. Download it first.")
            }
            let existingCloudTasks = Set(model.cloudPreparationTasks.keys)
            let messageBefore = model.podcastOperationMessage
            model.prepareEpisode(episode)
            let addedTasks = model.cloudPreparationTasks
                .filter { !existingCloudTasks.contains($0.key) }
                .map(\.value)
            for task in addedTasks {
                await task.value
            }
            let current = model.episodes.first(where: { $0.id == episode.id })
            let accepted = model.hasActiveCloudPreparation(episode.id)
                || model.podcastPreparationTasks[episode.id] != nil
                || model.podcastDownloadTasks[episode.id] != nil
                || current?.preparationState.isRunning == true
                || current?.downloadState.isInFlight == true
            guard accepted else {
                return .error(
                    .failed,
                    refusal(since: messageBefore, otherwise: "Could not start preparing \(episode.title).")
                )
            }
            return .ok(preparationAcceptedMessage(title: episode.title, id: episode.id))
        }
        let messageBefore = model.podcastOperationMessage
        model.prepareEpisode(episode)
        let accepted = model.podcastPreparationTasks[episode.id] != nil
        guard accepted else {
            return .error(
                .failed,
                refusal(since: messageBefore, otherwise: "Could not start preparing \(episode.title).")
            )
        }
        return .ok(preparationAcceptedMessage(title: episode.title, id: episode.id))
    }

    func runPrepareAgain(episode query: String) async -> WiltedMacControlResponse {
        let episode: WiltedMacEpisode
        switch lookupEpisode(query) {
        case let .failure(response): return response
        case let .episode(value): episode = value
        }
        guard model.canPrepareAgain(episode) else {
            return .error(
                .badRequest,
                "Prepare again is offered only when \(episode.title) was prepared with an older engine "
                    + "or different settings and is not loaded in the player."
            )
        }
        let hadTask = model.podcastPreparationTasks[episode.id] != nil
        let hadRow = model.prepareAgainRows[episode.id]?.isRunning == true
        let hadPreparation = episode.preparationState.isRunning
        let messageBefore = model.podcastOperationMessage
        model.prepareAgain(episode)
        let current = model.episodes.first(where: { $0.id == episode.id })
        let accepted = (!hadRow && model.prepareAgainRows[episode.id]?.isRunning == true)
            || (!hadTask && model.podcastPreparationTasks[episode.id] != nil)
            || (!hadPreparation && current?.preparationState.isRunning == true)
        guard accepted else {
            return .error(
                .failed,
                refusal(since: messageBefore, otherwise: "Could not start preparing \(episode.title).")
            )
        }
        return .ok(preparationAcceptedMessage(title: episode.title, id: episode.id))
    }

    func runCancel(episode query: String) async -> WiltedMacControlResponse {
        let episode: WiltedMacEpisode
        switch lookupEpisode(query) {
        case let .failure(response): return response
        case let .episode(value): episode = value
        }
        let current = model.episodes.first(where: { $0.id == episode.id }) ?? episode
        let id = current.id

        if let waiting = model.preparationQueue.entries.first(where: { $0.id == id }) {
            let task = model.podcastPreparationTasks[id]
            let wasDeferred = model.isDeferredForOffPeak(id)
            let messageBefore = model.podcastOperationMessage
            model.cancelWaitingPreparation(waiting)
            let accepted = task?.isCancelled == true
                || (task != nil && model.podcastPreparationTasks[id] == nil)
                || !model.preparationQueue.itemIDs.contains(id)
                || (wasDeferred && !model.isDeferredForOffPeak(id))
            guard accepted else {
                return .error(
                    .failed,
                    refusal(since: messageBefore, otherwise: "Could not cancel preparation for \(current.title).")
                )
            }
            return .ok("Cancelled preparation for \(current.title).")
        }

        let prepareAgainRunning = model.prepareAgainRows[id]?.isRunning == true
        let cloudActive = model.hasActiveCloudPreparation(id)
        let preparationActive = current.preparationState.isRunning
            || prepareAgainRunning
            || cloudActive
            || model.podcastPreparationTasks[id] != nil
            || model.isDeferredForOffPeak(id)
        if preparationActive {
            let task = model.podcastPreparationTasks[id]
            let wasDeferred = model.isDeferredForOffPeak(id)
            let messageBefore = model.podcastOperationMessage
            model.cancelEpisodePreparation(current)
            // The answer waits for the saved cancellation, not just the row.
            let cloudCancelled = cloudActive ? await model.cloudPreparationIsCancelled(id) : false
            let after = model.episodes.first(where: { $0.id == id })
            let stillPrepareAgain = model.prepareAgainRows[id]?.isRunning == true
            let accepted = task?.isCancelled == true
                || (task != nil && model.podcastPreparationTasks[id] == nil)
                || (wasDeferred && !model.isDeferredForOffPeak(id))
                || (cloudActive ? cloudCancelled : current.preparationState.isRunning && after?.preparationState.isRunning != true
                    && !stillPrepareAgain)
            guard accepted else {
                return .error(
                    .failed,
                    refusal(since: messageBefore, otherwise: "Could not cancel preparation for \(current.title).")
                )
            }
            return .ok("Cancelled preparation for \(current.title).")
        }

        let downloadActive = current.downloadState.isInFlight || model.podcastDownloadTasks[id] != nil
        if downloadActive {
            let task = model.podcastDownloadTasks[id]
            let wasInFlight = current.downloadState.isInFlight
            let messageBefore = model.podcastOperationMessage
            model.cancelEpisodeDownload(current)
            let after = model.episodes.first(where: { $0.id == id })
            let accepted = task?.isCancelled == true
                || (task != nil && model.podcastDownloadTasks[id] == nil)
                || (wasInFlight && after?.downloadState.isInFlight == false)
            guard accepted else {
                return .error(
                    .failed,
                    refusal(since: messageBefore, otherwise: "Could not cancel download for \(current.title).")
                )
            }
            return .ok("Cancelled download for \(current.title).")
        }

        return .error(.badRequest, "Nothing to cancel for \(current.title).")
    }

    func runRemove(
        episode query: String,
        confirm: Bool,
        store: LocalLibraryStore
    ) async -> WiltedMacControlResponse {
        let episode: WiltedMacEpisode
        switch lookupEpisode(query) {
        case let .failure(response): return response
        case let .episode(value): episode = value
        }
        guard confirm else {
            return .error(.needsConfirm, "Confirm removing \(episode.title).")
        }
        let existingWrites = Set(model.subscriptionWriteTasks.keys)
        let messageBefore = model.podcastOperationMessage
        model.removeEpisode(episode)
        let addedTasks = model.subscriptionWriteTasks
            .filter { !existingWrites.contains($0.key) }
            .map(\.value)
        guard !addedTasks.isEmpty else {
            return .error(.failed, refusal(since: messageBefore, otherwise: "Could not remove \(episode.title)."))
        }
        for task in addedTasks {
            await task.value
        }
        do {
            let snapshot = try await store.podcastLibrarySnapshot()
            guard let itemID = try? ItemID(rawValue: episode.id),
                  snapshot.retiredAtByEpisode[itemID] != nil
                    || snapshot.removalKindByEpisode[itemID] != nil else {
                return .error(
                    .failed,
                    refusal(since: messageBefore, otherwise: "Could not confirm removing \(episode.title).")
                )
            }
        } catch {
            return .error(.failed, "Could not confirm removing \(episode.title).")
        }
        return .ok("Removed \(episode.title).")
    }

    static func episodeState(for episode: WiltedMacEpisode) -> WiltedMacControlEpisodeState {
        switch episode.downloadState {
        case .queued, .downloading:
            return .downloading
        case .notDownloaded, .cancelled, .failed:
            switch episode.preparationState {
            case .preparing: return .preparing
            case .failed: return .failed
            case .notPrepared, .prepared:
                return episode.downloadState == .failed ? .failed : .available
            }
        case .completed:
            switch episode.preparationState {
            case .notPrepared: return .downloaded
            case .preparing: return .preparing
            case .prepared: return .prepared
            case .failed: return .failed
            }
        }
    }

    private func episodeRow(for episode: WiltedMacEpisode) -> WiltedMacControlEpisodeRow {
        let duration = episode.sourceDurationSeconds ?? episode.durationSeconds
        let publishDate = episode.publishedAt.map { date in
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            return formatter.string(from: date)
        }
        return WiltedMacControlEpisodeRow(
            id: episode.id,
            title: episode.title,
            feedID: episode.feedID ?? "",
            feed: episode.feedTitle,
            published: publishDate,
            durationSeconds: duration.flatMap { $0.isFinite ? $0 : nil },
            state: Self.episodeState(for: episode),
            status: episode.lifecyclePresentation.label,
            canPrepareAgain: model.canPrepareAgain(episode)
        )
    }

    private func preparationAcceptedMessage(title: String, id: String) -> String {
        if let index = model.preparationQueue.entries.firstIndex(where: { $0.id == id }) {
            let ahead = max(1, model.preparationCounts.preparing + index)
            let noun = ahead == 1 ? "preparation" : "preparations"
            return "\(title) is queued behind \(ahead) \(noun)."
        }
        return "Started preparing \(title)."
    }
}
#endif

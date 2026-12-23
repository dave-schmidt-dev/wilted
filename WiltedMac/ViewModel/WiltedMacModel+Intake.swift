import Foundation
import Observation
import AppKit
import os

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedProducer
#endif

#if WILTED_CLOUDKIT_LIVE
import CloudKit
#endif

extension WiltedMacModel {
    /// The one invalid-address sentence the Add sheet and the model share.
    nonisolated static let invalidArticleURLDetail = "Enter a complete HTTPS article URL."

    /// The address a draft names, or nil unless it is a complete HTTPS URL.
    nonisolated static func articleURL(from draft: String) -> URL? {
        guard let url = URL(string: draft.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https", url.host?.isEmpty == false else { return nil }
        return url
    }

    /// Starts the pasted article, answering whether a run actually began.
    /// A refusal leaves the preparation failed so a direct caller still sees why.
    @discardableResult
    func addArticle() -> Bool {
        addArticle(from: urlDraft)
    }

    /// Adds a selected link without changing the user's draft in the Add sheet.
    @discardableResult
    func addArticle(from address: String) -> Bool {
        guard let url = Self.articleURL(from: address) else {
            preparation = WiltedMacPreparation(
                phase: .failed, detail: Self.invalidArticleURLDetail, fraction: nil, cancellable: false
            )
            return false
        }
        return startArticlePreparation(url)
    }

    /// Re-runs the article the Larder's status row is showing. The canonical
    /// address is kept on the model because the Add sheet clears `urlDraft`.
    func retryArticlePreparation() {
        guard let url = articlePreparationURL ?? Self.articleURL(from: urlDraft) else {
            preparation = WiltedMacPreparation(
                phase: .failed, detail: "Add the article again from the Add sheet.",
                fraction: nil, cancellable: false
            )
            return
        }
        _ = startArticlePreparation(url)
    }

    /// Dismisses a finished article's status row. Work still in flight stays put.
    func dismissArticlePreparation() {
        guard preparation?.phase.isTerminal == true else { return }
        preparation = nil
        articlePreparationURL = nil
    }

    /// The preparation row the Larder renders: nil once the run completed,
    /// because the ready article itself now appears in the list.
    var larderArticlePreparation: WiltedMacPreparation? {
        guard let preparation, preparation.phase != .completed else { return nil }
        return preparation
    }

    @discardableResult
    private func startArticlePreparation(_ url: URL) -> Bool {
        guard let preparedItemID = try? ItemID.derive(from: url) else {
            preparation = WiltedMacPreparation(
                phase: .failed, detail: Self.invalidArticleURLDetail, fraction: nil, cancellable: false
            )
            return false
        }

        if fixtureMode {
            articlePreparationURL = url
            articlePreparationGeneration &+= 1
            preparation = WiltedMacPreparation(
                phase: .preparing, detail: "Validating article URL", fraction: 0, cancellable: true
            )
            return true
        }

#if canImport(WiltedProducer)
        guard let coordinator else {
            preparation = WiltedMacPreparation(
                phase: .failed, detail: "The local larder is unavailable.", fraction: nil, cancellable: false
            )
            return false
        }
        articlePreparationURL = url
        articlePreparationGeneration &+= 1
        let generation = articlePreparationGeneration
        preparationTask?.cancel()
        // Article text-to-speech and podcast preparation share one GPU, so they
        // share the admission gate. This path used to start the coordinator
        // directly: two runs could hold the device at once, which is the thing
        // the gate exists to prevent.
        //
        // Decided now, so the composer can say so now rather than sitting on
        // "Validating article URL" for as long as the run ahead takes. It is
        // read before this request reserves its own place, which would make a
        // free gate read busy.
        let queued = preparationGate.isBusy || !podcastPreparationTasks.isEmpty
        // The place in line is taken here, where the reader asked, so an article
        // orders against podcast requests by intent rather than by whichever
        // task happened to reach the gate first. The run records `.pending`,
        // waits for the slot, and only then records `.running`.
        let admission = reservePreparationAdmission(for: preparedItemID.rawValue)
        let requestSequence = admission.sequence
        preparation = WiltedMacPreparation(
            phase: .preparing,
            detail: queued ? Self.articlePreparationQueuedDetail : "Validating article URL",
            fraction: queued ? nil : 0,
            cancellable: true
        )
        articlePreparationIsPending = true
        preparationTask = Task { [weak self] in
            defer {
                if self?.articlePreparationGeneration == generation {
                    self?.articlePreparationIsPending = false
                }
            }
            guard let gate = self?.preparationGate else { return }
            let subjectID = preparedItemID.rawValue
            guard await self?.recordQueuedPreparation(
                kind: .articlePreparation, subjectID: subjectID, sequence: requestSequence
            ) == true else {
                // The request was never saved, so it must not run: give the place
                // in line back and say so, rather than working behind a ticket
                // that does not exist.
                gate.discard(admission.reservation)
                guard let self, self.articlePreparationGeneration == generation else { return }
                self.preparation = WiltedMacPreparation(
                    phase: .failed, detail: Self.articlePreparationNotSavedDetail,
                    fraction: nil, cancellable: false
                )
                return
            }
            do {
                try await gate.admit(admission.reservation)
            } catch {
                // Cancelled while queued. The ticket belongs to this request
                // whether or not a newer one has since replaced the composer, so
                // it is closed regardless of the UI generation (the write is
                // guarded by this request's own sequence). Only the shared
                // composer state is generation-gated.
                await self?.recordWorkTicketTransition(
                    kind: .articlePreparation, subjectID: subjectID,
                    requestSequence: requestSequence, state: .cancelled
                )
                guard let self, self.articlePreparationGeneration == generation else { return }
                self.preparation = WiltedMacPreparation(
                    phase: .cancelled, detail: "Preparation cancelled.", fraction: nil, cancellable: false
                )
                return
            }
            defer { gate.release() }
            guard let self else { return }
            guard self.articlePreparationGeneration == generation else {
                await self.recordWorkTicketTransition(
                    kind: .articlePreparation, subjectID: subjectID,
                    requestSequence: requestSequence, state: .cancelled
                )
                return
            }
            // This run owns the slot: the one write that spends its attempt. No
            // work starts without the persisted running acknowledgement.
            let runningTicket = await self.recordRunningPreparation(
                kind: .articlePreparation, subjectID: subjectID, sequence: requestSequence
            )
            // The write suspended: a replacement or cancel may have landed. The
            // running ticket is this sequence's own, so it is closed whatever the
            // composer now shows, and the shared state is left to the newer run.
            guard self.articlePreparationGeneration == generation, !Task.isCancelled else {
                await self.recordWorkTicketTransition(
                    kind: .articlePreparation, subjectID: subjectID,
                    requestSequence: requestSequence, state: .cancelled
                )
                self.showArticlePreparationCancelled(generation: generation)
                return
            }
            guard runningTicket != nil else {
                await self.recordWorkTicketTransition(
                    kind: .articlePreparation, subjectID: subjectID, requestSequence: requestSequence,
                    state: .failed, failureKind: PodcastDownloadFailureKind.retryable.rawValue,
                    lastFailureMessage: Self.articlePreparationNotSavedDetail
                )
                guard self.articlePreparationGeneration == generation else { return }
                self.preparation = WiltedMacPreparation(
                    phase: .failed, detail: Self.articlePreparationNotSavedDetail,
                    fraction: nil, cancellable: false
                )
                return
            }
            if queued {
                self.preparation = WiltedMacPreparation(
                    phase: .preparing, detail: "Validating article URL", fraction: 0, cancellable: true
                )
            }
            let run = await coordinator.start(url: url)
            guard self.articlePreparationGeneration == generation else {
                await run.cancel()
                await self.recordWorkTicketTransition(
                    kind: .articlePreparation, subjectID: subjectID,
                    requestSequence: requestSequence, state: .cancelled
                )
                return
            }
            self.preparationRun = run
            var terminalError: ProducerError?
            for await status in run.statuses {
                guard !Task.isCancelled, self.articlePreparationGeneration == generation else {
                    await run.cancel()
                    await self.recordWorkTicketTransition(
                        kind: .articlePreparation, subjectID: subjectID,
                        requestSequence: requestSequence, state: .cancelled
                    )
                    self.showArticlePreparationCancelled(generation: generation)
                    return
                }
                self.update(status)
                if status.terminal {
                    terminalError = status.terminalResult?.error
                    break
                }
            }
            // Present the moment a terminal status is observed, whenever
            // extraction reached the canonical URL first -- including a
            // cancelled or failed run, so a request that fails after
            // extraction still leaves the resolution on its ticket rather
            // than only recording it on success.
            let resolvedItemID = await coordinator.resolvedItemID(forRun: run.runID)?.rawValue
            switch self.preparation?.phase {
            case .completed:
                await self.refreshLifetimeStatistics()
                await self.recordWorkTicketTransition(
                    kind: .articlePreparation, subjectID: preparedItemID.rawValue,
                    requestSequence: requestSequence, state: .succeeded,
                    resolvedItemID: resolvedItemID
                )
            case .cancelled:
                await self.recordWorkTicketTransition(
                    kind: .articlePreparation, subjectID: preparedItemID.rawValue,
                    requestSequence: requestSequence, state: .cancelled,
                    resolvedItemID: resolvedItemID
                )
            default:
                // The coordinator classifies the failure it reports. One it
                // calls not retryable (an article too long for the audio
                // budget, a paywall, an invalid address) would only fail the
                // same way again, so the ticket records it terminal. A run
                // that ended without a classified error stays `.retryable`:
                // there is no bounded in-process retry upstream of this
                // ticket, so marking it terminal would only hide a retry the
                // reader could otherwise take from the Larder.
                let failureKind: PodcastDownloadFailureKind =
                    terminalError?.retryable == false ? .terminal : .retryable
                await self.recordWorkTicketTransition(
                    kind: .articlePreparation, subjectID: preparedItemID.rawValue,
                    requestSequence: requestSequence, state: .failed,
                    resolvedItemID: resolvedItemID,
                    failureKind: failureKind.rawValue,
                    lastFailureMessage: self.preparation?.detail
                )
            }
            guard self.articlePreparationGeneration == generation else { return }
            // The ready article itself is the Larder row now, so the status row
            // is dismissed rather than left behind a completed run.
            if self.preparation?.phase == .completed {
                self.preparation = nil
                self.articlePreparationURL = nil
            }
            self.preparationRun = nil
            self.refresh()
        }
        return true
#else
        return false
#endif
    }

    /// Leaves the composer at "cancelled" for a run that stopped itself, unless a
    /// newer request has replaced the composer in the meantime.
    func showArticlePreparationCancelled(generation: Int) {
        guard articlePreparationGeneration == generation else { return }
        preparation = WiltedMacPreparation(
            phase: .cancelled, detail: "Preparation cancelled.", fraction: nil, cancellable: false
        )
    }

    func cancelPreparation() {
        guard canCancelPreparation else { return }
        preparation = WiltedMacPreparation(
            phase: .cancelling, detail: "The current work will stop without replacing saved audio.",
            fraction: preparation?.fraction, cancellable: false
        )
        if fixtureMode {
            // The fixture has no worker to answer; move off "Cancelling" on the
            // next turn, after the immediate state has been observable.
            Task { [weak self] in
                await Task.yield()
                guard let self, self.preparation?.phase == .cancelling else { return }
                self.preparation = WiltedMacPreparation(
                    phase: .cancelled, detail: "Preparation cancelled.", fraction: nil, cancellable: false
                )
            }
            return
        }
#if canImport(WiltedProducer)
        // Cancel the task as well as the run. While the article is queued on the
        // admission gate there is no run yet, and cancelling the task is what
        // makes the gate drop its waiter -- otherwise Cancel did nothing until
        // the preparation ahead of it finished.
        preparationTask?.cancel()
        let run = preparationRun
        Task { await run?.cancel() }
#endif
    }

    /// `autoplay` starts the article once its revision is actually loaded.
    /// Callers cannot do this themselves by following the call with a toggle:
    /// the load runs in a task, so the toggle reaches a controller with nothing
    /// loaded, throws, and is reported as an audio route fault.
    func openNowPlaying(for article: WiltedMacArticle, autoplay: Bool = false) {
        guard article.isReady else { return }
        beginArticlePlaybackTransition(article)
#if canImport(WiltedProducer)
        guard let playback else { return }
        if fixtureRevision == nil && fixtureMode { return }
        let fixtureRevision = fixtureRevision
        // Opening an article is a selection: it supersedes any pending
        // command, and only the newest one may start the loaded audio.
        issuePlaybackCommand(.select, pending: autoplay ? WiltedMacPlaybackCopy.starting : nil, target: article.id,
                             failureMessage: "Audio could not be loaded.") { [weak self] command in
            guard let self else { return }
            let itemID = try? ItemID(rawValue: article.id)
            let stored: StoredAudioRevision
            if let fixtureRevision {
                stored = fixtureRevision
            } else {
                guard let store = self.store, let itemID,
                      let ready = try? await store.readyRevision(for: itemID) else { return }
                stored = ready
            }
            try self.ensureCurrentPlaybackCommand(command)
            try await playback.load(stored)
            self.playbackCommands.trace.record(.loadCalled, token: command.token)
            try self.ensureNewestSelection(command)
            if autoplay { try self.startIfCurrent(playback, for: command) }
            self.isPlaying = playback.isPlaying
            self.refreshPlaybackReadout()
            if let itemID {
                self.requestPlaybackPresentation(itemID: itemID, includesCuts: false, traceToken: command.token)
            }
        }
#endif
    }

    func beginArticlePlaybackTransition(_ article: WiltedMacArticle) {
        if isNowPlaying { refreshPlaybackReadout() }
        selectedArticleID = article.id
        cancelSeamMarker()
        currentPodcastEpisodeID = nil
        isPodcastPlayback = false
        isLarderQueuePlayback = false
        isNowPlaying = true
        playbackError = nil
        currentTranscript = nil
        playbackPositionSeconds = 0
        playbackDurationSeconds = 0
    }

    func addEpisodeToUpNext(_ episode: WiltedMacEpisode) {
#if canImport(WiltedProducer)
        guard let playback, let id = try? ItemID(rawValue: episode.id) else { return }
        playbackOperationStatus = "Adding \(episode.title) to Larder…"
        Task { [weak self] in
            guard let self else { return }
            do {
                await self.fixturePodcastInstallTask?.value
                try await playback.addPodcastQueueEpisode(id)
                await self.refreshPodcastQueueState()
                self.playbackOperationStatus = "Added \(episode.title) to Larder."
            } catch { self.playbackOperationStatus = "Larder could not be updated." }
        }
#endif
    }

    /// Feeds' Keep: add an episode to the Larder without touching its audio.
    ///
    /// Keeping is a decision about waiting, not about downloading or
    /// preparing, so the download, prepared cut and transcript are all left
    /// exactly as they were. The Larder then offers the one step the episode's
    /// group says it is waiting for -- Download, then Prepare, then Play.
    func keepEpisode(_ episode: WiltedMacEpisode) {
#if canImport(WiltedProducer)
        decideFeedEpisodes(.keep, episodes: [episode])
#endif
    }

    /// Feeds' Skip: take an episode off the list without deleting anything.
    ///
    /// A listener who never started an episode is passing on it, not finishing
    /// with it, so none of its artifacts change: the download, the prepared
    /// cut and the transcript all stay where they are and only the row leaves
    /// the waiting lists. Reversible exclusion is Task 2.8's bar; this keeps
    /// the records alive until that lands.
    func skipFeedEpisode(_ episode: WiltedMacEpisode, offerUndo: Bool = false) {
#if canImport(WiltedProducer)
        undoableSkip = nil
        decideFeedEpisodes(.skip, episodes: [episode], offerUndo: offerUndo)
#endif
    }

    /// Episodes skipped from Feeds: retired, with every record and every byte
    /// still in place. Feeds renders these with a Restore control, because
    /// reversing the one decision the surface owns belongs there.
    var skippedFeedEpisodes: [WiltedMacEpisode] {
        logicalEpisodeRows(episodes.filter { $0.removalKind == .retired })
            .sorted { $0.releasedAt > $1.releasedAt }
    }

    /// Reverses `skipFeedEpisode`: clears the retirement so the next reload
    /// puts the row back in the Feeds list. Nothing was deleted, so no feed is
    /// consulted and no network is needed. Dismissal reverses through the same
    /// store operation -- see `restoreEpisode(_ dismissal:)`.
    func restoreSkippedFeedEpisode(_ episode: WiltedMacEpisode) {
#if canImport(WiltedProducer)
        decideFeedEpisodes(.restore, episodes: [episode])
#endif
    }

    /// Appends every currently eligible prepared episode in Larder order.
    /// `addPodcastQueueEpisode` only mutates the durable queue; it never
    /// selects or starts an episode, so the current playback is untouched.
    func addAllPreparedEpisodesToLarder() {
#if canImport(WiltedProducer)
        let eligible = preparedEpisodesReadyForLarder
        guard !eligible.isEmpty, let playback else { return }
        // Publish the requested order immediately. The durable controller
        // still owns the final answer and the catch below reconciles a failed
        // write, but holding every row back until a serial batch completes
        // made a multi-episode press look like only its first item queued.
        let requestedIDs = eligible.map(\.id)
        podcastQueueIDs.append(contentsOf: requestedIDs)
        playbackOperationStatus = "Adding \(eligible.count) prepared episodes to Larder…"
        playbackOperationTask = Task { [weak self] in
            guard let self else { return }
            var addedCount = 0
            do {
                await self.fixturePodcastInstallTask?.value
                for episode in eligible {
                    guard let id = try? ItemID(rawValue: episode.id) else { continue }
                    try await playback.addPodcastQueueEpisode(id)
                    addedCount += 1
                }
                await self.refreshPodcastQueueState()
                self.playbackOperationStatus = "Added \(addedCount) prepared episode\(addedCount == 1 ? "" : "s") to Larder."
            } catch {
                await self.refreshPodcastQueueState()
                self.playbackOperationStatus = addedCount == 0
                    ? "Larder could not be updated."
                    : "Added \(addedCount) prepared episode\(addedCount == 1 ? "" : "s") to Larder."
            }
        }
#endif
    }

    func openLarder() {
        selectedNavigation = .larder
    }

    func playEpisode(_ episode: WiltedMacEpisode) {
#if canImport(WiltedProducer)
        performPlaybackStart(for: episode, isLarderIntent: false)
#endif
    }

    func playLarderEpisode(_ episode: WiltedMacEpisode) {
#if canImport(WiltedProducer)
        performPlaybackStart(for: episode, isLarderIntent: true)
#endif
    }

#if canImport(WiltedProducer)
    private func performPlaybackStart(for displayEpisode: WiltedMacEpisode, isLarderIntent: Bool) {
        if isCloudLarderEpisode(displayEpisode.id) {
            guard canPlayEpisode(displayEpisode) else {
                playbackError = WiltedMacPlaybackCopy.notReady
                return
            }
            startCloudPlayback(displayEpisode, isLarderIntent: isLarderIntent)
            return
        }
        guard let episode = backingEpisode(for: displayEpisode) else {
            playbackError = "This episode's saved audio is unavailable."
            return
        }
        guard let playback, let id = try? ItemID(rawValue: episode.id) else { return }
        let opening = "Opening \(episode.title)…"
        playbackOperationStatus = opening
        // A speed picked from the click on, even while this command waits
        // behind older ones, outranks the episode's saved speed (PB-7).
        let rateBaseline = playback.listenerRateSerial
        // A selection supersedes any pending command, auto-advance included.
        // The queue move lands without autoplay; only the newest command may
        // then start it, so a Pause issued meanwhile wins.
        issuePlaybackCommand(.select, pending: opening, target: episode.id,
                             failureMessage: WiltedMacPlaybackCopy.missing) { [weak self] command in
            guard let self else { return }
            defer { if self.playbackOperationStatus == opening { self.playbackOperationStatus = nil } }
            do {
                await self.fixturePodcastInstallTask?.value
                Self.playbackLog.notice("playEpisode started: \(self.episodeLogContext(episode.id), privacy: .public)")
                // The outgoing episode is still current here; the forced
                // publish below is the one that names the new episode.
                self.refreshPlaybackReadout(shouldPublishNowPlaying: false)
                // No phone read here: the Larder sync's round imports newer positions.
                // Before the queue moves, any newer command cancels this one
                // outright; once it has moved, only a newer selection does.
                try self.ensureCurrentPlaybackCommand(command)

                let isQueued = self.podcastQueueIDs.contains(episode.id)
                if isLarderIntent && isQueued {
                    if self.larderSort != .custom {
                        let snapshot = self.podcastQueueIDs
                        let displayed = self.sortedLarderEpisodeIDs(snapshot, by: self.larderSort)
                        if displayed != snapshot {
                            self.podcastQueueIDs = displayed
                            _ = try await self.writeLarderOrder(
                                expected: snapshot, ordered: displayed, playback: playback)
                        }
                    }
                    let queueState = try? await self.store?.podcastQueueState()
                    let outgoingCurrentID = queueState?.currentEpisodeID
                        ?? self.currentPodcastEpisodeID.flatMap { try? ItemID(rawValue: $0) }
                    if let outgoingCurrentID, playback.itemID == outgoingCurrentID, playback.revisionID != nil {
                        // A queued lane write lands first, so the two never overlap.
                        await self.joinPlaybackCheckpoints()
                        try await playback.checkpoint()
                        self.playbackCommands.trace.record(.outgoingCheckpointCalled, token: command.token)
                    }
                    try self.ensureCurrentPlaybackCommand(command)
                    try await playback.selectPodcastQueueEpisode(id, autoplay: false, listenerRateSince: rateBaseline)
                    self.playbackCommands.trace.record(.loadCalled, token: command.token)
                    try self.ensureNewestSelection(command)
                    // The selected row loaded, so the session now belongs to
                    // the durable queue it was selected from. A load failure
                    // throws past this line and leaves the outgoing session's
                    // mode alone.
                    self.isLarderQueuePlayback = true
                } else {
                    try self.ensureCurrentPlaybackCommand(command)
                    // The controller asks at its own start point, after the
                    // load's last await, so a Pause issued meanwhile wins.
                    try await playback.playPodcastQueueEpisodeNow(
                        id, listenerRateSince: rateBaseline, startsIf: { self.isCurrentPlaybackCommand(command) })
                    self.playbackCommands.trace.record(.loadCalled, token: command.token)
                    try self.ensureNewestSelection(command)
                    // A generic Play keeps the Larder-wide continuation
                    // contract, and it ends any queue-origin mode the
                    // previous session had.
                    self.isLarderQueuePlayback = false
                }
                // Only the newest command starts audio: a Pause or seek issued
                // meanwhile keeps the selection but not the start.
                try self.startIfCurrent(playback, for: command)
                self.isPlaying = playback.isPlaying

                Self.playbackLog.notice(
                    "playEpisode returned: \(self.episodeLogContext(episode.id), privacy: .public) isPlaying=\(playback.liveIsPlaying, privacy: .public) time=\(playback.livePositionSeconds, privacy: .public) rate=\(playback.playbackRate, privacy: .public)"
                )
                self.selectedArticleID = nil
                self.currentPodcastEpisodeID = episode.id
                self.isPodcastPlayback = true
                self.isNowPlaying = true
                self.currentTranscript = .unavailable
                self.refreshPlaybackReadout(shouldPublishNowPlaying: false)
                self.publishNowPlaying(force: true)
                self.requestPlaybackPresentation(itemID: id, includesCuts: true,
                                                 refreshQueue: true, traceToken: command.token)
                if self.isCurrentPlaybackCommand(command) { self.playbackError = nil }
            } catch PlaybackControllerError.mediaDeletionInProgress {
                // The selection made no queue move and the backend never opened the file.
                return
            } catch {
                if !(error is WiltedMacPlaybackSuperseded) { await self.refreshPodcastQueueState() }
                Self.playbackLog.error(
                    "playEpisode failed: \(self.episodeLogContext(episode.id), privacy: .public) error=\(String(describing: error), privacy: .public)"
                )
                throw error
            }
        }
    }
#endif

    func removeEpisodeFromUpNext(_ episodeID: String) {
#if canImport(WiltedProducer)
        if isCloudLarderEpisode(episodeID) {
            removeCloudLarderEpisode(episodeID)
            return
        }
        if let episode = episodes.first(where: { $0.id == episodeID }), !episode.isAudiobook {
            finishEpisodes([episode])
            return
        }
        guard !isClosingTemporaryState,
              let playback, let id = try? ItemID(rawValue: episodeID) else { return }
        playbackOperationStatus = "Updating Larder…"
        let token = UUID()
        let predecessors = Array(subscriptionWriteTasks.values)
        let task = Task { @MainActor [weak self] in
            defer { self?.subscriptionWriteTasks[token] = nil }
            guard let self else { return }
            // Queue removal is durable, so it serializes behind every writer
            // already entered in the finite ledger before touching playback.
            for predecessor in predecessors { await predecessor.value }
            guard !self.isClosingTemporaryState, !Task.isCancelled else { return }
            do {
                try await playback.removePodcastQueueEpisode(id)
                guard !self.isClosingTemporaryState, !Task.isCancelled else { return }
                await self.refreshPodcastQueueState()
                guard !self.isClosingTemporaryState, !Task.isCancelled else { return }
                self.playbackOperationStatus = nil
            } catch {
                guard !self.isClosingTemporaryState, !Task.isCancelled else { return }
                self.playbackOperationStatus = "Could not update Larder."
            }
        }
        // Register before the task reaches its first await so close and tests
        // drain this exact durable writer rather than an unrelated playback task.
        subscriptionWriteTasks[token] = task
#endif
    }

    /// The exact set the Available bulk action acts on, so its button's count
    /// and the rows it changes are one answer. Never the search's subset: a
    /// group action covers the group, and the view disables it while a search
    /// is active rather than silently acting on the rows that remain. Rows
    /// already queued or downloading are excluded, so the count is work the
    /// press will start.
    var larderDownloadableEpisodes: [WiltedMacEpisode] {
        larderUnfilteredEpisodes(in: .available).filter {
            !$0.downloadState.isInFlight && !hasActiveCloudPreparation($0.id) && !$0.preparationState.isRunning
        }
    }

    /// Available rows whose downloads have been admitted and are still running.
    var larderDownloadsInFlight: [WiltedMacEpisode] {
        larderUnfilteredEpisodes(in: .available).filter { $0.downloadState.isInFlight }
    }

    /// Downloaded rows the bulk override can start now. This includes ordinary
    /// not-started rows and rows deferred for off-peak, but excludes a genuine
    /// running preparation so the action cannot duplicate work.
    var larderPreparableEpisodes: [WiltedMacEpisode] {
        larderUnfilteredEpisodes(in: .downloaded).filter {
            !hasActiveCloudPreparation($0.id) && (isDeferredForOffPeak($0.id) || Self.isEligibleForPreparation($0))
        }
    }

}

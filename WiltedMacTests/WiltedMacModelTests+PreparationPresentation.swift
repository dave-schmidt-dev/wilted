import CryptoKit
import Foundation
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

extension WiltedMacModelTests {
    // MARK: Preparation presentation

    func testPreparationLabelsSpeakToTheListenerNotTheWorker() {
        let cases: [(String, String)] = [
            ("transcript.published.fetch", "Fetching the published transcript…"),
            ("transcript.stt.start", "Transcribing the audio…"),
            ("transcript.glossary.progress", "Correcting names from the show notes…"),
            ("transcript.glossary.complete", "Correcting names from the show notes…"),
            ("ads.detect.complete", "Finding advertisements…"),
            ("ads.label.start", "Finding advertisements…"),
            ("ads.label.complete", "Finding advertisements…"),
            ("ads.label.wait", "Waiting to retry the ad check"),
            ("ads.label.stop", "Ad check stopped"),
            ("ads.not-sent", "Ad check skipped"),
            ("ads.skipped", "Ad check skipped"),
            ("ads.uncertain", "Some ads may remain"),
            ("ads.cut.refused", "Some ads may remain"),
            ("ads.cut.empty", "Keeping the original audio"),
            ("audio.publish", "Storing the prepared audio…"),
            ("pipeline.complete", "Prepared."),
        ]
        for (stage, expected) in cases {
            XCTAssertEqual(
                WiltedMacModel.preparationLabel(for: PodcastPreparationProgress(stage: stage)),
                expected, "stage \(stage)"
            )
        }
        // An unrecognised stage still says something rather than going blank.
        XCTAssertEqual(
            WiltedMacModel.preparationLabel(for: PodcastPreparationProgress(stage: "something.new")),
            "Preparing…"
        )
    }

    /// Only a successful terminal journal for the ready revision proves that
    /// an episode is prepared; transcript timing is descriptive, not proof.
    func testPreparationStateComesFromWhatTheLibraryCanProve() throws {
        let itemID = try ItemID(rawValue: "item-" + String(repeating: "7", count: 64))
        let revisionID = try RevisionID(rawValue: "rev-" + String(repeating: "7", count: 64))
        let when = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        func transcript(_ timing: TranscriptTiming, _ availability: TranscriptAvailability = .available) throws -> Transcript {
            try Transcript(
                itemID: itemID, revisionID: revisionID, availability: availability,
                text: availability == .available ? "Words." : nil, timing: timing,
                cues: timing == .none ? nil : [try TranscriptCue(startSeconds: 0, endSeconds: 1, text: "Words.")],
                updatedAt: when
            )
        }

        XCTAssertEqual(WiltedMacModel.preparationState(outcome: nil, run: nil, readyRevisionID: revisionID,
                                                       transcript: nil), .notPrepared)
        XCTAssertEqual(WiltedMacModel.preparationState(outcome: nil, run: nil, readyRevisionID: revisionID,
                                                       transcript: try transcript(.published)), .notPrepared)
        XCTAssertEqual(WiltedMacModel.preparationState(outcome: nil, run: nil, readyRevisionID: revisionID,
                                                       transcript: try transcript(.aligned)), .notPrepared)
        XCTAssertEqual(WiltedMacModel.preparationState(outcome: nil, run: nil, readyRevisionID: revisionID,
                                                       transcript: try transcript(.none)), .notPrepared)

        let failed = PreparationRunSummary(
            requestID: "podcast-prepare|" + itemID.rawValue, itemID: itemID, startedAt: when, updatedAt: when,
            stage: .failed, detail: "Wilted could not start the preparation pipeline.",
            fraction: nil, isTerminal: true, outcome: .failed, failure: nil
        )
        // The row says only that it failed; the reason and the log are on Prep.
        XCTAssertEqual(WiltedMacModel.preparationState(outcome: nil, run: failed, readyRevisionID: revisionID,
                                                       transcript: nil),
                       .failed(WiltedMacModel.preparationFailedLabel))
        XCTAssertEqual(WiltedMacModel.preparationState(outcome: nil, run: failed, readyRevisionID: revisionID,
                                                       transcript: try transcript(.aligned)),
                       .failed(WiltedMacModel.preparationFailedLabel))

        let running = PreparationRunSummary(
            requestID: failed.requestID, itemID: itemID, startedAt: when, updatedAt: when,
            stage: .extracting, detail: "Transcribing", fraction: nil, isTerminal: false,
            outcome: nil, failure: nil
        )
        XCTAssertEqual(WiltedMacModel.preparationState(outcome: nil, run: running, readyRevisionID: revisionID,
                                                       transcript: try transcript(.aligned)),
                       .preparing(stage: "Preparing…"))

        // A proven outcome is not demoted by a later run's own failure -- a
        // re-preparation that changed nothing must not un-prepare the episode.
        let outcome = PodcastPreparationOutcome(episodeID: itemID, revisionID: revisionID, policyDigest: "d",
                                                pipelineFingerprint: "f", semanticVersion: "v", producedAt: when)
        XCTAssertEqual(
            WiltedMacModel.preparationState(outcome: outcome, run: failed, readyRevisionID: revisionID,
                                            transcript: try transcript(.aligned)),
            .prepared(summary: "Ready · Ad check skipped · transcript from audio")
        )
        XCTAssertEqual(
            WiltedMacModel.preparationState(outcome: outcome, run: failed, readyRevisionID: revisionID,
                                            transcript: try transcript(.published)),
            .prepared(summary: "Ready · Ad check skipped · transcript from the feed")
        )
        XCTAssertEqual(
            WiltedMacModel.preparationState(outcome: outcome, run: failed, readyRevisionID: revisionID,
                                            transcript: try transcript(.none)),
            .prepared(summary: "Ready · Ad check skipped · untimed transcript")
        )
        XCTAssertEqual(
            WiltedMacModel.preparationState(outcome: outcome, run: failed, readyRevisionID: revisionID,
                                            transcript: try transcript(.none, .absent)),
            .prepared(summary: "Ready · Ad check skipped · transcript unavailable")
        )
        // A legacy-invalidated outcome is not proof, even for the ready revision.
        let invalidated = PodcastPreparationOutcome(episodeID: itemID, revisionID: revisionID, policyDigest: "d",
                                                    pipelineFingerprint: "f", semanticVersion: "v", producedAt: when,
                                                    eligibility: .invalid)
        XCTAssertEqual(
            WiltedMacModel.preparationState(outcome: invalidated, run: nil, readyRevisionID: revisionID,
                                            transcript: try transcript(.aligned)),
            .notPrepared
        )
    }

    func testEpisodePreparationStateLarderLabelsShowOnlyProvenCompletedSummary() {
        XCTAssertNil(WiltedMacEpisodePreparationState.notPrepared.larderLabel)

        let summary = "Ready · Ads removed · 5 ads (7:22) · transcript from audio"
        let prepared = WiltedMacEpisodePreparationState.prepared(summary: summary)
        XCTAssertEqual(prepared.label, summary)
        XCTAssertEqual(prepared.larderLabel, summary)

        let preparing = WiltedMacEpisodePreparationState.preparing(stage: "Preparing…")
        XCTAssertEqual(preparing.label, "Preparing…")
        XCTAssertEqual(preparing.larderLabel, "Preparing…")

        let failed = WiltedMacEpisodePreparationState.failed(WiltedMacModel.preparationFailedLabel)
        XCTAssertEqual(failed.label, WiltedMacModel.preparationFailedLabel)
        XCTAssertEqual(failed.larderLabel, WiltedMacModel.preparationFailedLabel)
    }

    func testEpisodeLifecyclePresentationCoversPrecedenceAndAvailableDetails() {
        let cases: [(
            download: WiltedMacEpisodeDownloadState,
            preparation: WiltedMacEpisodePreparationState,
            expected: String,
            failure: Bool
        )] = [
            (.notDownloaded, .prepared(summary: "Ready \u{00B7} Ad check skipped \u{00B7} transcript from audio"), "Not downloaded", false),
            (.queued, .failed("old failure"), "Download queued", false),
            (.downloading(received: 2, expected: 10), .prepared(summary: "Ready"), "Downloading 20%", false),
            (.downloading(received: 1, expected: nil), .notPrepared, "Downloading 1 byte", false),
            (.downloading(received: 0, expected: nil), .notPrepared, "Downloading", false),
            (.failed, .prepared(summary: "Ready"), "Download failed", true),
            (.cancelled, .preparing(stage: "Finding advertisements\u{2026}"), "Download cancelled", false),
            (.completed, .notPrepared, "Downloaded \u{00B7} Ready to prepare", false),
            (.completed, .preparing(stage: "Queued"), "Preparing \u{00B7} Queued", false),
            (.completed, .preparing(stage: "Preparing\u{2026}"), "Preparing", false),
            (.completed, .prepared(summary: "Ready \u{00B7} Ads removed \u{00B7} 5 ads \u{00B7} transcript from audio"),
             "Prepared \u{00B7} Ads removed \u{00B7} 5 ads \u{00B7} transcript from audio", false),
            (.completed, .failed("Preparation failed. See Prep."), "Preparation failed \u{00B7} See Prep.", true),
        ]

        for value in cases {
            let presentation = WiltedMacEpisodeLifecyclePresentation(
                downloadState: value.download,
                preparationState: value.preparation
            )
            XCTAssertEqual(presentation.label, value.expected)
            XCTAssertEqual(presentation.isFailure, value.failure)
        }
    }

    func testArticlePlaybackStateLoadsFromStore() async throws {
        let directory = temporaryDirectory("article-playback-state")

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let articleURL = try XCTUnwrap(URL(string: "https://example.test/article-progress"))
        let itemID = try ItemID.derive(from: articleURL)
        let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        let article = try Article(
            itemID: itemID, canonicalURL: articleURL, title: "Partly heard",
            source: "Example", createdAt: created
        )
        let audioURL = directory.appendingPathComponent("article.m4a")
        let assembled = try AudioAssembler().assemble(
            pcm: (0..<(44_100 * 2)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / 44_100)) },
            itemID: itemID, destinationURL: audioURL
        )
        let playback = try PlaybackState(
            itemID: itemID, revisionID: assembled.revision.revisionID,
            sessionID: "article-progress", sequence: 1, positionSeconds: 0.75,
            durationSeconds: assembled.revision.durationSeconds, completed: false,
            intent: .progress, deviceID: "test-device", updatedAt: created
        )
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(article: article)
                try await store.save(revision: assembled.revision, mediaURL: audioURL)
                try await store.save(playback: playback)
                return store
            }, preferences: WiltedMacTestPreferences.ephemeral()
        )

        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()

        let loaded = try XCTUnwrap(model.articles.first)
        XCTAssertEqual(loaded.playbackSeconds, 0.75)
        XCTAssertFalse(loaded.isPlayed)
        XCTAssertEqual(try XCTUnwrap(loaded.durationSeconds, "the loaded article did not carry a duration"),
                       try XCTUnwrap(assembled.revision.durationSeconds, "the assembled revision did not carry a duration"), accuracy: 0.001,
                       "the saved position and the assembled audio's duration both survive the store load")
    }

    func testSwitchingPlaybackItemsRetainsOutgoingProgress() async throws {
        let directory = temporaryDirectory("switch-playback-progress")

        let model = WiltedMacModel(
            arguments: ["--wilted-ui-fixture-ready"], stateDirectoryOverride: directory,
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        let first = try XCTUnwrap(model.articles.first)
        let second = WiltedMacArticle(
            id: "second-article", title: "Second", source: "Example",
            url: URL(string: "https://example.test/second")!, isReady: true,
            durationSeconds: 120
        )
        model.installArticleForTesting(second)
        model.openNowPlaying(for: first)
        await model.waitForPlaybackOperationForTesting()
        model.scrub(to: 60)
        XCTAssertEqual(model.playbackPositionSeconds, 60, "the slider answers before the seek runs")
        await model.waitForPlaybackOperationForTesting()
        XCTAssertEqual(model.playback?.livePositionSeconds, 60, "the seek moved the audio before selection")
        await model.joinPlaybackCheckpoints()
        let playback = try XCTUnwrap(model.playback)
        let itemID = try XCTUnwrap(playback.itemID)
        let revisionID = try XCTUnwrap(playback.revisionID)
        let saved = try await model.store?.playbackState(for: itemID, revisionID: revisionID)
        XCTAssertEqual(saved?.positionSeconds, 60, "the outgoing position reached the durable lane")

        model.openNowPlaying(for: second)
        await model.waitForPlaybackOperationForTesting()

        // The outgoing article keeps its completed seek; the destination
        // does not inherit the optimistic slider position.
        XCTAssertEqual(model.articles.first(where: { $0.id == first.id })?.playbackSeconds, 60)
        XCTAssertEqual(model.articles.first(where: { $0.id == second.id })?.playbackSeconds, 0)
    }

    func testFailedArticleSwitchDoesNotCopyOutgoingProgressIntoDestination() async throws {
        let directory = temporaryDirectory("failed-switch-playback-progress")

        let model = WiltedMacModel(
            arguments: ["--wilted-ui-fixture-ready"], stateDirectoryOverride: directory,
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        let first = try XCTUnwrap(model.articles.first)
        let second = WiltedMacArticle(
            id: "failed-destination", title: "Failed destination", source: "Example",
            url: URL(string: "https://example.test/failed-destination")!, isReady: true,
            durationSeconds: 120
        )
        model.installArticleForTesting(second)
        model.openNowPlaying(for: first)
        await model.waitForPlaybackOperationForTesting()
        model.scrub(to: 60)
        await model.waitForPlaybackOperationForTesting()
        model.refreshPlaybackReadout()
        XCTAssertEqual(model.playbackPositionSeconds, 60, "the seek landed before the selection changes")
        // Selection changes before an asynchronous load completes. Leaving
        // the controller on the first item models the failure boundary.
        model.beginArticlePlaybackTransitionForTesting(second)
        model.refreshPlaybackReadout()

        XCTAssertEqual(model.articles.first(where: { $0.id == first.id })?.playbackSeconds, 60)
        XCTAssertEqual(model.articles.first(where: { $0.id == second.id })?.playbackSeconds, 0)
    }

    func testUnavailableTranscriptRetainsTheAdCheckResult() throws {
        let itemID = try ItemID(rawValue: "item-" + String(repeating: "9", count: 64))
        let revisionID = try RevisionID(rawValue: "rev-" + String(repeating: "9", count: 64))
        let when = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        let run = PreparationRunSummary(
            requestID: WiltedMacModel.podcastRequestPrefix + itemID.rawValue,
            itemID: itemID, startedAt: when, updatedAt: when, stage: .completed,
            detail: "Prepared · no ads found · transcript not synced", fraction: nil,
            isTerminal: true, outcome: .succeeded, failure: nil,
            entries: [PreparationJournalEntry(
                id: "terminal", itemID: itemID,
                requestID: WiltedMacModel.podcastRequestPrefix + itemID.rawValue,
                status: try PreparationStatus(
                    stage: .completed, detail: "Prepared · no ads found · transcript not synced",
                    cancellable: false,
                    terminalResult: PreparationTerminalResult(outcome: .succeeded, revisionID: revisionID),
                    emittedAt: when
                )
            )]
        )
        let outcome = PodcastPreparationOutcome(episodeID: itemID, revisionID: revisionID, policyDigest: "d",
                                                pipelineFingerprint: "f", semanticVersion: "v", producedAt: when)
        let state = WiltedMacModel.preparationState(outcome: outcome, run: run, readyRevisionID: revisionID,
                                                    transcript: nil)
        XCTAssertEqual(state, .prepared(summary: "Ready · Ad check skipped · transcript unavailable"))
        XCTAssertEqual(
            WiltedMacEpisodeLifecyclePresentation(downloadState: .completed, preparationState: state).label,
            "Prepared · Ad check skipped · transcript unavailable"
        )
    }

    func testEpisodePlaybackIndicatorsKeepCurrentPlaybackOutOfUpNext() throws {
        let model = WiltedMacModel(
            arguments: ["--wilted-ui-fixture-ready", "--wilted-ui-fixture-podcasts"],
            stateDirectoryOverride: wiltedTemporaryDirectory("fixture"),
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        let current = try XCTUnwrap(model.episodes.first)
        let queuedID = "queued-episode"

        model.installPlaybackStateForTesting(
            episode: current,
            isPlaying: true,
            position: 1,
            duration: 10,
            queue: [current.id, queuedID]
        )
        XCTAssertEqual(model.episodePlaybackIndicators(for: current.id), ["Playing"])
        XCTAssertEqual(model.episodePlaybackIndicators(for: queuedID), ["In Larder"])

        model.installPlaybackStateForTesting(
            episode: current,
            isPlaying: false,
            position: 1,
            duration: 10,
            queue: [current.id, queuedID]
        )
        XCTAssertEqual(model.episodePlaybackIndicators(for: current.id), ["Now Playing"])
        XCTAssertFalse(model.episodePlaybackIndicators(for: current.id).contains("In Larder"))
    }

    func testPreparedLifecycleSeparatesStatusFromExplicitOutcomes() {
        let presentation = WiltedMacEpisodeLifecyclePresentation(
            downloadState: .completed,
            preparationState: .prepared(summary: "Ready · Ads removed · 3 ads · transcript from audio")
        )

        XCTAssertEqual(presentation.primaryLabel, "Prepared")
        XCTAssertEqual(presentation.detailLabel, "Ads removed · 3 ads · transcript from audio")
        XCTAssertEqual(presentation.label, "Prepared · Ads removed · 3 ads · transcript from audio")
    }

    func testCloudKeepRowPresentationActiveWorkQuitNoteAndBulkSkip() throws {
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("cloud-row-presentation"),
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        let larder = WiltedMacLarderView(model: model, paneMode: .side)
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        for stage in WiltedCloudPrepareStageText.allRowStages {
            let presentation = WiltedMacEpisodeLifecyclePresentation(
                downloadState: .notDownloaded, preparationState: .preparing(stage: stage)
            )
            XCTAssertEqual(presentation.label, stage, "no Preparing prefix for \(stage)")
            XCTAssertFalse(presentation.isFailure)

            let row = WiltedMacEpisode(
                id: "ep-\(stage)", title: "Episode", feedTitle: "Show", summary: "", artworkURL: nil,
                releasedAt: baseDate, durationSeconds: 600, playbackSeconds: 0,
                downloadState: .notDownloaded, preparationState: .preparing(stage: stage)
            )
            XCTAssertTrue(larder.isActiveEpisode(row), stage)
            XCTAssertEqual(larder.activeStatusLabel(for: row), stage)
            if WiltedCloudPrepareStageText.workingOnGoogleStages.contains(stage) {
                XCTAssertEqual(larder.cloudQuitNote(for: row), "You can quit Wilted", stage)
            } else {
                XCTAssertNil(larder.cloudQuitNote(for: row), "no quit note for \(stage)")
            }
        }

        let failureText = WiltedCloudPrepareFailureText.text(for: "transcription_failed")
        let failedPresentation = WiltedMacEpisodeLifecyclePresentation(
            downloadState: .notDownloaded, preparationState: .failed(failureText)
        )
        XCTAssertEqual(failedPresentation.label, failureText)
        XCTAssertTrue(failedPresentation.isFailure)

        let running = WiltedMacEpisode(
            id: "cloud-active", title: "Active Cloud", feedTitle: "Show A", summary: "", artworkURL: nil,
            releasedAt: baseDate, durationSeconds: 900, playbackSeconds: 0,
            downloadState: .notDownloaded, preparationState: .preparing(stage: WiltedCloudPrepareStageText.findingAds)
        )
        let idle = WiltedMacEpisode(
            id: "cloud-idle", title: "Idle Kept", feedTitle: "Show A", summary: "", artworkURL: nil,
            releasedAt: baseDate, durationSeconds: 900, playbackSeconds: 0,
            downloadState: .notDownloaded, preparationState: .notPrepared
        )
        for ep in [running, idle] {
            model.installEpisodeForTesting(ep)
            model.seedPodcastQueueMembershipForTesting(ep)
        }
        model.cloudPreparationOpenRequestIDs[running.id] = UUID().uuidString.lowercased()

        // Bulk actions skip an episode Google is already preparing.
        XCTAssertEqual(model.larderDownloadableEpisodes.map(\.id), [idle.id])
        XCTAssertTrue(model.larderPreparableEpisodes.isEmpty)

        // Kept and idle under Google Cloud with auto-prepare on shows Prepare; On this Mac does not.
        XCTAssertFalse(larder.showsCloudPrepareButton(for: idle))
        model.automationSettings = model.automationSettings.settingTranscriptionModel(.cloud)
        XCTAssertTrue(larder.showsCloudPrepareButton(for: idle))
        model.automationSettings = WiltedAutomationSettings(
            refreshPolicy: .manual, downloadPolicy: .manual, processingPolicy: .manual,
            transcriptPolicy: .bestAvailable, transcriptionModel: .cloud, removeAds: false
        )
        XCTAssertFalse(larder.showsCloudPrepareButton(for: idle))

        // Active work carries the Google row in every grouping and sort.
        for grouping in WiltedMacLarderGrouping.allCases {
            model.larderGrouping = grouping
            for sort in [WiltedMacLarderSort.custom, .length, .age, .alphabetical] {
                let displayed = WiltedMacEpisodePresentationSections.displaySections(
                    model.larderSections(), grouping: grouping, sort: sort
                )
                let active = try XCTUnwrap(displayed.first { $0.id == "active-work" }, "\(grouping)/\(sort)")
                XCTAssertTrue(active.items.contains { $0.id == running.id }, "\(grouping)/\(sort)")
            }
        }
    }

    func testPlaybackAndLarderActionsRequireCompletedPreparation() {
        let model = WiltedMacModel(
            arguments: ["--wilted-ui-fixture-ready"],
            stateDirectoryOverride: wiltedTemporaryDirectory("fixture"),
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        let base = WiltedMacEpisode(
            id: "episode-state-contract", title: "State contract", feedTitle: "Fixtures",
            summary: "Fixture", artworkURL: nil, releasedAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: 600, playbackSeconds: 0, downloadState: .completed,
            preparationState: .notPrepared
        )

        XCTAssertFalse(model.canPlayEpisode(base))
        XCTAssertFalse(model.canAddEpisodeToLarder(base))
        XCTAssertTrue(WiltedMacModel.isEligibleForPreparation(base))

        var preparing = base
        preparing.preparationState = .preparing(stage: "Transcribing")
        XCTAssertFalse(model.canPlayEpisode(preparing))
        XCTAssertFalse(model.canAddEpisodeToLarder(preparing))
        XCTAssertFalse(WiltedMacModel.isEligibleForPreparation(preparing))

        var prepared = base
        prepared.preparationState = .prepared(summary: "Ready · Ad check skipped · transcript from audio")
        XCTAssertTrue(model.canPlayEpisode(prepared))
        XCTAssertTrue(model.canAddEpisodeToLarder(prepared))
        XCTAssertFalse(WiltedMacModel.isEligibleForPreparation(prepared))
    }

    func testLarderUpcomingKeepsEveryDurableEntryAroundThePlayingOne() {
        let model = WiltedMacModel(
            arguments: ["--wilted-ui-fixture-ready"],
            stateDirectoryOverride: wiltedTemporaryDirectory("fixture"),
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        func entry(_ id: String, at published: TimeInterval) -> WiltedMacEpisode {
            WiltedMacEpisode(
                id: id, title: id, feedTitle: "Fixtures", summary: "Fixture",
                artworkURL: nil, releasedAt: Date(timeIntervalSince1970: published), durationSeconds: 600,
                playbackSeconds: 0, downloadState: .completed,
                preparationState: .prepared(summary: "Ready · Ad check skipped · transcript from audio")
            )
        }
        let current = entry("larder-current", at: 1_700_000_000)
        let earlier = entry("larder-earlier", at: 1_699_000_000)
        let next = entry("larder-next", at: 1_701_000_000)
        let later = entry("larder-later", at: 1_702_000_000)
        for value in [earlier, next, later] { model.installEpisodeForTesting(value) }
        model.installPlaybackStateForTesting(
            episode: current, isPlaying: true, position: 12, duration: 600,
            queue: [earlier.id, current.id, next.id, later.id]
        )

        XCTAssertEqual(model.larderUpcomingEpisodeIDs, [earlier.id, next.id, later.id],
                       "the active podcast is represented by Now Playing, while entries on either side remain waiting")
        XCTAssertEqual(model.larderDisplayEpisodeIDs, [earlier.id, current.id, next.id, later.id],
                       "the sort projection keeps the entries around the playing one too")
        XCTAssertEqual(model.episodePlaybackIndicators(for: current.id), ["Playing"])
        XCTAssertEqual(model.episodePlaybackIndicators(for: next.id), ["In Larder"])
    }

}

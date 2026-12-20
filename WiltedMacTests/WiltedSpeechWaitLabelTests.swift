import Foundation
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

@MainActor
final class WiltedSpeechWaitLabelTests: XCTestCase {
    func testSpeechWaitRowLabelHasNoPreparingPrefixAndSurvivesLogWarningThenResumesTranscribing() async throws {
        let runner = HeldSpeechWaitRunner()
        let directory = wiltedTemporaryDirectory("speech-wait-label")
        let feedURL = try XCTUnwrap(URL(string: "https://example.test/speech-wait.xml"))
        let enclosureURL = try XCTUnwrap(URL(string: "https://example.test/speech-wait.mp3"))
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let itemID = try ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: "speech-wait", enclosureURL: enclosureURL)
        let time = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory, storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(feed: PodcastFeed(
                    itemID: feedID, canonicalURL: feedURL, title: "Speech wait", createdAt: time))
                try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: time))
                try await WiltedMacModelTests.addDownloadedUnpreparedEpisode(
                    itemID, guid: "speech-wait", feedID: feedID, feedURL: feedURL, enclosureURL: enclosureURL,
                    publishedAt: time.date, directory: directory, store: store, created: time)
                try await store.addPodcastQueueEpisode(itemID)
                return store
            },
            podcastPipelineRunnerFactory: { runner }, preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        model.setAutomationSettings(WiltedAutomationSettings(
            refreshPolicy: .manual, downloadPolicy: .manual, processingPolicy: .immediate,
            transcriptPolicy: .noLocalSTT, removeAds: false))
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        XCTAssertEqual(model.startupState, .ready)
        let larder = WiltedMacLarderView(model: model, paneMode: .side)
        let policy = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .noLocalSTT, removeAds: false, evenOutVoiceLoudness: true)
        func episode() throws -> WiltedMacEpisode {
            try XCTUnwrap(model.episodes.first { $0.id == itemID.rawValue })
        }
        func label() throws -> String { larder.activeStatusLabel(for: try episode()) }
        func runningNarrative() throws -> String? {
            try XCTUnwrap(model.processorRuns.first { $0.itemID == itemID.rawValue && $0.outcome == .running })
                .narrative
        }

        XCTAssertTrue(model.prepareEpisode(try episode(), policySnapshot: policy))
        try await waitFor("first worker entered") { await runner.count == 1 }
        try await waitFor("attempt acknowledged") { model.preparationPublicationRequests[itemID.rawValue]?.attempt != nil }
        let attempt = try XCTUnwrap(model.preparationPublicationRequests[itemID.rawValue]?.attempt)
        let emitted = Date().addingTimeInterval(1)
        func show(_ stage: String, detail: String = "", offset: TimeInterval) {
            model.showPreparationStatus(
                PodcastPreparationProgress(stage: stage, detail: detail),
                at: emitted.addingTimeInterval(offset), for: itemID.rawValue, attempt: attempt)
        }

        show("transcript.stt.start", detail: "speech-wait.mp3 · cohere-transcribe-2.0-q4", offset: 0)
        XCTAssertEqual(try label(), "Preparing · Transcribing the audio…")

        show("speech.wait", detail: "Waiting · Speech service not responding", offset: 1)
        XCTAssertEqual(try label(), "Waiting · Speech service not responding")
        XCTAssertFalse(try label().hasPrefix("Preparing · "))
        let waitingUpdatedAt = try XCTUnwrap(
            model.processorRuns.first { $0.itemID == itemID.rawValue && $0.outcome == .running }
        ).updatedAt

        show("log.warning.1", detail: "Speech service probe failed", offset: 2)
        XCTAssertEqual(try label(), "Waiting · Speech service not responding",
                       "a log line must not replace the waiting label")
        XCTAssertEqual(try runningNarrative(), "Waiting · Speech service not responding")
        XCTAssertEqual(model.processorRuns.first { $0.itemID == itemID.rawValue && $0.outcome == .running }?.updatedAt,
                       waitingUpdatedAt)

        show("transcript.stt.resume", detail: "speech-wait.mp3 · cohere-transcribe-2.0-q4", offset: 3)
        XCTAssertEqual(try label(), "Preparing · Transcribing the audio…",
                       "the resume step returns the row to transcribing")

        model.cancelEpisodePreparation(try episode())
        await model.waitForPodcastPreparationOperationsForTesting()
    }

    func testProcessorNarrativeUsesLatestNonLogStepForSpeechWaitAndResume() {
        func event(_ stage: String, _ detail: String = "") -> WiltedMacProcessorEvent {
            WiltedMacProcessorEvent(
                id: stage, at: Date(timeIntervalSince1970: 1_700_000_000),
                stage: stage, detail: detail, fraction: nil)
        }
        let waiting = WiltedMacModel.processorNarrative(
            isPodcast: true, outcome: .running, detail: "Preparing", events: [
                event("transcript.stt.start"),
                event("speech.wait", "Waiting · Speech service not responding"),
                event("log.warning.1", "Speech service probe failed"),
            ])
        XCTAssertEqual(waiting, "Waiting · Speech service not responding")
        let resumed = WiltedMacModel.processorNarrative(
            isPodcast: true, outcome: .running, detail: "Preparing", events: [
                event("speech.wait", "Waiting · Speech service not responding"),
                event("log.warning.1", "Speech service probe failed"),
                event("transcript.stt.resume", "speech-wait.mp3 · cohere-transcribe-2.0-q4"),
            ])
        XCTAssertEqual(resumed, "Transcribing the audio…")
    }

    func testPrepareAgainRowShowsSpeechWaitWhilePreparingAndReturnsAfterResume() {
        // Review 2026-12-20: a Prepare Again run on a playable episode kept saying
        // "Removing ads with the current engine" while the speech service was down.
        var row = WiltedMacPrepareAgainRow(phase: .preparing)
        XCTAssertEqual(row.label, "Removing ads with the current engine")
        row.waitingForSpeechService = true
        XCTAssertEqual(row.label, "Waiting · Speech service not responding")
        row.restoringFullEpisode = true
        XCTAssertEqual(row.label, "Waiting · Speech service not responding")
        row.waitingForSpeechService = false
        XCTAssertEqual(row.label, "Restoring the full episode")
        row.waitingForSpeechService = true
        row.phase = .downloading(fraction: nil)
        XCTAssertEqual(row.label, "Downloading the original")
    }

    func testSpeechFailureCodesMapToFixedRowWording() throws {
        let cases = [
            ("speech-episode-fault", "The speech model fails on this episode's audio"),
            ("speech-service-unavailable", "The speech service did not recover within 30 minutes"),
        ]
        let directory = wiltedTemporaryDirectory("speech-failure-causes")
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        for (code, cause) in cases {
            let error = PodcastPreparationError.workerFailed(
                code: code, message: "raw worker text /Users/owner/secret")
            XCTAssertEqual(WiltedMacModel.preparationFailureCause(for: error), cause, code)
            let episode = WiltedMacEpisode(
                id: "speech-failure-\(code)", title: "Episode \(code)", feedTitle: "Show", summary: "",
                artworkURL: nil, releasedAt: Date(timeIntervalSince1970: 1_700_000_000),
                durationSeconds: 600, playbackSeconds: 0, downloadState: .completed,
                preparationState: .notPrepared)
            model.installEpisodeForTesting(episode)
            model.markPreparationFailed(episode, error: error, again: false)
            XCTAssertEqual(model.preparationFailureCauses[episode.id], cause, code)
        }
    }

    func testPrepareAgainRunShowsSpeechFailureWording() async throws {
        let cases = [
            ("speech-episode-fault", "The speech model fails on this episode's audio"),
            ("speech-service-unavailable", "The speech service did not recover within 30 minutes"),
        ]
        for (code, cause) in cases {
            let runner = BlockingPodcastPipelineRunner()
            let body = Data("a different original".utf8)
            let directory = wiltedTemporaryDirectory("speech-wait-prepare-again-\(code)")
            let store = try LocalLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
            let suffix = "speech-\(code)"
            let episodeID = try await installPreparedLarderEpisode(
                into: store, directory: directory, suffix: suffix, durationSeconds: 12, playbackSeconds: 0)
            let enclosure = try XCTUnwrap(
                URL(string: "https://media.example.test/larder-admission-\(suffix).mp3"))
            let model = WiltedMacModel(
                arguments: [], stateDirectoryOverride: directory, storeBootstrap: { _ in store },
                podcastDownloadTransportFactory: {
                    StubPodcastDownloadTransport(events: [
                        .response(.init(url: enclosure, statusCode: 200, mediaType: "audio/mpeg",
                                        expectedByteCount: Int64(body.count))),
                        .data(body),
                    ])
                },
                podcastMediaValidatorFactory: { StubPodcastMediaValidator(duration: 12) },
                podcastPipelineRunnerFactory: { runner },
                preferences: WiltedMacTestPreferences.ephemeral())
            addTeardownBlock { await model.close() }
            model.prepareAgainRetrySleep = { _ in }
            model.startStoreBootstrap()
            await model.waitForStoreBootstrap()
            let episode = try XCTUnwrap(model.episodes.first { $0.id == episodeID.rawValue })
            XCTAssertNotNil(model.prepareAgainCandidates[episode.id], code)
            XCTAssertTrue(model.canPrepareAgain(episode), code)

            model.prepareAgain(episode)
            try await waitFor("the engine to start for \(code)") {
                model.prepareAgainRows[episode.id]?.phase == .preparing
            }
            await runner.resume(throwing: PodcastPreparationError.workerFailed(
                code: code, message: "raw worker text /Users/owner/secret"))
            await model.waitForPodcastPreparationOperationsForTesting()

            let after = try XCTUnwrap(model.episodes.first { $0.id == episode.id })
            if case .failed = after.preparationState {
                XCTFail("\(code): a failed Prepare Again must keep the Ready episode")
            }
            XCTAssertEqual(WiltedMacModel.larderGroup(for: after), .playable, code)
            let note = try XCTUnwrap(model.prepareAgainRows[episode.id]?.label)
            XCTAssertEqual(note, "Preparing again failed, so nothing changed. \(cause).", code)
            XCTAssertFalse(note.contains("secret"), code)
        }
    }

    private func waitFor(_ description: String, until condition: () async throws -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while clock.now < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw SpeechWaitTestTimeout(expected: description)
    }
}

private struct SpeechWaitTestTimeout: LocalizedError {
    let expected: String
    var errorDescription: String? { "Timed out waiting for \(expected)" }
}

private actor HeldSpeechWaitRunner: PodcastPipelineRunning {
    private var calls = 0
    var count: Int { calls }

    func run(request: Data, onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void) async throws -> Data {
        calls += 1
        try await Task.sleep(for: .seconds(30))
        throw CancellationError()
    }
}

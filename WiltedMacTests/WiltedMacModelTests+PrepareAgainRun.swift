import Foundation
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

/// Preparing a cut episode again from a staged copy of its original: what the
/// Larder row shows while it runs, and what a run that changes nothing leaves.
/// The commit itself is covered where the pipeline is (`WiltedProducerTests`).
extension WiltedMacModelTests {
    private struct CutFixture {
        let model: WiltedMacModel
        let store: LocalLibraryStore
        let episodeID: ItemID
        let directory: URL
        let enclosure: URL
    }

    /// A model over a store holding one ready, never-journalled episode: the
    /// store offers it as a cut, because nothing proves it is the original.
    private func cutFixture(
        _ suffix: String, playbackSeconds: TimeInterval = 0,
        transport: @escaping @Sendable (URL) -> any PodcastDownloadTransporting,
        runner: any PodcastPipelineRunning
    ) async throws -> CutFixture {
        let directory = temporaryDirectory("prepare-again-run-\(suffix)")
        let store = try LocalLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        let episodeID = try await installPreparedLarderEpisode(
            into: store, directory: directory, suffix: suffix, durationSeconds: 12, playbackSeconds: playbackSeconds
        )
        let enclosure = try XCTUnwrap(URL(string: "https://media.example.test/larder-admission-\(suffix).mp3"))
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory, storeBootstrap: { _ in store },
            podcastDownloadTransportFactory: { transport(enclosure) },
            podcastMediaValidatorFactory: { StubPodcastMediaValidator(duration: 12) },
            podcastPipelineRunnerFactory: { runner },
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        addTeardownBlock { await model.close() }
        // A server error is tried again after a wait; no test waits it out.
        model.prepareAgainRetrySleep = { _ in }
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        return CutFixture(model: model, store: store, episodeID: episodeID, directory: directory, enclosure: enclosure)
    }

    private func stagedFiles(under directory: URL) -> [String] {
        let walker = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)
        return (walker?.allObjects as? [URL] ?? [])
            .filter { $0.deletingLastPathComponent().lastPathComponent == ".podcast-staging" }
            .map(\.lastPathComponent)
    }

    private func eventually(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("timed out waiting for \(what)")
    }

    func testAStagedRunKeepsTheCutReadyAndShowsItsStageOnTheRow() async throws {
        let runner = BlockingPodcastPipelineRunner()
        let body = Data("a different original".utf8)
        let fixture = try await cutFixture("staged", transport: { enclosure in
            StubPodcastDownloadTransport(events: [
                .response(.init(url: enclosure, statusCode: 200, mediaType: "audio/mpeg",
                                expectedByteCount: Int64(body.count))),
                .data(body),
            ])
        }, runner: runner)
        let model = fixture.model
        let episode = try XCTUnwrap(model.episodes.first { $0.id == fixture.episodeID.rawValue })
        XCTAssertEqual(model.prepareAgainCandidates[episode.id]?.isCut, true)
        let readyBefore = try await fixture.store.readyRevision(for: fixture.episodeID)
        let ready = try XCTUnwrap(readyBefore)

        model.prepareAgain(episode)
        try await eventually("the original to be staged and the engine to start") {
            model.prepareAgainRows[episode.id]?.phase == .preparing
        }

        // The old cut is still the episode: playable, in the group that has Play.
        let during = try XCTUnwrap(model.episodes.first { $0.id == episode.id })
        XCTAssertFalse(during.preparationState.isRunning, "the cut is not taken out of Ready for the run")
        XCTAssertEqual(WiltedMacModel.larderGroup(for: during), .playable)
        XCTAssertEqual(model.prepareAgainRows[episode.id]?.label, "Removing ads with the current engine")
        XCTAssertEqual(stagedFiles(under: fixture.directory).count, 1, "the original is held while the engine runs")
        XCTAssertFalse(model.canPrepareAgain(during), "a second press cannot start a second run")

        await runner.resume(throwing: PodcastPreparationError.workerUnavailable("test worker refused the run"))
        await model.waitForPodcastPreparationOperationsForTesting()

        let after = try XCTUnwrap(model.episodes.first { $0.id == episode.id })
        if case .failed = after.preparationState { XCTFail("a failed cut is not a failed episode: Retry would prepare over it") }
        XCTAssertEqual(model.prepareAgainRows[episode.id]?.phase, .note("Preparing again failed, so nothing changed"))
        XCTAssertEqual(model.prepareAgainRows[episode.id]?.isRunning, false)
        XCTAssertNil(model.preparationFailureCauses[episode.id])
        let readyAfter = try await fixture.store.readyRevision(for: fixture.episodeID)
        XCTAssertEqual(readyAfter, ready, "the old cut is the ready revision, untouched")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ready.mediaURL.path))
        XCTAssertTrue(stagedFiles(under: fixture.directory).isEmpty, "the staged original is deleted")
        XCTAssertNil(model.prepareAgainCandidates[episode.id], "the engine ran, so it is not offered again")
    }

    /// A staged re-preparation that fails inside Cohere keeps the old cut and says how to fix it.
    func testAStagedRunThatFailsInCohereKeepsTheCutAndNamesTheRecovery() async throws {
        let runner = BlockingPodcastPipelineRunner()
        let body = Data("a different original".utf8)
        let fixture = try await cutFixture("cohere", transport: { enclosure in
            StubPodcastDownloadTransport(events: [
                .response(.init(url: enclosure, statusCode: 200, mediaType: "audio/mpeg",
                                expectedByteCount: Int64(body.count))),
                .data(body),
            ])
        }, runner: runner)
        let model = fixture.model
        let episode = try XCTUnwrap(model.episodes.first { $0.id == fixture.episodeID.rawValue })
        let readyBefore = try await fixture.store.readyRevision(for: fixture.episodeID)
        let ready = try XCTUnwrap(readyBefore)

        model.prepareAgain(episode)
        try await eventually("the engine to start") { model.prepareAgainRows[episode.id]?.phase == .preparing }
        await runner.resume(throwing: PodcastPreparationError.workerFailed(
            code: "cohere-assets-missing", message: "raw worker text /Users/owner/secret"))
        await model.waitForPodcastPreparationOperationsForTesting()

        XCTAssertEqual(
            model.prepareAgainRows[episode.id]?.phase,
            .note("Preparing again failed, so nothing changed. Install Cohere 2B Q4 with ~/.venvs/speech/bin/python -m speech_stack.model_assets install cohere-transcribe-2.0-q4."))
        XCTAssertEqual(model.prepareAgainRows[episode.id]?.isRunning, false)
        let readyAfter = try await fixture.store.readyRevision(for: fixture.episodeID)
        XCTAssertEqual(readyAfter, ready, "the old cut is the ready revision, untouched")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ready.mediaURL.path))
    }

    func testARunThatCannotCarryThePlaceShowsItsReasonAndNoRetry() async throws {
        let attempts = DownloadAttemptCounter()
        let fixture = try await cutFixture(
            "refused", playbackSeconds: 90,
            transport: { CountingFailingPodcastDownloadTransport(enclosureURL: $0, statusCode: 503, counter: attempts) },
            runner: CancellingPodcastPipelineRunner()
        )
        let model = fixture.model
        let episode = try XCTUnwrap(model.episodes.first { $0.id == fixture.episodeID.rawValue })
        XCTAssertEqual(episode.playbackSeconds, 90)

        model.prepareAgain(episode)
        await model.waitForPodcastPreparationOperationsForTesting()

        // Nothing records what the cut removed, so the place cannot be walked
        // back to the original: refused before spending the download.
        XCTAssertEqual(attempts.count, 0)
        XCTAssertEqual(model.prepareAgainRows[episode.id]?.label,
                       "This episode's old cut has no record of what was removed")
        let after = try XCTUnwrap(model.episodes.first { $0.id == episode.id })
        if case .failed = after.preparationState { XCTFail("a refusal is not a failure: the row would offer Retry") }
        XCTAssertEqual(WiltedMacModel.larderGroup(for: after), .playable)
        XCTAssertNil(model.preparationFailureCauses[episode.id])
        XCTAssertEqual(after.playbackSeconds, 90, "the listener's place is where it was")
        XCTAssertNil(model.prepareAgainCandidates[episode.id], "tried by the current engine, so not offered again")
        XCTAssertFalse(model.canPrepareAgain(after))
    }

    /// A bulk run can wait for the slot while the listener loads the episode.
    func testAnEpisodeLoadedInThePlayerBeforeItsTurnIsLeftAsItIs() async throws {
        let attempts = DownloadAttemptCounter()
        let fixture = try await cutFixture(
            "loaded-first",
            transport: { CountingFailingPodcastDownloadTransport(enclosureURL: $0, statusCode: 503, counter: attempts) },
            runner: CancellingPodcastPipelineRunner()
        )
        let model = fixture.model
        let episode = try XCTUnwrap(model.episodes.first { $0.id == fixture.episodeID.rawValue })

        model.prepareAgain(episode)
        // The run's task has not started; the listener loads the episode first.
        model.currentPodcastEpisodeID = episode.id
        await model.waitForPodcastPreparationOperationsForTesting()

        XCTAssertEqual(attempts.count, 0, "nothing was downloaded for an episode being heard")
        XCTAssertEqual(model.prepareAgainRows[episode.id]?.label, "Playing now, so it was left as it is")
        let after = try XCTUnwrap(model.episodes.first { $0.id == episode.id })
        XCTAssertEqual(WiltedMacModel.larderGroup(for: after), .playable)
        XCTAssertTrue(stagedFiles(under: fixture.directory).isEmpty)
    }

    /// A transient failure on the original (a server error or a timeout) is
    /// tried again after a wait and the run goes on from the second download.
    func testAServerErrorOnTheOriginalIsTriedAgainAndTheRunGoesOn() async throws {
        let cases: [(label: String, suffix: String, body: String,
                     failure: @Sendable (URL, [PodcastDownloadEvent], DownloadAttemptCounter) -> any PodcastDownloadTransporting)] = [
            ("server error", "server-error-once", "the original, second time lucky",
             { enclosure, events, attempts in
                 ServerErrorThenPodcastDownloadTransport(
                     enclosureURL: enclosure, statusCode: 500, failures: 1, counter: attempts, events: events)
             }),
            ("timeout", "timeout-once", "the original, recovered from timeout",
             { _, events, attempts in
                 ErrorThenPodcastDownloadTransport(
                     error: URLError(.timedOut), failures: 1, counter: attempts, events: events)
             }),
        ]
        for (label, suffix, bodyText, failure) in cases {
            do {
                let attempts = DownloadAttemptCounter()
                let runner = BlockingPodcastPipelineRunner()
                let body = Data(bodyText.utf8)
                let fixture = try await cutFixture(suffix, transport: { enclosure in
                    failure(enclosure, [
                        .response(.init(url: enclosure, statusCode: 200, mediaType: "audio/mpeg",
                                        expectedByteCount: Int64(body.count))),
                        .data(body),
                    ], attempts)
                }, runner: runner)
                let model = fixture.model
                var waits: [TimeInterval] = []
                model.prepareAgainRetrySleep = { waits.append($0) }
                let episode = try XCTUnwrap(model.episodes.first { $0.id == fixture.episodeID.rawValue })

                model.prepareAgain(episode)
                try await eventually("[\(label)] the second download to stage the original") {
                    model.prepareAgainRows[episode.id]?.phase == .preparing
                }

                XCTAssertEqual(attempts.count, 2, "[\(label)] one failure, one good download")
                XCTAssertEqual(waits, [2], "[\(label)] one wait before the retry")
                await runner.resume(throwing: PodcastPreparationError.workerUnavailable("test worker refused the run"))
                await model.waitForPodcastPreparationOperationsForTesting()
            } catch {
                XCTFail("[\(label)] threw \(error)")
            }
        }
    }

    /// A download failure on the original leaves the cut as it was and keeps
    /// the offer: a persistent server error and a timeout stop after three
    /// retries, a missing original is not tried again, and the note never
    /// carries private URL details.
    func testAServerErrorThatPersistsStopsAfterThreeRetriesAndStaysOffered() async throws {
        let privateURL = try XCTUnwrap(URL(string: "https://192.168.1.12:8443/ep.mp3?token=SECRET"))
        let cases: [(label: String, suffix: String, attempts: Int, waits: [TimeInterval], note: String,
                     transport: @Sendable (URL, DownloadAttemptCounter) -> any PodcastDownloadTransporting)] = [
            ("503 persists", "server-error-persists", 4, [2, 4, 8],
             "Could not download the original (HTTP 503), so nothing changed",
             { CountingFailingPodcastDownloadTransport(enclosureURL: $0, statusCode: 503, counter: $1) }),
            ("404 is final", "not-found", 1, [],
             "Could not download the original (HTTP 404), so nothing changed",
             { CountingFailingPodcastDownloadTransport(enclosureURL: $0, statusCode: 404, counter: $1) }),
            ("timeout exhaustion", "timeout-persists", 4, [2, 4, 8],
             "Could not download the original (timed out), so nothing changed",
             { _, attempts in
                 FailingURLErrorPodcastDownloadTransport(
                     error: URLError(.timedOut, userInfo: [
                         NSURLErrorFailingURLErrorKey: privateURL,
                         NSURLErrorFailingURLStringErrorKey: privateURL.absoluteString,
                     ]),
                     counter: attempts
                 )
             }),
        ]
        for (label, suffix, expectedAttempts, expectedWaits, note, transport) in cases {
            do {
                let attempts = DownloadAttemptCounter()
                let fixture = try await cutFixture(
                    suffix, transport: { transport($0, attempts) }, runner: CancellingPodcastPipelineRunner()
                )
                let model = fixture.model
                var waits: [TimeInterval] = []
                model.prepareAgainRetrySleep = { waits.append($0) }
                let episode = try XCTUnwrap(model.episodes.first { $0.id == fixture.episodeID.rawValue })

                model.prepareAgain(episode)
                await model.waitForPodcastPreparationOperationsForTesting()

                XCTAssertEqual(attempts.count, expectedAttempts, "[\(label)] attempts")
                XCTAssertEqual(waits, expectedWaits, "[\(label)] waits")
                XCTAssertEqual(model.prepareAgainRows[episode.id]?.phase, .note(note), "[\(label)] note")
                let after = try XCTUnwrap(model.episodes.first { $0.id == episode.id })
                XCTAssertEqual(WiltedMacModel.larderGroup(for: after), .playable,
                               "[\(label)] the cut stays where it was")
                XCTAssertTrue(stagedFiles(under: fixture.directory).isEmpty, "[\(label)] nothing staged is left")
                XCTAssertTrue(model.canPrepareAgain(after), "[\(label)] nothing was decided, so the offer stands")
                XCTAssertFalse(model.podcastOperationMessage?.contains("192.168") ?? false,
                               "[\(label)] no private address in the message")
                XCTAssertFalse(model.podcastOperationMessage?.contains("SECRET") ?? false,
                               "[\(label)] no private token in the message")
            } catch {
                XCTFail("[\(label)] threw \(error)")
            }
        }
    }

    /// A cancellation, from the staging itself or from a stop during the wait
    /// before a retry, is a stop: one attempt, no note, the cancelled message,
    /// and the offer stands.
    func testCancelledStagingIsNotRetriedOrReportedAsFailure() async throws {
        let cases: [(label: String, suffix: String, stopsInWait: Bool)] = [
            ("cancelled staging", "cancelled-staging", false),
            ("stop during the wait", "stopped-waiting", true),
        ]
        for (label, suffix, stopsInWait) in cases {
            do {
                let attempts = DownloadAttemptCounter()
                let fixture = try await cutFixture(
                    suffix,
                    transport: { (enclosure: URL) -> any PodcastDownloadTransporting in
                        if stopsInWait {
                            return CountingFailingPodcastDownloadTransport(
                                enclosureURL: enclosure, statusCode: 500, counter: attempts)
                        }
                        return FailingURLErrorPodcastDownloadTransport(error: URLError(.cancelled), counter: attempts)
                    },
                    runner: CancellingPodcastPipelineRunner()
                )
                let model = fixture.model
                if stopsInWait { model.prepareAgainRetrySleep = { _ in throw CancellationError() } }
                let episode = try XCTUnwrap(model.episodes.first { $0.id == fixture.episodeID.rawValue })

                model.prepareAgain(episode)
                await model.waitForPodcastPreparationOperationsForTesting()

                XCTAssertEqual(attempts.count, 1, "[\(label)] not retried")
                XCTAssertNil(model.prepareAgainRows[episode.id], "[\(label)] a stopped run leaves no note")
                XCTAssertEqual(model.podcastOperationMessage, "Preparation cancelled.", "[\(label)] message")
                let after = try XCTUnwrap(model.episodes.first { $0.id == episode.id })
                XCTAssertTrue(model.canPrepareAgain(after), "[\(label)] the offer stands")
            } catch {
                XCTFail("[\(label)] threw \(error)")
            }
        }
    }

    func testDownloadProgressShowsOnTheRowUntilTheOriginalIsHere() throws {
        let model = WiltedMacModel(arguments: [], preferences: WiltedMacTestPreferences.ephemeral())
        let id = "prepare-again-progress"
        model.showPreparationAdmitted(id, queued: true, again: true)
        XCTAssertEqual(model.prepareAgainRows[id]?.label, "Waiting for the preparation in flight")

        model.showPrepareAgainDownload(id, PodcastDownloadProgress(
            stage: .transferring, bytesReceived: 25, expectedByteCount: 100))
        XCTAssertEqual(model.prepareAgainRows[id]?.fraction, 0.25)
        XCTAssertEqual(model.prepareAgainRows[id]?.label, "Downloading the original · 25%")

        model.showPrepareAgainDownload(id, PodcastDownloadProgress(
            stage: .transferring, bytesReceived: 40, expectedByteCount: nil))
        XCTAssertNil(model.prepareAgainRows[id]?.fraction, "no declared size, no percentage")
        XCTAssertEqual(model.prepareAgainRows[id]?.label, "Downloading the original")

        model.showPrepareAgainDownload(id, PodcastDownloadProgress(
            stage: .completed, bytesReceived: 100, expectedByteCount: 100))
        XCTAssertEqual(model.prepareAgainRows[id]?.phase, .preparing)

        // A report that was already on its way cannot pull the row back.
        model.showPrepareAgainDownload(id, PodcastDownloadProgress(
            stage: .transferring, bytesReceived: 90, expectedByteCount: 100))
        XCTAssertEqual(model.prepareAgainRows[id]?.phase, .preparing)

        model.finishPrepareAgainRow(id)
        XCTAssertNil(model.prepareAgainRows[id], "a live line ends with the run")
        model.prepareAgainRows[id] = WiltedMacPrepareAgainRow(phase: .note("why"))
        model.finishPrepareAgainRow(id)
        XCTAssertEqual(model.prepareAgainRows[id]?.label, "why", "a note stays for the listener")
    }
}

private struct ErrorThenPodcastDownloadTransport: PodcastDownloadTransporting {
    let error: URLError
    let failures: Int
    let counter: DownloadAttemptCounter
    let events: [PodcastDownloadEvent]

    func events(for url: URL) -> AsyncThrowingStream<PodcastDownloadEvent, Error> {
        counter.increment()
        let isFailing = counter.count <= failures
        return AsyncThrowingStream { continuation in
            if isFailing {
                continuation.finish(throwing: error)
            } else {
                for event in events { continuation.yield(event) }
                continuation.finish()
            }
        }
    }
}

private struct FailingURLErrorPodcastDownloadTransport: PodcastDownloadTransporting {
    let error: URLError
    let counter: DownloadAttemptCounter

    func events(for url: URL) -> AsyncThrowingStream<PodcastDownloadEvent, Error> {
        counter.increment()
        return AsyncThrowingStream { continuation in
            continuation.finish(throwing: error)
        }
    }
}

import Foundation
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

@MainActor
final class WiltedMacPreparationProgressTests: XCTestCase {
    func testLiveLarderProgressSurvivesRetryAndYieldsToCurrentJournal() async throws {
        let runner = HeldPreparationProgressRunner()
        let (model, itemID) = try await makeModel(runner: runner)
        let larder = WiltedMacLarderView(model: model, paneMode: .side)
        let policy = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .noLocalSTT, removeAds: false, evenOutVoiceLoudness: true)
        func episode() throws -> WiltedMacEpisode {
            try XCTUnwrap(model.episodes.first { $0.id == itemID.rawValue })
        }
        func label() throws -> String { larder.activeStatusLabel(for: try episode()) }
        func attempt() throws -> PreparationAttemptIdentity {
            try XCTUnwrap(model.preparationPublicationRequests[itemID.rawValue]?.attempt)
        }

        await model.processorRunsRefreshTask?.value
        let readsBeforeWorker = model.processorRunsRefreshReadCountForTesting
        XCTAssertTrue(model.prepareEpisode(try episode(), policySnapshot: policy))
        try await waitFor("first worker entered") { await runner.count == 1 }
        let first = try attempt()
        XCTAssertTrue(larder.isActiveEpisode(try episode()))
        XCTAssertEqual(try label(), "Preparing…")

        let measure = PodcastPreparationProgress(
            stage: "audio.loudness.measure.progress", detail: "ffmpeg running for 182s")
        await runner.emit(measure, from: 0)
        try await waitFor("loudness scan on the live row") {
            try label() == "Preparing · Measuring the episode's loudness · 3m 2s…"
        }
        await runner.emit(PodcastPreparationProgress(
            stage: measure.stage, detail: "ffmpeg running for 183s"), from: 0)
        try await waitFor("elapsed scan time advances on the live row") {
            try label() == "Preparing · Measuring the episode's loudness · 3m 3s…"
        }
        let level = PodcastPreparationProgress(
            stage: "audio.loudness.measure.level.progress", detail: "ffmpeg running for 4s")
        await runner.emit(level, from: 0)
        try await waitFor("voice measurement on the live row") {
            try label() == "Preparing · Measuring voice level · 4s…"
        }
        let verify = PodcastPreparationProgress(
            stage: "audio.loudness.verify.progress", detail: "ffmpeg running for 12s")
        await runner.emit(verify, from: 0)
        let verificationLabel = "Preparing · Checking the leveled audio · 12s…"
        try await waitFor("encoded verification on the live row") { try label() == verificationLabel }
        XCTAssertEqual(model.processorRunsRefreshReadCountForTesting, readsBeforeWorker)
        XCTAssertNil(model.processorRuns.first?.fraction)

        model.cancelEpisodePreparation(try episode())
        await model.waitForPodcastPreparationOperationsForTesting()
        await model.processorRunsRefreshTask?.value
        XCTAssertTrue(model.prepareEpisode(try episode(), policySnapshot: policy))
        try await waitFor("replacement worker entered") { await runner.count == 2 }
        let second = try attempt()
        XCTAssertNotEqual(first, second)
        await runner.emit(verify, from: 1)
        try await waitFor("replacement verification") { try label() == verificationLabel }
        let beforeLateCallback = model.processorRuns
        await runner.emit(measure, from: 0)
        model.showPreparationStatus(measure, at: Date(), for: itemID.rawValue, attempt: first)
        XCTAssertEqual(model.processorRuns, beforeLateCallback)
        XCTAssertEqual(try label(), verificationLabel)

        // Read a newer status through the on-disk refresh, first with the
        // legacy key alone and then with an explicit step that disagrees.
        let store = try XCTUnwrap(model.store)
        let requestID = PodcastPreparationPipeline.requestID(for: itemID)
        let runID = requestID + "|" + second.key
        let entryID = runID + "|audio.loudness.measure.progress#99"
        let journalTime = Date().addingTimeInterval(1)
        func refresh(step: String?) async throws {
            try await store.record(preparation: PreparationJournalEntry(
                id: entryID, itemID: itemID, requestID: requestID,
                status: try PreparationStatus(
                    stage: .saving, detail: "ffmpeg running for 61s", cancellable: true,
                    emittedAt: Timestamp(journalTime), attempt: second, step: step)))
            model.refreshProcessorRuns()
            await model.processorRunsRefreshTask?.value
            XCTAssertEqual(model.processorRuns.first?.id, runID)
        }
        try await refresh(step: nil)
        XCTAssertEqual(try label(), "Preparing · Measuring the episode's loudness · 1m 1s…")
        try await refresh(step: "audio.loudness.verify.final.progress")
        XCTAssertEqual(try label(), "Preparing · Verifying the final loudness · 1m 1s…")
    }

    func testLoudnessLabelsUseOnlyExactWorkerElapsedTime() {
        let stage = "audio.loudness.correct.progress"
        for detail in ["ffmpeg running for -2s", "ffmpeg running for 1.5s", "ffmpeg running for 30s\nextra"] {
            XCTAssertEqual(WiltedMacModel.preparationLabel(for: PodcastPreparationProgress(
                stage: stage, detail: detail)), "Correcting the loudness…")
        }
        XCTAssertEqual(WiltedMacModel.preparationLabel(for: PodcastPreparationProgress(
            stage: "audio.loudness.render.progress", detail: "ffmpeg running for 9s")),
            "Evening out the loudness · 9s…")
        XCTAssertEqual(WiltedMacModel.preparationLabel(for: PodcastPreparationProgress(
            stage: "audio.loudness.render", detail: "normalizing to -16 LUFS")), "Evening out the loudness…")
    }

    private func makeModel(runner: HeldPreparationProgressRunner) async throws -> (WiltedMacModel, ItemID) {
        let directory = wiltedTemporaryDirectory("preparation-progress")
        let feedURL = try XCTUnwrap(URL(string: "https://example.test/progress.xml"))
        let enclosureURL = try XCTUnwrap(URL(string: "https://example.test/progress.mp3"))
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let itemID = try ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: "progress", enclosureURL: enclosureURL)
        let time = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory, storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(feed: PodcastFeed(
                    itemID: feedID, canonicalURL: feedURL, title: "Progress", createdAt: time))
                try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: time))
                try await WiltedMacModelTests.addDownloadedUnpreparedEpisode(
                    itemID, guid: "progress", feedID: feedID, feedURL: feedURL, enclosureURL: enclosureURL,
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
        return (model, itemID)
    }

    private func waitFor(_ description: String, until condition: () async throws -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while clock.now < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw ProgressTimeout(expected: description)
    }
}

private struct ProgressTimeout: LocalizedError {
    let expected: String
    var errorDescription: String? { "Timed out waiting for \(expected)" }
}

/// Retains the old callback so the test can emit from a superseded worker.
private actor HeldPreparationProgressRunner: PodcastPipelineRunning {
    private var callbacks: [@Sendable (PodcastPreparationProgress) -> Void] = []
    var count: Int { callbacks.count }

    func run(request: Data, onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void) async throws -> Data {
        callbacks.append(onProgress)
        try await Task.sleep(for: .seconds(30))
        throw CancellationError()
    }

    func emit(_ progress: PodcastPreparationProgress, from index: Int) {
        callbacks[index](progress)
    }
}

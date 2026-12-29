import AppKit
import Foundation
import SwiftUI
import XCTest
import WiltedDomain
import WiltedLibrary
import WiltedProducer
@testable import WiltedMac

@MainActor
final class WiltedMacPreparationProgressTests: XCTestCase {
    func testFailedWorkAndReceiptsExposeTypedCauseActionsAndDurableRemoval() async throws {
        let (model, id) = try await makeModel(runner: HeldPreparationProgressRunner())
        let index = try XCTUnwrap(model.episodes.firstIndex { $0.id == id.rawValue })
        model.episodes[index].preparationState = .failed("private diagnostic")
        model.preparationFailureCauses[id.rawValue] = "Speech unavailable"
        let failed = model.episodes[index]
        model.navigationState.kept = [.init(failed)]
        let larder = WiltedMacLarderView(model: model, paneMode: .side)
        let work = WiltedMacWorkRow(model: model, episode: failed, parent: larder)
        XCTAssertTrue(work.canReplaceDownload(failed))
        XCTAssertEqual(work.status(larder), "Speech unavailable · Download kept")
        model.preparationFailureCauses[id.rawValue] = nil
        XCTAssertEqual(work.status(larder), "Preparation failed · Download kept")
        model.preparationFailureCauses[id.rawValue] = "Timed out"
        let snapshot = model.queuePresentation
        XCTAssertEqual(snapshot.failures.map(\.id), [failed.id])
        XCTAssertEqual(snapshot.count(for: .downloaded), 0)
        XCTAssertEqual(snapshot.workCount, 1)
        func paint<V: View>(_ view: V, _ name: String, width: CGFloat = 354, height: CGFloat = 260) throws -> String {
            let bitmap = try WiltedMacHeadless.render(view.padding(12).background(Color.white),
                size: CGSize(width: width, height: height), scale: 2)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let image = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            image.name = name
            image.lifetime = .keepAlways
            add(image)
            return try WiltedMacHeadless.recognizedLines(in: bitmap, readEnglish: true).map(\.text).joined(separator: " ")
        }
        for receipt in [false, true] {
            let row = WiltedMacWorkRow(model: model, episode: failed, receipt: receipt ? .init(failed) : nil)
            let words = try paint(row, receipt ? "receipt-timeout" : "work-timeout")
            for word in ["Timed out", "Download kept", "Retry", "More"] { XCTAssertTrue(words.contains(word), words) }
            XCTAssertFalse(words.contains("private diagnostic"))
        }
        let actions = try paint(VStack { work.managementActions }, "work-recovery-actions")
        XCTAssertTrue(actions.contains("Remove from Larder"), actions)
        XCTAssertTrue(actions.contains("Download again"), actions)
        XCTAssertFalse(actions.contains("and prepare"), actions)
        XCTAssertFalse(actions.contains("Mark completed"), actions)
        var started = failed
        started.playbackSeconds = 30
        let startedRow = WiltedMacWorkRow(model: model, episode: started, parent: larder)
        let startedActions = try paint(VStack { startedRow.managementActions }, "work-started-actions")
        XCTAssertTrue(startedActions.contains("Mark completed"), startedActions)
        var download = failed
        download.downloadState = .failed
        download.preparationState = .notPrepared
        let transfer = WiltedMacWorkRow(model: model, episode: download)
        XCTAssertEqual(transfer.status(larder), "Download failed")
        XCTAssertFalse(transfer.canReplaceDownload(download))
        let filters = try paint(larder.filterPopover(snapshot), "work-only-filters", width: 430, height: 360)
        XCTAssertTrue(filters.contains("Downloaded"), filters)
        model.revealQueuedItem(failed.id)
        let compact = WiltedMacLarderView(model: model, paneMode: .bottom)
        for stored in [false, true] {
            if stored { model.larderFilter = .playable }
            let screen = try paint(compact, stored ? "ready-empty-restored" : "ready-empty-reveal",
                                   width: 576, height: 592)
            XCTAssertTrue(screen.contains("Open Work to download or prepare an item"), screen)
            XCTAssertFalse(screen.contains("Show Ready"), screen)
            let pane = try paint(compact.workList(model.queuePresentation),
                                 stored ? "work-restored" : "work-after-reveal", width: 384, height: 400)
            XCTAssertTrue(pane.contains("Needs attention"), pane)
            XCTAssertFalse(pane.contains("Show Ready"), pane)
        }
        work.removeFromLarder()
        await model.waitForPodcastOperations()
        let store = try XCTUnwrap(model.store)
        let durable = try await store.podcastQueueState()
        XCTAssertFalse(durable.episodeIDs.contains(id))
        XCTAssertTrue(model.queuePresentation.failures.isEmpty)
        XCTAssertTrue(model.keptRows.isEmpty)
    }

    func testLinkedLarderFailureRetriesTheQueuedBackingAndKeepsReceiptsPinned() async throws {
        let runner = HeldPreparationProgressRunner()
        let (model, raw) = try await makeModel(runner: runner)
        let index = try XCTUnwrap(model.episodes.firstIndex { $0.id == raw.rawValue })
        model.episodes[index].preparationState = .failed("private detail")
        let backing = model.episodes[index]
        let key = try ItemID(rawValue: "legacy-representative")
        var representative = WiltedMacEpisode(id: key.rawValue, title: "Harbor walk", feedTitle: backing.feedTitle,
            summary: "", artworkURL: nil, releasedAt: backing.releasedAt, durationSeconds: 90, playbackSeconds: 0,
            retiredAt: Date(), downloadState: .notDownloaded)
        representative.feedID = backing.feedID
        model.episodes.append(representative)
        let group = LibraryEpisodeAssociation(groupID: UUID(), representativeID: key,
            memberIDs: [raw, key].sorted { $0.rawValue < $1.rawValue }, associationVersion: 1, isTerminal: false)
        XCTAssertTrue(group.isSupported)
        model.episodeAssociations = [key.rawValue: group, raw.rawValue: group]
        model.preparationFailureCauses = [backing.id: "Speech unavailable", representative.id: "Wrong source"]
        XCTAssertEqual(model.podcastQueueIDs, [backing.id])
        let failures = model.queuePresentation.failures
        XCTAssertEqual(failures.map(\.id), [representative.id])
        guard case let .episode(shown) = try XCTUnwrap(failures.first) else {
            return XCTFail("expected a folded podcast")
        }
        let larder = WiltedMacLarderView(model: model, paneMode: .side)
        let row = WiltedMacWorkRow(model: model, episode: shown, parent: larder)
        let target = row.actionTarget
        XCTAssertEqual(target, backing)
        XCTAssertNotEqual(shown.id, target.id)
        XCTAssertEqual(row.status(larder), "Speech unavailable · Download kept")
        XCTAssertTrue(row.canReplaceDownload(target))
        XCTAssertFalse(row.canReplaceDownload(shown))
        let bitmap = try WiltedMacHeadless.render(
            VStack { row; Divider(); row.managementActions }.padding(12).background(Color.white),
            size: CGSize(width: 420, height: 440), scale: 2)
        let image = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                  uniformTypeIdentifier: "public.png")
        image.name = "work-linked-backing"
        image.lifetime = .keepAlways
        add(image)
        let words = try WiltedMacHeadless.recognizedLines(in: bitmap, readEnglish: true).map(\.text).joined(separator: " ")
        for text in ["Harbor walk", "Speech unavailable", "Download kept", "Retry", "Download again", "Remove from Larder"] {
            XCTAssertTrue(words.contains(text), words)
        }
        XCTAssertFalse(words.contains("Wrong source") || words.contains("private detail"), words)
        let receipt = WiltedMacWorkRow(model: model, episode: shown, receipt: .init(shown))
        XCTAssertEqual(receipt.actionTarget.id, shown.id)
        receipt.retry(receipt.actionTarget)
        XCTAssertTrue(model.podcastPreparationTasks.isEmpty)
        let otherIndex = try XCTUnwrap(model.episodes.firstIndex { $0.id == representative.id })
        model.episodes[otherIndex].retiredAt = nil
        XCTAssertEqual(row.actionTarget.id, representative.id)
        row.retry(target)
        XCTAssertFalse(row.canReplaceDownload(target))
        XCTAssertTrue(model.podcastPreparationTasks.isEmpty, "an old button cannot retry another copy")
        model.episodes[otherIndex].retiredAt = representative.retiredAt
        row.retry(row.actionTarget)
        XCTAssertEqual(Set(model.podcastPreparationTasks.keys), [backing.id])
        try await waitFor("queued source worker") { await runner.count == 1 }
        XCTAssertNotNil(model.preparationPublicationRequests[backing.id])
        XCTAssertNil(model.preparationPublicationRequests[representative.id])
        model.cancelEpisodePreparation(backing)
        await model.waitForPodcastPreparationOperationsForTesting()
    }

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
        let index = try XCTUnwrap(model.episodes.firstIndex { $0.id == itemID.rawValue })
        model.episodes[index].preparationState = .failed("Interrupted")
        let failed = try episode()
        model.navigationState.kept = [.init(failed)]
        XCTAssertEqual(model.keptRows.filter(\.failed).count, 1)
        model.retryKeptPreparation(failed)
        model.retryKeptPreparation(failed)
        XCTAssertEqual(model.podcastPreparationTasks.count, 1)
        XCTAssertEqual(model.keptRows.count, 1)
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

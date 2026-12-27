import Foundation
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

/// The reconcile that runs before any Cloud retry (row 20, W-INV-053). Fake worker answers, fake
/// gcloud and temporary directories only: no network, no real gcloud, no `UserDefaults.standard`.
@MainActor
final class WiltedCloudRetryReconcileTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)
    private let digest = "sha256:" + String(repeating: "a", count: 64)
    private let requestID = "123e4567-e89b-42d3-a456-426614174000"
    private let secondID = "223e4567-e89b-42d3-a456-426614174000"
    private let sourceHash = "sha256:source-one"
    private let executionName = "wilted-transcription-abc12"
    private let audio = URL(fileURLWithPath: "/tmp/never-read.mp3")

    // MARK: Fakes

    /// Answers the worker's questions from a table and records what was asked.
    private final class FakeWorker: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [PodcastCloudReconcileRequest] = []
        private var answers: [PodcastCloudReconcileRequest.Mode: PodcastCloudReconcileAnswer]
        init(_ answers: [PodcastCloudReconcileRequest.Mode: PodcastCloudReconcileAnswer] = [:]) { self.answers = answers }
        var asked: [PodcastCloudReconcileRequest] { lock.withLock { recorded } }
        var modes: [PodcastCloudReconcileRequest.Mode] { asked.map(\.mode) }
        func answer(_ mode: PodcastCloudReconcileRequest.Mode, _ value: PodcastCloudReconcileAnswer) {
            lock.withLock { answers[mode] = value }
        }
        var ask: WiltedCloudRetryReconciler.Ask {
            { [self] request in
                lock.withLock {
                    recorded.append(request)
                    return answers[request.mode] ?? .failed
                }
            }
        }
    }

    private final class FakeGcloud: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [[String]] = []
        private let answer: @Sendable ([String]) -> WiltedGcloudResponse
        init(_ answer: @escaping @Sendable ([String]) -> WiltedGcloudResponse = { _ in .ok() }) { self.answer = answer }
        var calls: [[String]] { lock.withLock { recorded } }
        var runner: WiltedGcloudRunner {
            { [self] arguments, _ in
                lock.withLock { recorded.append(arguments) }
                return answer(arguments)
            }
        }
    }

    private func writeConfig(_ directory: URL) throws -> (URL, PodcastCloudTranscriptionConfig) {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let object: [String: Any] = [
            "version": 1, "project": "wilted-test-proj", "region": "us-central1", "bucket": "wilted-test-bucket",
            "repository": "wilted-transcription", "job": "wilted-transcription",
            "serviceAccount": "wilted-transcription@wilted-test-proj.iam.gserviceaccount.com", "imageDigest": digest,
        ]
        let url = directory.appendingPathComponent(PodcastCloudTranscriptionConfig.fileName)
        XCTAssertTrue(FileManager.default.createFile(
            atPath: url.path, contents: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
            attributes: [.posixPermissions: 0o600]))
        return (url, try XCTUnwrap(PodcastCloudTranscriptionConfig.load(from: url)))
    }

    private func describe(finished: Bool, ended: Bool = true) -> String {
        let iso = ISO8601DateFormatter()
        var status: [String: Any] = ["startTime": iso.string(from: base.addingTimeInterval(10))]
        if finished {
            status["completionTime"] = iso.string(from: base.addingTimeInterval(130))
            status["conditions"] = [["type": "Completed", "status": "True"]]
            status["succeededCount"] = 1
        } else {
            status["conditions"] = [["type": "Completed", "status": ended ? "False" : "Unknown"]]
        }
        let root: [String: Any] = ["metadata": ["name": executionName], "status": status]
        return String(decoding: (try? JSONSerialization.data(withJSONObject: root)) ?? Data(), as: UTF8.self)
    }

    private func describeSucceededWithoutTimes() -> String {
        let root: [String: Any] = [
            "metadata": ["name": executionName],
            "status": ["conditions": [["type": "Completed", "status": "True"]], "succeededCount": 1],
        ]
        return String(decoding: (try? JSONSerialization.data(withJSONObject: root)) ?? Data(), as: UTF8.self)
    }

    private func reserve(_ directory: URL, episode: String = "ep-1", at date: Date? = nil) async throws
        -> WiltedCloudSpendReservation {
        try await WiltedCloudSpendLedger(directory: directory).reserve(
            episodeID: episode, windowOpening: nil, duration: 3_600,
            caps: WiltedCloudSpendCaps(perThirtyDaysUSD: 5), now: date ?? base)
    }

    private func startRecord(_ id: String? = nil) -> WiltedCloudJobNote {
        let detail = #"{"job":"wilted-transcription","sourceHash":"\#(sourceHash)","imageDigest":"\#(digest)"}"#
        return WiltedCloudJobNote.parse(stage: "cloud.run", detail: detail, requestID: id ?? requestID)
            ?? WiltedCloudJobNote(executionName: nil, requestID: nil)
    }

    private func reconciler(
        _ directory: URL, worker: FakeWorker, gcloud: FakeGcloud = FakeGcloud(), now: Date? = nil
    ) throws -> WiltedCloudRetryReconciler {
        let (url, config) = try writeConfig(directory)
        let moment = now ?? base.addingTimeInterval(7_000)
        return WiltedCloudRetryReconciler(
            directory: directory, configURL: url, gcloud: gcloud.runner, ask: worker.ask, cloud: config, now: { moment })
    }

    private func entries(_ directory: URL, now: Date? = nil) async throws -> [WiltedCloudSpendEntry] {
        try await WiltedCloudSpendLedger(directory: directory)
            .entries(now: now ?? base.addingTimeInterval(7_000))
    }

    private func firstEntry(_ directory: URL, now: Date? = nil) async throws -> WiltedCloudSpendEntry {
        let all = try await entries(directory, now: now)
        return try XCTUnwrap(all.first)
    }

    private func retry(_ reconciler: WiltedCloudRetryReconciler) async -> WiltedCloudRetryReconciler.Outcome {
        await reconciler.reconcile(episodeID: "ep-1", sourceHash: sourceHash, audioURL: audio, imageDigest: digest)
    }

    /// A paid, unsaved entry: the job succeeded and nothing saved its transcript.
    private func paidUnsaved(_ directory: URL, id: String? = nil) async throws -> WiltedCloudSpendReservation {
        let reservation = try await reserve(directory)
        let ledger = WiltedCloudSpendLedger(directory: directory)
        try await ledger.annotate(id: reservation.id, note: startRecord(id), markStarted: true, now: base)
        try await ledger.settle(id: reservation.id, seconds: 120, executionName: executionName, succeeded: true, now: base)
        return reservation
    }

    // MARK: Records

    func testAQuitDuringExecuteLeavesAWorstCaseEntryThatHasTheRequestID() async throws {
        let directory = wiltedTemporaryDirectory("retry-quit-execute")
        let reservation = try await reserve(directory)
        let detail = #"{"job":"wilted-transcription","sourceHash":"\#(sourceHash)","imageDigest":"\#(digest)"}"#
        // The worker was killed after `cloud.run` and before `cloud.submitted`.
        let released = await WiltedCloudSpendAdmission.conclude(
            reservation, directory: directory, progress: [(stage: "cloud.run", detail: detail)],
            notes: [startRecord()], now: base)
        XCTAssertNil(released)
        let entry = try await firstEntry(directory)
        XCTAssertFalse(entry.isSettled)
        XCTAssertEqual(entry.countedUSD, entry.worstCaseUSD, "the worst case stays reserved")
        XCTAssertEqual(entry.requestID, requestID)
        XCTAssertEqual(entry.sourceHash, sourceHash)
        XCTAssertEqual(entry.imageDigest, digest)
        XCTAssertNil(entry.executionName)
        XCTAssertTrue(entry.isUnconfirmed)
    }

    func testTheNewStagesAreReadStrictly() {
        let unconfirmed = WiltedCloudJobNote.parse(
            stage: "cloud.submit-unconfirmed", detail: "x", requestID: requestID)
        XCTAssertEqual(unconfirmed?.requestID, requestID)
        XCTAssertNil(unconfirmed?.executionName)
        XCTAssertNil(WiltedCloudJobNote.parse(stage: "cloud.submit-unconfirmed", detail: "x", requestID: "bad")?.requestID)
        let saved = WiltedCloudJobNote.parse(stage: "cloud.saved", detail: "3 segments", requestID: requestID)
        XCTAssertEqual(saved?.saved, true)
        let report = WiltedCloudJobNote.parse(
            stage: "cloud.execution",
            detail: #"{"executionName":"\#(executionName)","seconds":12.5,"requestID":"\#(requestID)","state":"succeeded"}"#)
        XCTAssertEqual(report?.succeeded, true)
        let failed = WiltedCloudJobNote.parse(
            stage: "cloud.execution", detail: #"{"executionName":"\#(executionName)","seconds":12.5,"state":"failed"}"#)
        XCTAssertEqual(failed?.succeeded, false)
        let started = startRecord()
        XCTAssertEqual(started.sourceHash, sourceHash)
        XCTAssertEqual(started.imageDigest, digest)
        // A poll line is free text and is never read; a bad digest is dropped.
        XCTAssertNil(WiltedCloudJobNote.parse(stage: "cloud.run", detail: "\(executionName) running for 30s")?.sourceHash)
        XCTAssertNil(WiltedCloudJobNote.parse(
            stage: "cloud.run", detail: #"{"imageDigest":"sha256:short"}"#)?.imageDigest)
    }

    func testAnOlderEntryWithoutTheNewFieldsStillReads() async throws {
        let directory = wiltedTemporaryDirectory("retry-old-entry")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let line = #"{"id":"a","episodeID":"ep-1","reservedAt":1800000000,"worstCaseUSD":0.1,"requestID":"\#(requestID)","settledUSD":0.01,"seconds":1,"executionName":"\#(executionName)"}"#
        XCTAssertTrue(FileManager.default.createFile(
            atPath: directory.appendingPathComponent(WiltedCloudSpendLedger.fileName).path,
            contents: Data((line + "\n").utf8), attributes: [.posixPermissions: 0o600]))
        let entry = try await firstEntry(directory)
        XCTAssertNil(entry.saved)
        XCTAssertFalse(entry.isPaidUnsaved, "an entry that never said it succeeded is not reused")
    }

    // MARK: Unconfirmed submits

    func testAnUnconfirmedSubmitKeepsTheWorstCaseUntilFindExecutionReturnsAbsent() async throws {
        let directory = wiltedTemporaryDirectory("retry-unconfirmed")
        let reservation = try await reserve(directory)
        try await WiltedCloudSpendLedger(directory: directory).annotate(
            id: reservation.id, note: startRecord(), markStarted: true, now: base)
        let worker = FakeWorker()
        let subject = try reconciler(directory, worker: worker)

        for unreadable in [PodcastCloudReconcileAnswer.unknown, .failed, .saved, .decodeFailed] {
            worker.answer(.findExecution, unreadable)
            guard case .blocked = await retry(subject) else { return XCTFail("\(unreadable) never releases") }
            let kept = try await entries(directory)
            XCTAssertEqual(kept.count, 1, "the worst case stays reserved for \(unreadable)")
            XCTAssertEqual(kept.first?.countedUSD, kept.first?.worstCaseUSD)
        }
        XCTAssertEqual(worker.modes, Array(repeating: .findExecution, count: 4))
        let asked = try XCTUnwrap(worker.asked.first)
        XCTAssertEqual(asked.requestID, requestID)
        XCTAssertEqual(asked.startedAt, base)

        worker.answer(.findExecution, .absent)
        guard case let .proceed(counts) = await retry(subject) else { return XCTFail("absence lets the retry go") }
        XCTAssertEqual(counts.released, 1)
        let after = try await entries(directory)
        XCTAssertTrue(after.isEmpty, "only a confirmed absence released the reservation")
    }

    func testFoundAdoptsTheNameWithZeroResubmitsAndARunningJobBlocksTheRetry() async throws {
        let directory = wiltedTemporaryDirectory("retry-found")
        let reservation = try await reserve(directory)
        try await WiltedCloudSpendLedger(directory: directory).annotate(
            id: reservation.id, note: startRecord(), markStarted: true, now: base)
        let worker = FakeWorker([.findExecution: .found(executionName: executionName), .reuseRequestID: .saved])
        let running = describe(finished: false, ended: false)
        let gcloud = FakeGcloud { $0.starts(with: ["run", "jobs", "executions", "describe"]) ? .ok(running) : .ok() }
        let subject = try reconciler(directory, worker: worker, gcloud: gcloud)

        guard case .blocked = await retry(subject) else { return XCTFail("a named running job is never resubmitted over") }
        let entry = try await firstEntry(directory)
        XCTAssertEqual(entry.executionName, executionName, "the name was adopted")
        XCTAssertFalse(entry.isSettled)
        XCTAssertEqual(worker.modes, [.findExecution])
        XCTAssertFalse(gcloud.calls.contains { $0.contains("execute") || $0.contains("cancel") },
                       "no submit and no cancel of a running job")

        // The same job, finished: it settles at its own seconds and the retry goes ahead.
        let finished = describe(finished: true)
        let done = FakeGcloud { $0.starts(with: ["run", "jobs", "executions", "describe"]) ? .ok(finished) : .ok() }
        guard case .proceed = await retry(try reconciler(directory, worker: worker, gcloud: done)) else {
            return XCTFail("a finished job no longer blocks")
        }
        let settled = try await firstEntry(directory)
        XCTAssertEqual(settled.seconds, 120)
        XCTAssertEqual(settled.succeeded, true)
        XCTAssertEqual(worker.modes, [.findExecution, .reuseRequestID],
                       "adopted once and never asked again; the paid result it left is then reused, not resubmitted")
    }

    func testAnotherEpisodesEntriesAreNeverTouched() async throws {
        let directory = wiltedTemporaryDirectory("retry-other-episode")
        let other = try await reserve(directory, episode: "ep-2")
        try await WiltedCloudSpendLedger(directory: directory).annotate(
            id: other.id, note: startRecord(), markStarted: true, now: base)
        let worker = FakeWorker([.findExecution: .absent])
        guard case .proceed = await retry(try reconciler(directory, worker: worker)) else { return XCTFail("nothing to do") }
        XCTAssertTrue(worker.asked.isEmpty)
        let kept = try await entries(directory)
        XCTAssertEqual(kept.count, 1)
    }

    // MARK: Paid results

    func testAStaleUnnamedSubmissionSurvivesUncertaintyAndItsRecoveredSuccessIsReused() async throws {
        let directory = wiltedTemporaryDirectory("retry-recoverable-relaunch")
        let reservation = try await reserve(directory)
        try await WiltedCloudSpendLedger(directory: directory).annotate(
            id: reservation.id, note: startRecord(), markStarted: true, now: base)
        let later = base.addingTimeInterval(TimeInterval(WiltedCloudPricing.taskTimeoutCapSeconds) + 7_200)
        let (url, _) = try writeConfig(directory)

        // 1. A relaunch past the legacy unnamed expiry keeps the result and the worst case.
        let storage = FakeGcloud()
        let launch = await WiltedCloudReconciler(
            directory: directory, configURL: url, runner: storage.runner,
            reservedBefore: later, now: { later }).reconcile()
        XCTAssertEqual(launch.deferred, 1)
        XCTAssertEqual(launch.settled, 0)
        XCTAssertEqual(storage.calls.filter { $0.starts(with: ["storage", "rm"]) }.map { $0[2] },
                       ["gs://wilted-test-bucket/in/\(requestID).raw"])
        let kept = try await firstEntry(directory, now: later)
        XCTAssertTrue(kept.isUnconfirmed)
        XCTAssertEqual(kept.countedUSD, reservation.worstCaseUSD, accuracy: 1e-9)
        XCTAssertNil(kept.succeeded)

        // 2. An uncertain lookup blocks the retry without releasing, erasing or duplicating it.
        let uncertain = FakeWorker([.findExecution: .unknown])
        let noGcloud = FakeGcloud()
        guard case .blocked = await retry(
            try reconciler(directory, worker: uncertain, gcloud: noGcloud, now: later)) else {
            return XCTFail("an unknown lookup keeps the retry blocked")
        }
        XCTAssertEqual(uncertain.modes, [.findExecution])
        XCTAssertTrue(noGcloud.calls.isEmpty)
        let afterUnknown = try await entries(directory, now: later)
        XCTAssertEqual(afterUnknown.count, 1)
        XCTAssertTrue(afterUnknown.first?.isUnconfirmed == true)
        XCTAssertNil(afterUnknown.first?.settledUSD)
        XCTAssertEqual(try XCTUnwrap(afterUnknown.first?.countedUSD), reservation.worstCaseUSD, accuracy: 1e-9)

        // 3. findExecution names it; the ended execution has success but no times, so it
        // settles at its worst case with its success flag kept for reuse.
        let foundWorker = FakeWorker([
            .findExecution: .found(executionName: executionName),
            .reuseRequestID: .failed,
        ])
        let describe = describeSucceededWithoutTimes()
        let gcloud = FakeGcloud { arguments in
            arguments.starts(with: ["run", "jobs", "executions", "describe"]) ? .ok(describe) : .ok()
        }
        guard case .blocked = await retry(
            try reconciler(directory, worker: foundWorker, gcloud: gcloud, now: later)) else {
            return XCTFail("a reuse still waiting blocks the retry")
        }
        XCTAssertEqual(foundWorker.modes, [.findExecution, .reuseRequestID])
        let paid = try await firstEntry(directory, now: later)
        XCTAssertEqual(paid.executionName, executionName)
        XCTAssertEqual(paid.succeeded, true)
        XCTAssertEqual(paid.settledUSD ?? 0, reservation.worstCaseUSD, accuracy: 1e-9)
        XCTAssertEqual(
            paid.seconds ?? 0, reservation.worstCaseUSD / WiltedCloudPricing.usdPerExecutionSecond, accuracy: 0.001)
        XCTAssertTrue(paid.isPaidUnsaved)
        XCTAssertEqual(gcloud.calls.filter { $0.starts(with: ["storage", "rm"]) }.map { $0[2] },
                       ["gs://wilted-test-bucket/in/\(requestID).raw"])

        // 4. A fresh retry reuses the matching paid result and makes no second reservation.
        let reuseWorker = FakeWorker([.reuseRequestID: .saved])
        guard case let .proceed(counts) = await retry(
            try reconciler(directory, worker: reuseWorker, now: later)) else {
            return XCTFail("the paid result is reusable")
        }
        XCTAssertEqual(counts.reused, 1)
        XCTAssertEqual(reuseWorker.modes, [.reuseRequestID])
        let after = try await entries(directory, now: later)
        XCTAssertEqual(after.count, 1, "no duplicate reservation")
        XCTAssertEqual(after.first?.saved, true)
        XCTAssertEqual(after.first?.settledUSD ?? 0, reservation.worstCaseUSD, accuracy: 1e-9)
        XCTAssertEqual(after.first?.sourceHash, sourceHash)
        XCTAssertEqual(after.first?.imageDigest, digest)
    }

    func testAPaidResultSurvivesALocalSaveFailureAndTheRetryReusesItWithZeroSecondSubmits() async throws {
        let directory = wiltedTemporaryDirectory("retry-paid")
        let reservation = try await paidUnsaved(directory)
        let worker = FakeWorker([.reuseRequestID: .saved])
        let gcloud = FakeGcloud()
        let subject = try reconciler(directory, worker: worker, gcloud: gcloud)

        let paid = try await firstEntry(directory)
        XCTAssertTrue(paid.isPaidUnsaved)
        XCTAssertEqual(paid.countedUSD, 120 * WiltedCloudPricing.usdPerExecutionSecond, accuracy: 1e-9)

        guard case let .proceed(counts) = await retry(subject) else { return XCTFail("reuse lets the retry go") }
        XCTAssertEqual(counts.reused, 1)
        XCTAssertEqual(worker.modes, [.reuseRequestID], "one reuse, no findExecution")
        let asked = try XCTUnwrap(worker.asked.first)
        XCTAssertEqual(asked.requestID, requestID)
        XCTAssertEqual(asked.sourceHash, sourceHash)
        XCTAssertEqual(asked.audioURL, audio)
        XCTAssertTrue(gcloud.calls.isEmpty, "the app itself makes no gcloud call, and never submits")
        let after = try await firstEntry(directory)
        XCTAssertEqual(after.id, reservation.id)
        XCTAssertEqual(after.saved, true)
        XCTAssertEqual(after.settledUSD, paid.settledUSD, "the settled cost is unchanged")

        // Done once: a later retry asks nothing.
        guard case .proceed = await retry(subject) else { return XCTFail("nothing left") }
        XCTAssertEqual(worker.modes, [.reuseRequestID])
    }

    func testAPaidResultForAnotherSourceOrImageIsLeftAlone() async throws {
        let directory = wiltedTemporaryDirectory("retry-paid-mismatch")
        _ = try await paidUnsaved(directory)
        let worker = FakeWorker([.reuseRequestID: .saved])
        let subject = try reconciler(directory, worker: worker)
        _ = await subject.reconcile(episodeID: "ep-1", sourceHash: "sha256:other", audioURL: audio, imageDigest: digest)
        _ = await subject.reconcile(
            episodeID: "ep-1", sourceHash: sourceHash, audioURL: audio, imageDigest: "sha256:" + String(repeating: "b", count: 64))
        _ = await subject.reconcile(episodeID: "ep-1", sourceHash: nil, audioURL: nil, imageDigest: digest)
        XCTAssertTrue(worker.asked.isEmpty)
        let kept = try await firstEntry(directory)
        XCTAssertNotEqual(kept.saved, true)
    }

    func testAResultThatCannotBeReusedIsSetAsideAndAFailedReuseBlocks() async throws {
        let directory = wiltedTemporaryDirectory("retry-paid-gone")
        _ = try await paidUnsaved(directory)
        let worker = FakeWorker([.reuseRequestID: .failed])
        let subject = try reconciler(directory, worker: worker)
        guard case .blocked = await retry(subject) else { return XCTFail("an unrecoverable failure waits") }
        let waiting = try await firstEntry(directory)
        XCTAssertTrue(waiting.isPaidUnsaved, "the paid result stays for the next try")

        worker.answer(.reuseRequestID, .resultMissing)
        guard case let .proceed(counts) = await retry(subject) else { return XCTFail("a gone result lets a fresh run go") }
        XCTAssertEqual(counts.abandoned, 1)
        let after = try await firstEntry(directory)
        XCTAssertFalse(after.isPaidUnsaved)
    }

    func testADecodeFailureIsNeverACloudFault() async throws {
        let directory = wiltedTemporaryDirectory("retry-decode")
        // 1. The reuse could not decode the audio again: not blocked, not marked, nothing counted.
        _ = try await paidUnsaved(directory)
        let worker = FakeWorker([.reuseRequestID: .decodeFailed])
        guard case let .proceed(counts) = await retry(try reconciler(directory, worker: worker)) else {
            return XCTFail("a decode failure is not a Cloud fault")
        }
        XCTAssertEqual(counts, WiltedCloudRetryReconciler.Counts())
        let kept = try await firstEntry(directory)
        XCTAssertTrue(kept.isPaidUnsaved)
        // 2. A run that failed decoding never reached Cloud, so its reservation is released.
        let other = wiltedTemporaryDirectory("retry-decode-run")
        let reservation = try await reserve(other)
        _ = await WiltedCloudSpendAdmission.conclude(
            reservation, directory: other, progress: [(stage: "pipeline.start", detail: "x")], now: base)
        let remaining = try await entries(other)
        XCTAssertTrue(remaining.isEmpty)
    }

    // MARK: Admission, under the lock

    func testAdmissionRunsTheReconcileAndABlockedRetryReservesNothing() async throws {
        let directory = wiltedTemporaryDirectory("retry-admission")
        let feedURL = try XCTUnwrap(URL(string: "https://example.test/retry.xml"))
        let enclosure = try XCTUnwrap(URL(string: "https://example.test/retry.mp3"))
        let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let itemID = try ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: "retry", enclosureURL: enclosure)
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(feed: PodcastFeed(itemID: feedID, canonicalURL: feedURL, title: "Cloud", createdAt: created))
                try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
                try await WiltedMacModelTests.addDownloadedUnpreparedEpisode(
                    itemID, guid: "retry", feedID: feedID, feedURL: feedURL, enclosureURL: enclosure,
                    publishedAt: created.date, directory: directory, store: store, created: created)
                return store
            },
            preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        let (_, config) = try writeConfig(model.cloudTranscriptionConfigURL.deletingLastPathComponent())
        await model.selectTranscriptionModel(.cloud)
        let policy = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable, transcriptionModel: .cloud, cloudTranscription: config, removeAds: true)
        let episode = try XCTUnwrap(model.episodes.first { $0.id == itemID.rawValue })
        let state = model.libraryURL.deletingLastPathComponent()

        let blocker = WiltedCloudRetryReconciler(
            directory: state, configURL: model.cloudTranscriptionConfigURL, gcloud: FakeGcloud().runner,
            ask: { _ in .unknown }, cloud: config)
        let earlier = try await WiltedCloudSpendLedger(directory: state).reserve(
            episodeID: episode.id, windowOpening: nil, duration: 3_600,
            caps: WiltedCloudSpendCaps(perThirtyDaysUSD: 5), now: Date().addingTimeInterval(-60))
        try await WiltedCloudSpendLedger(directory: state).annotate(
            id: earlier.id, note: startRecord(), markStarted: true, now: Date().addingTimeInterval(-50))

        do {
            _ = try await model.admitCloudSpend(policy: policy, episode: episode, opening: nil, retryReconciler: blocker)
            XCTFail("the unconfirmed earlier job blocks the retry")
        } catch let blocked as WiltedCloudRetryBlocked {
            XCTAssertFalse(blocked.reason.isEmpty)
        }
        let kept = try await WiltedCloudSpendLedger(directory: state).entries()
        XCTAssertEqual(kept.map(\.id), [earlier.id], "no new reservation was made")
        XCTAssertEqual(WiltedMacModel.preparationFailureCause(for: WiltedCloudRetryBlocked()), WiltedCloudRetryBlocked.cause)

        let clear = WiltedCloudRetryReconciler(
            directory: state, configURL: model.cloudTranscriptionConfigURL, gcloud: FakeGcloud().runner,
            ask: { _ in .absent }, cloud: config)
        let reservation = try await model.admitCloudSpend(
            policy: policy, episode: episode, opening: nil, retryReconciler: clear)
        XCTAssertNotNil(reservation)
        let after = try await WiltedCloudSpendLedger(directory: state).entries()
        XCTAssertEqual(after.count, 1, "the confirmed-absent reservation was released and a new one made")
        XCTAssertNotEqual(after.first?.id, earlier.id)

        // Without the lock no reconcile and no reservation happens.
        do {
            _ = try await model.admitCloudSpend(
                policy: policy, episode: episode, opening: nil, holdsJobLock: false, retryReconciler: clear)
            XCTFail("a Cloud run never reconciles or reserves without the job lock")
        } catch is WiltedCloudJobBusy {}
    }
}

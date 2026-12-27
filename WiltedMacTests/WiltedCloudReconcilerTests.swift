import Foundation
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

/// Relaunch reconciliation and the Cloud side of Quit. Fake gcloud runners and
/// temporary directories only: no network, no real gcloud, no real Application
/// Support and no `UserDefaults.standard`.
@MainActor
final class WiltedCloudReconcilerTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)
    private let digest = "sha256:" + String(repeating: "a", count: 64)
    private let requestID = "123e4567-e89b-42d3-a456-426614174000"
    private let sourceHash = "sha256:source-one"
    private let rate = WiltedCloudPricing.usdPerExecutionSecond

    /// Records every call and answers from a closure.
    private final class FakeGcloud: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [[String]] = []
        private let answer: @Sendable ([String]) -> WiltedGcloudResponse
        init(_ answer: @escaping @Sendable ([String]) -> WiltedGcloudResponse) { self.answer = answer }
        var calls: [[String]] { lock.withLock { recorded } }
        var runner: WiltedGcloudRunner {
            { [self] arguments, _ in
                lock.withLock { recorded.append(arguments) }
                return answer(arguments)
            }
        }
        func called(_ words: [String]) -> Bool { calls.contains { $0.starts(with: words) } }
    }

    private func writeConfig(_ directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let object: [String: Any] = [
            "version": 1, "project": "wilted-test-proj", "region": "us-central1", "bucket": "wilted-test-bucket",
            "repository": "wilted-transcription", "job": "wilted-transcription",
            "serviceAccount": "wilted-transcription@wilted-test-proj.iam.gserviceaccount.com",
            "imageDigest": digest,
        ]
        let url = directory.appendingPathComponent(PodcastCloudTranscriptionConfig.fileName)
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]))
        return url
    }

    private func execution(
        running: Bool, start: Date, end: Date? = nil, args: Bool = true, runningFlag: String = "Unknown"
    ) -> String {
        let iso = ISO8601DateFormatter()
        var status: [String: Any] = ["startTime": iso.string(from: start).replacingOccurrences(of: "Z", with: ".000000Z")]
        if let end { status["completionTime"] = iso.string(from: end) }
        status["conditions"] = [["type": "Completed", "status": running ? runningFlag : "True"]]
        var root: [String: Any] = ["metadata": ["name": "wilted-transcription-abc12"], "status": status]
        if args {
            root["spec"] = ["template": ["spec": ["containers": [["args": [requestID, "sha", "1", "2.0"]]]]]]
        }
        return String(decoding: (try? JSONSerialization.data(withJSONObject: root)) ?? Data(), as: UTF8.self)
    }

    private func reserve(
        _ directory: URL, episode: String = "ep-1", opening: Date? = nil, at date: Date? = nil,
        job: Bool = true, name: String? = "wilted-transcription-abc12", requestID: String? = nil,
        sourceHash: String? = nil, imageDigest: String? = nil
    ) async throws -> WiltedCloudSpendReservation {
        let ledger = WiltedCloudSpendLedger(directory: directory)
        let reservation = try await ledger.reserve(
            episodeID: episode, windowOpening: opening, duration: 3_600,
            caps: WiltedCloudSpendCaps(perThirtyDaysUSD: 5), now: date ?? base)
        if job {
            try await ledger.noteJob(
                episodeID: episode, executionName: name, requestID: requestID,
                sourceHash: sourceHash, imageDigest: imageDigest, now: date ?? base)
        }
        return reservation
    }

    private func reconciler(
        _ directory: URL, _ fake: FakeGcloud, config: Bool = true, now: Date? = nil,
        before: Date? = nil, live: Set<String> = []
    ) throws -> WiltedCloudReconciler {
        let url = config ? try writeConfig(directory) : directory.appendingPathComponent("absent.json")
        let moment = now ?? base.addingTimeInterval(70)
        return WiltedCloudReconciler(
            directory: directory, configURL: url, runner: fake.runner,
            reservedBefore: before ?? base.addingTimeInterval(50), liveEpisodeIDs: live, now: { moment })
    }

    private func entry(_ directory: URL, now: Date? = nil) async throws -> WiltedCloudSpendEntry? {
        try await WiltedCloudSpendLedger(directory: directory)
            .entries(now: now ?? base.addingTimeInterval(70)).first
    }

    // MARK: Relaunch

    func testRelaunchCancelsARunningExecutionSettlesItsCostAndDeletesItsObjects() async throws {
        let directory = wiltedTemporaryDirectory("reconcile-running")
        let opening = base.addingTimeInterval(-3_600)
        _ = try await reserve(directory, opening: opening, requestID: requestID)
        let started = base.addingTimeInterval(10)
        let describe = execution(running: true, start: started)
        let fake = FakeGcloud { arguments in
            arguments.starts(with: ["run", "jobs", "executions", "describe"]) ? .ok(describe) : .ok()
        }
        let outcome = await (try reconciler(directory, fake)).reconcile()

        XCTAssertEqual(outcome.cancelled, 1)
        XCTAssertEqual(outcome.settled, 1)
        XCTAssertEqual(outcome.objectsDeleted, 2)
        XCTAssertTrue(fake.called(["run", "jobs", "executions", "cancel", "wilted-transcription-abc12"]))
        let removed = fake.calls.filter { $0.starts(with: ["storage", "rm"]) }.map { $0[2] }
        XCTAssertEqual(Set(removed), [
            "gs://wilted-test-bucket/in/\(requestID).raw", "gs://wilted-test-bucket/out/\(requestID).json",
        ])
        let found = try await entry(directory)
        let settled = try XCTUnwrap(found)
        XCTAssertEqual(try XCTUnwrap(settled.seconds), 60, accuracy: 0.001, "from the start time to the cancel")
        XCTAssertEqual(try XCTUnwrap(settled.settledUSD), 60 * rate, accuracy: 1e-9)
        XCTAssertEqual(settled.executionName, "wilted-transcription-abc12")

        let window = try XCTUnwrap(try WiltedWindowLedger(directory: directory).current(opening: opening))
        let episode = try XCTUnwrap(window.episodes.first { $0.itemID == "ep-1" })
        XCTAssertEqual(episode.outcome, .abandoned)
        XCTAssertEqual(episode.failureReason, "quit")
        XCTAssertEqual(try XCTUnwrap(episode.cloudExecutionSeconds), 60, accuracy: 0.001)
    }

    /// Live run 2026-12-21: the cancel command took over 15 s, was cut off, and the job stayed unsettled.
    func testACancelThatTakesTwentySecondsIsWaitedForAndSettled() async throws {
        let directory = wiltedTemporaryDirectory("reconcile-slow-cancel")
        _ = try await reserve(directory, requestID: requestID)
        let describe = execution(running: true, start: base.addingTimeInterval(10))
        let moment = base.addingTimeInterval(70)
        let outcome = await WiltedCloudReconciler(
            directory: directory, configURL: try writeConfig(directory),
            runner: { arguments, timeout in
                if arguments.starts(with: ["run", "jobs", "executions", "describe"]) { return .ok(describe) }
                if arguments.starts(with: ["run", "jobs", "executions", "cancel"]), timeout < 20 { return .timedOut }
                return .ok()
            },
            reservedBefore: base.addingTimeInterval(50), now: { moment }).reconcile()
        XCTAssertEqual(outcome.cancelled, 1)
        XCTAssertEqual(outcome.settled, 1)
        XCTAssertEqual(outcome.deferred, 0)
    }

    func testARunningExecutionReportingCompletedFalseIsStillCancelled() async throws {
        let directory = wiltedTemporaryDirectory("reconcile-running-false")
        _ = try await reserve(directory, requestID: requestID)
        let describe = execution(running: true, start: base.addingTimeInterval(10), runningFlag: "False")
        let fake = FakeGcloud { $0.starts(with: ["run", "jobs", "executions", "describe"]) ? .ok(describe) : .ok() }
        let outcome = await (try reconciler(directory, fake)).reconcile()
        XCTAssertEqual(outcome.cancelled, 1, "no completion time means it may still run")
        XCTAssertEqual(outcome.settled, 1)
    }

    func testAnEndedExecutionWhoseCancelFailsIsSettledNotDeferred() async throws {
        let directory = wiltedTemporaryDirectory("reconcile-ended-false")
        _ = try await reserve(directory, requestID: requestID)
        let describe = execution(running: true, start: base.addingTimeInterval(10), runningFlag: "False")
        let fake = FakeGcloud { arguments in
            if arguments.starts(with: ["run", "jobs", "executions", "describe"]) { return .ok(describe) }
            if arguments.starts(with: ["run", "jobs", "executions", "cancel"]) { return .failure("ERROR: already finished") }
            return .ok()
        }
        let outcome = await (try reconciler(directory, fake)).reconcile()
        XCTAssertEqual(outcome.deferred, 0)
        XCTAssertEqual(outcome.objectsDeleted, 2)
        let found = try await entry(directory)
        XCTAssertNotNil(found?.settledUSD, "Completed=False with nothing to cancel has ended")
    }

    func testAnUnnamedStartedJobIsSettledAtWorstCaseOnceItMustHaveEnded() async throws {
        let directory = wiltedTemporaryDirectory("reconcile-unnamed")
        let reservation = try await reserve(directory, name: nil, requestID: requestID)
        let fake = FakeGcloud { _ in .ok() }
        var outcome = await (try reconciler(directory, fake)).reconcile()
        XCTAssertEqual(outcome.deferred, 1, "too recent: it may still run")
        XCTAssertTrue(fake.calls.isEmpty)

        let later = base.addingTimeInterval(TimeInterval(WiltedCloudPricing.taskTimeoutCapSeconds) + 7_200)
        outcome = await (try reconciler(directory, fake, now: later)).reconcile()
        XCTAssertEqual(outcome.settled, 1)
        XCTAssertEqual(outcome.objectsDeleted, 2)
        XCTAssertFalse(fake.called(["run", "jobs", "executions", "cancel"]))
        let found = try await WiltedCloudSpendLedger(directory: directory).entries(now: later).first
        XCTAssertEqual(try XCTUnwrap(found?.settledUSD), reservation.worstCaseUSD, accuracy: 1e-9)
    }

    func testAStaleUnnamedJobWithAReusableIdentityKeepsItsResultAndWorstCase() async throws {
        let directory = wiltedTemporaryDirectory("reconcile-recoverable-unnamed")
        let reservation = try await reserve(
            directory, name: nil, requestID: requestID, sourceHash: sourceHash, imageDigest: digest)
        let fake = FakeGcloud { _ in .ok() }
        let later = base.addingTimeInterval(TimeInterval(WiltedCloudPricing.taskTimeoutCapSeconds) + 7_200)
        var outcome = await (try reconciler(directory, fake, now: later)).reconcile()
        XCTAssertEqual(outcome.deferred, 1)
        XCTAssertEqual(outcome.settled, 0)
        XCTAssertEqual(outcome.objectsDeleted, 1, "only the input is cleaned up")
        XCTAssertEqual(removedObjects(fake), ["gs://wilted-test-bucket/in/\(requestID).raw"],
                       "the recoverable result stays")
        XCTAssertTrue(fake.calls.allSatisfy { $0.starts(with: ["storage", "rm"]) })
        let recorded = try await entry(directory, now: later)
        let kept = try XCTUnwrap(recorded)
        XCTAssertNil(kept.settledUSD, "the job stays open for find-before-retry")
        XCTAssertEqual(kept.countedUSD, reservation.worstCaseUSD, accuracy: 1e-9)
        XCTAssertTrue(kept.isUnconfirmed)
        XCTAssertNil(kept.succeeded, "an unknown job is never called succeeded")

        outcome = await (try reconciler(directory, fake, now: later.addingTimeInterval(60))).reconcile()
        XCTAssertEqual(outcome.deferred, 1)
        XCTAssertEqual(outcome.settled, 0, "age alone never settles a still-identifiable submission")
        XCTAssertFalse(fake.called(["storage", "rm", "gs://wilted-test-bucket/out/\(requestID).json"]))
    }

    func testAnUnnamedJobWithoutAReusableIdentityStillExpiresAtWorstCase() async throws {
        let directory = wiltedTemporaryDirectory("reconcile-unnamed-partial-identity")
        let reservation = try await reserve(
            directory, name: nil, requestID: requestID, sourceHash: sourceHash, imageDigest: nil)
        let fake = FakeGcloud { _ in .ok() }
        let later = base.addingTimeInterval(TimeInterval(WiltedCloudPricing.taskTimeoutCapSeconds) + 7_200)
        let outcome = await (try reconciler(directory, fake, now: later)).reconcile()
        XCTAssertEqual(outcome.settled, 1)
        XCTAssertEqual(outcome.objectsDeleted, 2)
        XCTAssertEqual(removedObjects(fake), [
            "gs://wilted-test-bucket/in/\(requestID).raw", "gs://wilted-test-bucket/out/\(requestID).json",
        ])
        let recorded = try await entry(directory, now: later)
        let settled = try XCTUnwrap(recorded)
        XCTAssertEqual(try XCTUnwrap(settled.settledUSD), reservation.worstCaseUSD, accuracy: 1e-9)
        XCTAssertNil(settled.succeeded, "an unknown job is never called succeeded")
    }

    func testAFinishedExecutionIsSettledFromItsOwnTimesWithoutACancel() async throws {
        let directory = wiltedTemporaryDirectory("reconcile-finished")
        _ = try await reserve(directory)
        let describe = execution(running: false, start: base.addingTimeInterval(5), end: base.addingTimeInterval(95))
        let fake = FakeGcloud { $0.starts(with: ["run", "jobs", "executions", "describe"]) ? .ok(describe) : .ok() }
        // The request ID was never recorded; it is read from the execution's arguments.
        let outcome = await (try reconciler(directory, fake, now: base.addingTimeInterval(500))).reconcile()

        XCTAssertEqual(outcome.cancelled, 0)
        XCTAssertEqual(outcome.settled, 1)
        XCTAssertFalse(fake.called(["run", "jobs", "executions", "cancel"]), "a finished job is never cancelled")
        XCTAssertTrue(fake.calls.contains { $0.starts(with: ["storage", "rm"]) && $0.contains { $0.hasSuffix("\(requestID).raw") } })
        let found = try await entry(directory)
        let settled = try XCTUnwrap(found)
        XCTAssertEqual(try XCTUnwrap(settled.seconds), 90, accuracy: 0.001)
    }

    func testAReservationWithNoStartedJobIsReleasedWithoutAnyGcloudCall() async throws {
        let directory = wiltedTemporaryDirectory("reconcile-never-started")
        _ = try await reserve(directory, job: false)
        let fake = FakeGcloud { _ in .ok() }
        let outcome = await (try reconciler(directory, fake)).reconcile()

        XCTAssertEqual(outcome.released, 1)
        XCTAssertTrue(fake.calls.isEmpty)
        let remaining = try await WiltedCloudSpendLedger(directory: directory).entries(now: base.addingTimeInterval(70))
        XCTAssertTrue(remaining.isEmpty)
    }

    func testAMissingGcloudLeavesTheReservationAtWorstCaseAndStillReleasesTheUnstartedOne() async throws {
        let directory = wiltedTemporaryDirectory("reconcile-no-gcloud")
        let started = try await reserve(directory, episode: "ep-started")
        _ = try await reserve(directory, episode: "ep-unstarted", job: false)
        let fake = FakeGcloud { _ in .notInstalled }
        let outcome = await (try reconciler(directory, fake)).reconcile()

        XCTAssertEqual(outcome.deferred, 1)
        XCTAssertEqual(outcome.released, 1)
        let remaining = try await WiltedCloudSpendLedger(directory: directory).entries(now: base.addingTimeInterval(70))
        XCTAssertEqual(remaining.map(\.id), [started.id])
        XCTAssertNil(remaining.first?.settledUSD)
        XCTAssertEqual(remaining.first?.countedUSD, started.worstCaseUSD, "still counted at its worst case")
    }

    func testAnInvalidConfigurationLeavesReservationsAtWorstCaseWithoutCallingGcloud() async throws {
        let directory = wiltedTemporaryDirectory("reconcile-no-config")
        _ = try await reserve(directory)
        let fake = FakeGcloud { _ in .ok() }
        let outcome = await (try reconciler(directory, fake, config: false)).reconcile()
        XCTAssertEqual(outcome.deferred, 1)
        XCTAssertTrue(fake.calls.isEmpty)
        let left = try await entry(directory)
        XCTAssertNil(left?.settledUSD)
    }

    func testAFailedCancelOrDescribeLeavesTheReservationForTheNextLaunch() async throws {
        let directory = wiltedTemporaryDirectory("reconcile-failures")
        _ = try await reserve(directory)
        let describe = execution(running: true, start: base.addingTimeInterval(10))
        let cancelFails = FakeGcloud { arguments in
            if arguments.starts(with: ["run", "jobs", "executions", "describe"]) { return .ok(describe) }
            return .failure("ERROR: (gcloud) The request timed out")
        }
        var outcome = await (try reconciler(directory, cancelFails)).reconcile()
        XCTAssertEqual(outcome.deferred, 1)
        XCTAssertEqual(outcome.settled, 0)
        XCTAssertFalse(cancelFails.called(["storage", "rm"]), "a job that may still run keeps its input")

        let timesOut = FakeGcloud { _ in .timedOut }
        outcome = await (try reconciler(directory, timesOut)).reconcile()
        XCTAssertEqual(outcome.deferred, 1)
        let left = try await entry(directory)
        XCTAssertNil(left?.settledUSD)
    }

    func testLiveAndNewReservationsAreNeverReconciled() async throws {
        let directory = wiltedTemporaryDirectory("reconcile-live")
        _ = try await reserve(directory, episode: "ep-live", job: false)
        _ = try await reserve(directory, episode: "ep-new", at: base.addingTimeInterval(60), job: false)
        let fake = FakeGcloud { _ in .ok() }
        let outcome = await (try reconciler(directory, fake, live: ["ep-live"])).reconcile()
        XCTAssertEqual(outcome, WiltedCloudReconciler.Outcome())
        let count = try await WiltedCloudSpendLedger(directory: directory).entries(now: base.addingTimeInterval(70)).count
        XCTAssertEqual(count, 2)
    }

    func testAStatusLineNeverCarriesAConfigurationValue() async throws {
        let directory = wiltedTemporaryDirectory("reconcile-status")
        _ = try await reserve(directory)
        let describe = execution(running: true, start: base)
        let fake = FakeGcloud { $0.starts(with: ["run", "jobs", "executions", "describe"]) ? .ok(describe) : .ok() }
        let lines = LockedLines()
        let url = try writeConfig(directory)
        let moment = base.addingTimeInterval(70)
        let reconciler = WiltedCloudReconciler(
            directory: directory, configURL: url, runner: fake.runner,
            reservedBefore: base.addingTimeInterval(50), status: { lines.append($0) },
            now: { moment })
        await reconciler.reconcile()
        XCTAssertFalse(lines.values.isEmpty)
        for line in lines.values {
            for secret in ["wilted-test", "us-central1", requestID, "wilted-transcription"] {
                XCTAssertFalse(line.contains(secret), "status line leaked a value: \(line)")
            }
        }
    }

    // MARK: A paid result is kept until it is saved

    /// A finished execution's description that also reports one succeeded task.
    private func succeededExecution() -> String {
        let iso = ISO8601DateFormatter()
        let root: [String: Any] = [
            "metadata": ["name": "wilted-transcription-abc12"],
            "status": [
                "startTime": iso.string(from: base.addingTimeInterval(10)),
                "completionTime": iso.string(from: base.addingTimeInterval(130)),
                "conditions": [["type": "Completed", "status": "True"]], "succeededCount": 1,
            ],
        ]
        return String(decoding: (try? JSONSerialization.data(withJSONObject: root)) ?? Data(), as: UTF8.self)
    }

    private func succeededExecutionWithoutTimes() -> String {
        let root: [String: Any] = [
            "metadata": ["name": "wilted-transcription-abc12"],
            "status": [
                "conditions": [["type": "Completed", "status": "True"]], "succeededCount": 1,
            ],
        ]
        return String(decoding: (try? JSONSerialization.data(withJSONObject: root)) ?? Data(), as: UTF8.self)
    }

    private func removedObjects(_ fake: FakeGcloud) -> Set<String> {
        Set(fake.calls.filter { $0.starts(with: ["storage", "rm"]) }.map { $0[2] })
    }

    func testASucceededExecutionWithoutTimesSettlesAtWorstCaseButKeepsItsSuccess() async throws {
        let directory = wiltedTemporaryDirectory("reconcile-succeeded-no-times")
        let reservation = try await reserve(
            directory, requestID: requestID, sourceHash: sourceHash, imageDigest: digest)
        let describe = succeededExecutionWithoutTimes()
        let fake = FakeGcloud { $0.starts(with: ["run", "jobs", "executions", "describe"]) ? .ok(describe) : .ok() }
        let outcome = await (try reconciler(directory, fake)).reconcile()
        XCTAssertEqual(outcome.settled, 1)
        XCTAssertEqual(outcome.deferred, 0)
        let recorded = try await entry(directory)
        let settled = try XCTUnwrap(recorded)
        XCTAssertEqual(try XCTUnwrap(settled.settledUSD), reservation.worstCaseUSD, accuracy: 1e-9)
        XCTAssertEqual(
            try XCTUnwrap(settled.seconds), reservation.worstCaseUSD / rate, accuracy: 0.001,
            "missing times still count at the worst case")
        XCTAssertEqual(settled.succeeded, true, "the success flag survives the worst-case settlement")
        XCTAssertEqual(settled.isPaidUnsaved, true)
        XCTAssertEqual(removedObjects(fake), ["gs://wilted-test-bucket/in/\(requestID).raw"])
    }

    func testAnAmbiguousDescribeKeepsARecoverableResultAndItsWorstCase() async throws {
        let directory = wiltedTemporaryDirectory("reconcile-ambiguous-describe")
        let reservation = try await reserve(
            directory, requestID: requestID, sourceHash: sourceHash, imageDigest: digest)
        let fake = FakeGcloud { arguments in
            if arguments.starts(with: ["run", "jobs", "executions", "describe"]) {
                return .failure("ERROR: (gcloud.run.jobs.executions.describe) NOT_FOUND: resource not found")
            }
            return .ok()
        }
        let outcome = await (try reconciler(directory, fake)).reconcile()
        XCTAssertEqual(outcome.deferred, 1)
        XCTAssertEqual(outcome.settled, 0)
        XCTAssertEqual(removedObjects(fake), ["gs://wilted-test-bucket/in/\(requestID).raw"])
        let recorded = try await entry(directory)
        let kept = try XCTUnwrap(recorded)
        XCTAssertNil(kept.settledUSD, "an ambiguous lookup cannot cost or close the job")
        XCTAssertEqual(kept.countedUSD, reservation.worstCaseUSD, accuracy: 1e-9)
        XCTAssertNil(kept.succeeded, "an unknown job is never called succeeded")
        XCTAssertFalse(fake.called(["run", "jobs", "executions", "cancel"]))
    }

    func testAnAmbiguousDescribeStillCleansUpAnOlderEntryWithoutReusableIdentity() async throws {
        let directory = wiltedTemporaryDirectory("reconcile-ambiguous-describe-legacy")
        _ = try await reserve(directory, requestID: requestID)
        let fake = FakeGcloud { arguments in
            if arguments.starts(with: ["run", "jobs", "executions", "describe"]) {
                return .failure("ERROR: (gcloud.run.jobs.executions.describe) NOT_FOUND: resource not found")
            }
            return .ok()
        }
        let outcome = await (try reconciler(directory, fake)).reconcile()
        XCTAssertEqual(outcome.deferred, 1)
        XCTAssertEqual(removedObjects(fake), [
            "gs://wilted-test-bucket/in/\(requestID).raw", "gs://wilted-test-bucket/out/\(requestID).json",
        ])
        let recorded = try await entry(directory)
        let kept = try XCTUnwrap(recorded)
        XCTAssertNil(kept.settledUSD)
        XCTAssertNil(kept.succeeded)
    }

    func testRelaunchKeepsASucceededExecutionsResultAndDeletesOnlyItsInput() async throws {
        let directory = wiltedTemporaryDirectory("reconcile-keep-paid")
        _ = try await reserve(directory, requestID: requestID)
        let describe = succeededExecution()
        let fake = FakeGcloud { $0.starts(with: ["run", "jobs", "executions", "describe"]) ? .ok(describe) : .ok() }
        let outcome = await (try reconciler(directory, fake)).reconcile()
        XCTAssertEqual(outcome.settled, 1)
        XCTAssertEqual(removedObjects(fake), ["gs://wilted-test-bucket/in/\(requestID).raw"],
                       "the paid, unsaved result stays for a retry to reuse")
        let settled = try await entry(directory)
        XCTAssertEqual(settled?.succeeded, true)
        XCTAssertEqual(settled?.isPaidUnsaved, true)
    }

    func testRelaunchDeletesTheResultOnceTheTranscriptWasSavedAndForAFailedExecution() async throws {
        let saved = wiltedTemporaryDirectory("reconcile-saved")
        _ = try await reserve(saved, requestID: requestID)
        let savedEntry = try await entry(saved)
        try await WiltedCloudSpendLedger(directory: saved).annotate(
            id: try XCTUnwrap(savedEntry?.id), note: WiltedCloudJobNote(executionName: nil, requestID: nil, saved: true))
        let describe = succeededExecution()
        let fakeSaved = FakeGcloud { $0.starts(with: ["run", "jobs", "executions", "describe"]) ? .ok(describe) : .ok() }
        _ = await (try reconciler(saved, fakeSaved)).reconcile()
        XCTAssertEqual(removedObjects(fakeSaved), [
            "gs://wilted-test-bucket/in/\(requestID).raw", "gs://wilted-test-bucket/out/\(requestID).json",
        ])

        let failed = wiltedTemporaryDirectory("reconcile-failed")
        _ = try await reserve(failed, requestID: requestID)
        let ended = execution(running: false, start: base.addingTimeInterval(10), end: base.addingTimeInterval(70))
        let fakeFailed = FakeGcloud { $0.starts(with: ["run", "jobs", "executions", "describe"]) ? .ok(ended) : .ok() }
        _ = await (try reconciler(failed, fakeFailed)).reconcile()
        XCTAssertEqual(removedObjects(fakeFailed).count, 2, "no succeeded task means no paid result to keep")
    }

    func testTheRetryPassSettlesAnEndedJobButNeverCancelsOneThatRuns() async throws {
        let directory = wiltedTemporaryDirectory("reconcile-no-cancel")
        _ = try await reserve(directory, requestID: requestID)
        let running = execution(running: true, start: base.addingTimeInterval(10))
        let fake = FakeGcloud { $0.starts(with: ["run", "jobs", "executions", "describe"]) ? .ok(running) : .ok() }
        let url = try writeConfig(directory)
        let moment = base.addingTimeInterval(70)
        let outcome = await WiltedCloudReconciler(
            directory: directory, configURL: url, runner: fake.runner, reservedBefore: moment,
            onlyEpisodeID: "ep-1", cancelsRunning: false, now: { moment }).reconcile()
        XCTAssertEqual(outcome.cancelled, 0)
        XCTAssertEqual(outcome.deferred, 1)
        XCTAssertFalse(fake.called(["run", "jobs", "executions", "cancel"]))
        let kept = try await entry(directory)
        XCTAssertNil(kept?.settledUSD)
    }

    // MARK: Ledger records the execution

    func testLedgerRecordsTheExecutionOnTheUnsettledReservationAndOnlyFillsBlanks() async throws {
        let directory = wiltedTemporaryDirectory("reconcile-note")
        let ledger = WiltedCloudSpendLedger(directory: directory)
        _ = try await reserve(directory, job: false)
        var current = try await entry(directory)
        XCTAssertNil(current?.jobStartedAt)

        let start = try XCTUnwrap(WiltedCloudJobNote.parse(stage: "cloud.run", detail: "starting job wilted-transcription"))
        XCTAssertNil(start.executionName, "the start line names no execution")
        try await ledger.noteJob(episodeID: "ep-1", executionName: start.executionName, requestID: nil, now: base)
        current = try await entry(directory)
        XCTAssertEqual(current?.jobStartedAt, base)
        XCTAssertNil(current?.executionName)

        let poll = try XCTUnwrap(WiltedCloudJobNote.parse(stage: "cloud.run", detail: "wilted-transcription-abc12 running for 30s"))
        XCTAssertNil(poll.executionName, "the free-text poll line is no longer parsed")
        let submitted = try XCTUnwrap(WiltedCloudJobNote.parse(
            stage: "cloud.submitted", detail: "job submitted",
            executionName: "wilted-transcription-abc12", requestID: requestID))
        XCTAssertEqual(submitted.requestID, requestID)
        try await ledger.noteJob(episodeID: "ep-1", executionName: submitted.executionName, now: base.addingTimeInterval(30))
        try await ledger.noteJob(episodeID: "ep-1", executionName: "other-name", now: base.addingTimeInterval(60))
        current = try await entry(directory)
        XCTAssertEqual(current?.executionName, "wilted-transcription-abc12")
        XCTAssertEqual(current?.jobStartedAt, base, "the first sighting is kept")

        let report = try XCTUnwrap(WiltedCloudJobNote.parse(
            stage: "cloud.execution",
            detail: #"{"executionName":"wilted-transcription-abc12","seconds":42,"requestID":"\#(requestID)"}"#))
        try await ledger.noteJob(episodeID: "ep-1", executionName: report.executionName, requestID: report.requestID)
        current = try await entry(directory)
        XCTAssertEqual(current?.requestID, requestID)
        XCTAssertNil(current?.settledUSD, "noting a job never settles it")

        XCTAssertNil(WiltedCloudJobNote.parse(stage: "cloud.upload", detail: "123 bytes"))
        XCTAssertNil(WiltedCloudJobNote.parse(stage: "cloud.submitted", detail: "x", executionName: "-bad")?.executionName)
        XCTAssertNil(WiltedCloudJobNote.parse(stage: "cloud.submitted", detail: "x", requestID: "not-an-id")?.requestID)
        XCTAssertNil(WiltedCloudJobNote.parse(stage: "cloud.execution", detail: "not json"))
    }

    func testAJournalWithAStartedJobButNoReportKeepsWorstCaseAndRecordsTheExecution() async throws {
        let directory = wiltedTemporaryDirectory("reconcile-conclude")
        let reservation = try await reserve(directory, job: false)
        let report = await WiltedCloudSpendAdmission.conclude(
            reservation, directory: directory,
            progress: [("cloud.run", "starting job x"), ("cloud.submitted", "job submitted")],
            notes: [WiltedCloudJobNote(executionName: "wilted-transcription-abc12", requestID: nil)],
            now: base.addingTimeInterval(30))
        XCTAssertNil(report)
        let current = try await entry(directory)
        XCTAssertNil(current?.settledUSD, "no report, so the worst case stays")
        XCTAssertEqual(current?.executionName, "wilted-transcription-abc12")
        XCTAssertNotNil(current?.jobStartedAt)
    }

    // MARK: Quit

    /// A Cloud preparation waits on its worker; Quit must not wait for it.
    func testQuitDuringAFakeCloudWaitFinishesWithinTwoSecondsAndCancelsTheRun() async throws {
        let directory = wiltedTemporaryDirectory("reconcile-quit")
        let feedURL = try XCTUnwrap(URL(string: "https://example.test/cloud-quit.xml"))
        let enclosure = try XCTUnwrap(URL(string: "https://example.test/cloud-quit.mp3"))
        let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let itemID = try ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: "cloud-quit", enclosureURL: enclosure)
        let runner = WaitingCloudRunner()
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(feed: PodcastFeed(itemID: feedID, canonicalURL: feedURL, title: "Cloud", createdAt: created))
                try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
                try await WiltedMacModelTests.addDownloadedUnpreparedEpisode(
                    itemID, guid: "cloud-quit", feedID: feedID, feedURL: feedURL, enclosureURL: enclosure,
                    publishedAt: created.date, directory: directory, store: store, created: created)
                return store
            },
            podcastPipelineRunnerFactory: { runner },
            preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        // Quit sets the process-wide flag; clear it so later tests see a plain Cancel.
        addTeardownBlock { SubprocessPodcastPipelineRunner.setAppTerminating(false) }
        model.automationSettings = WiltedAutomationSettings(
            refreshPolicy: .manual, downloadPolicy: .manual, processingPolicy: .manual,
            transcriptPolicy: .noLocalSTT, removeAds: false)
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        let configURL = try writeConfig(model.cloudTranscriptionConfigURL.deletingLastPathComponent())
        let config = try XCTUnwrap(PodcastCloudTranscriptionConfig.load(from: configURL))
        // The run reads the Transcription setting when it starts (W-INV-054).
        await model.selectTranscriptionModel(.cloud)
        XCTAssertEqual(model.automationSettings.transcriptionModel, .cloud)
        let episode = try XCTUnwrap(model.episodes.first { $0.id == itemID.rawValue })
        let policy = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable, transcriptionModel: .cloud, cloudTranscription: config, removeAds: true)

        XCTAssertTrue(model.prepareEpisode(episode, policySnapshot: policy))
        for _ in 0..<500 where !(await runner.started) { try await Task.sleep(for: .milliseconds(10)) }
        let didStart = await runner.started
        XCTAssertTrue(didStart, "the fake Cloud wait began")
        XCTAssertTrue(model.cloudPreparationEpisodes.contains(episode.id), "registered at run start, before admission")
        XCTAssertFalse(model.isProcessingForTermination, "a Cloud wait never holds Quit")

        let started = ContinuousClock.now
        try await model.drainLocalWorkForTermination()
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
        XCTAssertTrue(model.isQuitInProgress)
        XCTAssertNil(model.podcastPreparationTasks[episode.id], "the Cloud run was cancelled and has ended")
        XCTAssertTrue(model.cloudPreparationEpisodes.isEmpty)
        let cancelled = await runner.cancelled
        XCTAssertTrue(cancelled, "the worker saw the cancellation")
        let kept = try await WiltedCloudSpendLedger(directory: model.cloudTranscriptionConfigURL.deletingLastPathComponent())
            .entries().first
        XCTAssertNil(kept?.settledUSD, "no report came, so the reservation keeps its worst case for the relaunch")
    }

    func testALocalPreparationStillHoldsQuit() async throws {
        let (model, _, episode) = makePlaybackCommandModel()
        let task = Task<Void, Never> { try? await Task.sleep(for: .seconds(30)) }
        defer { task.cancel() }
        model.podcastPreparationTasks[episode.id] = task
        XCTAssertTrue(model.isProcessingForTermination, "Local behaviour is unchanged")
        model.cloudPreparationEpisodes.insert(episode.id)
        XCTAssertFalse(model.isProcessingForTermination)
        model.podcastPreparationTasks[episode.id] = nil
    }

    func testPrepareReservationsAreIgnoredByTheReconciler() async throws {
        let directory = wiltedTemporaryDirectory("reconcile-prepare-ignored")
        let ledger = WiltedCloudSpendLedger(directory: directory)
        let requestID = "0b1f6c1e-3a52-4c64-9d3a-0a1b2c3d4e5f"
        _ = try await ledger.reservePrepare(
            episodeID: "ep-prepare", requestID: requestID, statedAudioSeconds: 600, modelRequests: 1,
            caps: .defaults, now: base)
        _ = try await ledger.updatePrepare(requestID: requestID, now: base) { entry in
            entry.startState = "started"
            entry.executionName = "wilted-prepare-started"
            entry.executionNames = ["wilted-prepare-started"]
        }
        let fake = FakeGcloud { _ in
            XCTFail("the reconciler must not act on a prepare entry")
            return .ok()
        }
        let outcome = await (try reconciler(directory, fake)).reconcile()
        XCTAssertEqual(outcome, WiltedCloudReconciler.Outcome())
        XCTAssertTrue(fake.calls.isEmpty)
        let found = try await ledger.prepareEntry(requestID: requestID, now: base.addingTimeInterval(70))
        let entry = try XCTUnwrap(found)
        XCTAssertFalse(entry.isSettled)
        XCTAssertEqual(entry.kind, "prepare")
        XCTAssertTrue(entry.isOpenPrepare)
        let totals = try await ledger.totals(now: base.addingTimeInterval(70))
        XCTAssertEqual(totals.reserved, entry.worstCaseUSD, accuracy: 1e-12)
    }
}

private final class LockedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    var values: [String] { lock.lock(); defer { lock.unlock() }; return storage }
    func append(_ line: String) { lock.lock(); storage.append(line); lock.unlock() }
}

/// Waits like a Cloud worker polling an execution, until it is cancelled.
private actor WaitingCloudRunner: PodcastPipelineRunning {
    private(set) var started = false
    private(set) var cancelled = false

    func run(
        request: Data, onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws -> Data {
        started = true
        onProgress(PodcastPreparationProgress(stage: "cloud.run", detail: "starting job", fraction: 0.0))
        onProgress(PodcastPreparationProgress(
            stage: "cloud.submitted", detail: "job submitted",
            requestID: UUID(uuidString: "123e4567-e89b-42d3-a456-426614174000"),
            executionName: "wilted-transcription-abc12"))
        do { try await Task.sleep(for: .seconds(60)) } catch {
            cancelled = true
            throw CancellationError()
        }
        throw CancellationError()
    }

}

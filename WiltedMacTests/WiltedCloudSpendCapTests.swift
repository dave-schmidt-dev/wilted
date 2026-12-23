import Darwin
import Foundation
import XCTest
@testable import WiltedMac

/// The Cloud spend ledger and its one admission check. Every test uses a
/// temporary state directory: no network, no real gcloud, no real Application
/// Support and no `UserDefaults.standard`.
@MainActor
final class WiltedCloudSpendCapTests: XCTestCase {
    private let digest = "sha256:" + String(repeating: "a", count: 64)
    private let rate = WiltedCloudPricing.usdPerExecutionSecond

    private func admit(
        _ directory: URL, episode: String, opening: Date?, duration: TimeInterval? = nil,
        caps: WiltedCloudSpendCaps = .defaults, now: Date,
        admitted: String? = nil, current: String? = nil
    ) async throws -> WiltedCloudSpendReservation {
        try await WiltedCloudSpendAdmission.admit(
            directory: directory, episodeID: episode, title: "Episode \(episode)", windowOpening: opening,
            duration: duration, caps: caps, admittedImageDigest: admitted ?? digest,
            currentImageDigest: current ?? digest, now: now
        )
    }

    private func refusal(_ work: () async throws -> WiltedCloudSpendReservation) async -> WiltedCloudSpendRefusal? {
        do { _ = try await work() } catch let refusal as WiltedCloudSpendRefusal { return refusal } catch {
            XCTFail("expected a typed refusal, got \(error)")
        }
        return nil
    }

    // MARK: Worst case

    func testPricingMirrorsTheWorkerConstants() throws {
        // The worker's constants are the source; a drift here would mis-size every reservation.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Producer/Workers/wilted_worker/constants.py"), encoding: .utf8)
        func value(_ name: String) -> String? {
            source.split(separator: "\n").first { $0.hasPrefix(name + " = ") }
                .map { String($0.dropFirst(name.count + 3)).trimmingCharacters(in: .whitespaces) }
        }
        XCTAssertEqual(value("CLOUD_USD_PER_EXECUTION_SECOND").flatMap(Double.init), WiltedCloudPricing.usdPerExecutionSecond)
        XCTAssertEqual(value("CLOUD_TASK_TIMEOUT_FLOOR_S").flatMap(Int.init), WiltedCloudPricing.taskTimeoutFloorSeconds)
        XCTAssertEqual(value("CLOUD_TASK_TIMEOUT_CAP_S"), "3 * 60 * 60")
        XCTAssertEqual(WiltedCloudPricing.taskTimeoutCapSeconds, 3 * 60 * 60)
        XCTAssertEqual(value("CLOUD_MAX_AUDIO_SECONDS"), "4 * 60 * 60")
        XCTAssertEqual(WiltedCloudPricing.maximumAudioSeconds, 4 * 60 * 60)
    }

    func testWorstCaseFollowsTheWorkerTimeoutFormula() {
        XCTAssertEqual(WiltedCloudPricing.taskTimeoutSeconds(duration: 60), 600, "the floor")
        XCTAssertEqual(WiltedCloudPricing.taskTimeoutSeconds(duration: 3_600), 1_500)
        XCTAssertEqual(WiltedCloudPricing.taskTimeoutSeconds(duration: nil), 5_100, "unknown means four hours")
        XCTAssertEqual(WiltedCloudPricing.taskTimeoutSeconds(duration: 99_999), 5_100, "capped at four hours")
        XCTAssertEqual(WiltedCloudPricing.taskTimeoutSeconds(duration: .nan), 5_100)
        XCTAssertEqual(WiltedCloudPricing.worstCaseUSD(duration: nil), 5_100 * rate, accuracy: 1e-12)
    }

    func testCapsDefaultToFiveDollarsInSettingsAndIgnoreSavedWindowLimit() throws {
        let defaults = WiltedAutomationSettings.defaults
        XCTAssertEqual(defaults.cloudSpendCaps, WiltedCloudSpendCaps(perThirtyDaysUSD: 5.00))

        let changed = defaults.updatingCloudCaps(rollingUSD: 2)
        XCTAssertEqual(changed.cloudSpendCaps, WiltedCloudSpendCaps(perThirtyDaysUSD: 2))
        let encoded = try JSONEncoder().encode(changed)
        let encodedObject = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(encodedObject["cloudWindowCapUSD"], "per-window limit is no longer written")
        let round = try JSONDecoder().decode(WiltedAutomationSettings.self, from: encoded)
        XCTAssertEqual(round.cloudSpendCaps, changed.cloudSpendCaps)

        let invalid = changed.updatingCloudCaps(rollingUSD: .nan)
        XCTAssertEqual(invalid.cloudSpendCaps, changed.cloudSpendCaps, "a bad value keeps the current limit")

        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(defaults)) as? [String: Any])
        legacy["cloudWindowCapUSD"] = 0.01
        legacy["cloudRollingCapUSD"] = 3.50
        let fromOlderBuild = try JSONDecoder().decode(
            WiltedAutomationSettings.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(fromOlderBuild.cloudSpendCaps, WiltedCloudSpendCaps(perThirtyDaysUSD: 3.50),
                       "saved per-window limit is ignored while 30-day limit loads")

        legacy["cloudWindowCapUSD"] = nil
        legacy["cloudRollingCapUSD"] = nil
        let older = try JSONDecoder().decode(
            WiltedAutomationSettings.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(older.cloudSpendCaps, .defaults, "settings saved before the limits existed")
    }

    // MARK: Caps

    func testSettledSpendPassesLimitReturnsLimitReachedWhileOpenReservationsReturnLimitBusy() async throws {
        let directory = wiltedTemporaryDirectory("cloud-cap-split")
        let ledger = WiltedCloudSpendLedger(directory: directory)
        let now = Date()
        let caps = WiltedCloudSpendCaps(perThirtyDaysUSD: 0.30)

        // An open reservation alone leaves settled spend at $0 (< $0.30 - $0.2244),
        // so the second job gets limitBusy (only open reservations in the way).
        let open = try await admit(directory, episode: "one", opening: nil, caps: caps, now: now)
        let busy = await refusal { try await admit(directory, episode: "two", opening: nil, caps: caps, now: now) }
        XCTAssertEqual(busy?.kind, .limitBusy)
        XCTAssertTrue(busy?.reason.contains("30 days") == true, busy?.reason ?? "")
        XCTAssertLessThanOrEqual(busy?.reason.count ?? 0, WiltedWindowLedger.maximumFailureReasonCharacters)

        let entriesAfterBusy = try await ledger.entries(now: now)
        XCTAssertEqual(entriesAfterBusy.map(\.episodeID), ["one"], "a refusal reserves nothing")

        // Settling for $0.10 puts settled + worstCase ($0.10 + $0.2244 = $0.3244)
        // over $0.30, so waiting cannot help and admission returns limitReached.
        try await ledger.settle(id: open.id, seconds: 0.10 / rate, executionName: "exec-1", now: now)
        let reached = await refusal { try await admit(directory, episode: "two", opening: nil, caps: caps, now: now) }
        XCTAssertEqual(reached?.kind, .limitReached)
        XCTAssertTrue(reached?.reason.contains("$0.30") == true, reached?.reason ?? "")
        XCTAssertTrue(reached?.reason.contains("$0.10") == true, reached?.reason ?? "")
        XCTAssertTrue(reached?.reason.contains("$0.22") == true, reached?.reason ?? "")
    }

    func testLegacyLedgerRowsWithAWindowOpeningLoadAndCountWithNoWindowCapApplied() async throws {
        let directory = wiltedTemporaryDirectory("cloud-cap-legacy-window")
        let now = Date()
        let opening = now.addingTimeInterval(-600)
        // Write a legacy JSONL row carrying a non-nil windowOpening and $0.60 settled
        // (above the removed $0.50 per-window cap, well below the $5.00 30-day cap).
        let legacyRow: [String: Any] = [
            "id": "legacy-1",
            "episodeID": "ep-legacy",
            "windowOpening": opening.timeIntervalSince1970,
            "reservedAt": now.addingTimeInterval(-300).timeIntervalSince1970,
            "worstCaseUSD": 0.2244,
            "settledUSD": 0.60,
            "seconds": 0.60 / rate,
            "executionName": "exec-legacy",
            "settledAt": now.addingTimeInterval(-200).timeIntervalSince1970,
        ]
        let line = try JSONSerialization.data(withJSONObject: legacyRow, options: [.sortedKeys]) + Data([0x0A])
        let path = directory.appendingPathComponent(WiltedCloudSpendLedger.fileName)
        try line.write(to: path)
        _ = Darwin.chmod(path.path, 0o600)

        let ledger = WiltedCloudSpendLedger(directory: directory)
        let loaded = try await ledger.entries(now: now)
        XCTAssertEqual(loaded.count, 1)
        XCTAssertNotNil(loaded.first?.windowOpening, "windowOpening from prior builds still loads")
        let totals = try await ledger.totals(now: now)
        XCTAssertEqual(totals.settled, 0.60, accuracy: 1e-9)
        XCTAssertEqual(totals.reserved, 0, accuracy: 1e-9)
        XCTAssertEqual(totals.rolling, 0.60, accuracy: 1e-9)

        // No window limit is applied even when opening matches and spend > $0.50.
        let admitted = try await admit(directory, episode: "ep-next", opening: opening, now: now)
        XCTAssertEqual(admitted.episodeID, "ep-next")

        // The legacy row still counts toward the 30-day cap.
        let refused = await refusal {
            try await admit(directory, episode: "ep-over", opening: opening,
                            caps: WiltedCloudSpendCaps(perThirtyDaysUSD: 0.70), now: now)
        }
        XCTAssertEqual(refused?.kind, .limitReached)
    }

    func testUnsettledReservationOlderThanTheWindowStillCountsAtWorstCaseAndOldEntriesArePruned() async throws {
        let directory = wiltedTemporaryDirectory("cloud-cap-old")
        let ledger = WiltedCloudSpendLedger(directory: directory)
        let now = Date()
        let day: TimeInterval = 86_400
        let caps = WiltedCloudSpendCaps(perThirtyDaysUSD: 0.30)

        let thirtyFive = try await ledger.reserve(
            episodeID: "old", windowOpening: now.addingTimeInterval(-35 * day), duration: nil,
            caps: .defaults, now: now.addingTimeInterval(-35 * day))
        let refused = await refusal { try await admit(directory, episode: "new", opening: nil, caps: caps, now: now) }
        XCTAssertEqual(refused?.kind, .limitBusy, "an unsettled reservation counts at worst case, however old")
        let unsettled = try await ledger.totals(now: now)
        XCTAssertEqual(unsettled.rolling, thirtyFive.worstCaseUSD, accuracy: 1e-12)
        XCTAssertEqual(unsettled.reserved, thirtyFive.worstCaseUSD, accuracy: 1e-12)
        XCTAssertEqual(unsettled.settled, 0, accuracy: 1e-12)

        // Settled, the same spend leaves the rolling 30 days once it is older than that.
        try await ledger.settle(id: thirtyFive.id, seconds: 100, executionName: "old-exec", now: now)
        let settled = try await ledger.totals(now: now)
        XCTAssertEqual(settled.rolling, 0, accuracy: 1e-12)
        _ = try await admit(directory, episode: "new", opening: nil, caps: caps, now: now)

        // Past 40 days an unsettled entry is pruned and stops counting.
        let ancient = try await ledger.reserve(
            episodeID: "ancient", windowOpening: nil, duration: nil,
            caps: .defaults, now: now.addingTimeInterval(-41 * day))
        let kept = try await ledger.entries(now: now)
        XCTAssertFalse(kept.contains { $0.id == ancient.id }, "entries older than 40 days are pruned")
        XCTAssertTrue(kept.contains { $0.episodeID == "old" }, "a 35 day old entry is kept")
    }

    // MARK: Settlement

    func testSettlementReplacesTheWorstCaseWithSecondsTimesTheRate() async throws {
        let directory = wiltedTemporaryDirectory("cloud-cap-settle")
        let ledger = WiltedCloudSpendLedger(directory: directory)
        let now = Date()
        let reservation = try await admit(directory, episode: "e1", opening: nil, now: now)
        let reserved = try await ledger.totals(now: now)
        XCTAssertEqual(reserved.reserved, reservation.worstCaseUSD, accuracy: 1e-12)
        XCTAssertEqual(reserved.settled, 0, accuracy: 1e-12)

        let detail = #"{"estimatedUSD":0.0044,"executionName":"wilted-transcribe-x7k2p","imageDigest":"\#(digest)","requestID":"r1","seconds":100.0}"#
        let report = await WiltedCloudSpendAdmission.conclude(
            reservation, directory: directory,
            progress: [("cloud.upload", "10 bytes"), ("cloud.run", "running"), ("cloud.execution", detail)], now: now)

        XCTAssertEqual(report, WiltedCloudExecutionReport(executionName: "wilted-transcribe-x7k2p", seconds: 100))
        let entries = try await ledger.entries(now: now)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(try XCTUnwrap(entry.settledUSD), 100 * rate, accuracy: 1e-12)
        XCTAssertEqual(entry.executionName, "wilted-transcribe-x7k2p")
        let settled = try await ledger.totals(now: now)
        XCTAssertEqual(settled.settled, 100 * rate, accuracy: 1e-12)
        XCTAssertEqual(settled.reserved, 0, accuracy: 1e-12)

        // Settling again changes nothing.
        try await ledger.settle(id: reservation.id, seconds: 9_999, executionName: "other", now: now)
        let again = try await ledger.entries(now: now)
        XCTAssertEqual(try XCTUnwrap(again.first?.settledUSD), 100 * rate, accuracy: 1e-12)
    }

    func testRunWithoutAStartedJobReleasesItsReservationButAStartedJobKeepsTheWorstCase() async throws {
        let directory = wiltedTemporaryDirectory("cloud-cap-release")
        let ledger = WiltedCloudSpendLedger(directory: directory)
        let now = Date()
        let roomy = WiltedCloudSpendCaps(perThirtyDaysUSD: 5)
        let none = try await admit(directory, episode: "never-ran", opening: nil, caps: roomy, now: now)
        let started = try await admit(directory, episode: "started", opening: nil, caps: roomy, now: now)
        let unreadable = try await admit(directory, episode: "unreadable-journal", opening: nil, caps: roomy, now: now)
        let early = try await admit(directory, episode: "failed-before-cloud", opening: nil, caps: roomy, now: now)
        let local = try await admit(directory, episode: "local-stages-only", opening: nil, caps: roomy, now: now)

        let released = await WiltedCloudSpendAdmission.conclude(
            none, directory: directory, progress: [("cloud.decode", "ffmpeg running for 3s")], now: now)
        let kept = await WiltedCloudSpendAdmission.conclude(
            started, directory: directory, progress: [("cloud.upload", "x"), ("cloud.run", "starting job")], now: now)
        let unknown = await WiltedCloudSpendAdmission.conclude(unreadable, directory: directory, progress: nil, now: now)
        // A run that ended before any Cloud stage (not downloaded, cancelled,
        // worker startup) spent nothing and must not hold the cap for 40 days.
        _ = await WiltedCloudSpendAdmission.conclude(early, directory: directory, progress: [], now: now)
        _ = await WiltedCloudSpendAdmission.conclude(
            local, directory: directory, progress: [("download", "ready"), ("decode", "x")], now: now)

        XCTAssertNil(released)
        XCTAssertNil(kept)
        XCTAssertNil(unknown)
        let left = try await ledger.entries(now: now)
        let remaining = Set(left.map(\.episodeID))
        XCTAssertEqual(remaining, ["started", "unreadable-journal"],
                       "a readable journal without a started job releases; a started job or an unreadable journal keeps the worst case")
    }

    func testExecutionReportRejectsAnythingBadSoTheWorstCaseStays() {
        XCTAssertNotNil(WiltedCloudExecutionReport.parse(detail: #"{"executionName":"e","seconds":0}"#))
        XCTAssertNil(WiltedCloudExecutionReport.parse(detail: #"{"executionName":"e","seconds":-1}"#))
        XCTAssertNil(WiltedCloudExecutionReport.parse(detail: #"{"executionName":"e","seconds":true}"#))
        XCTAssertNil(WiltedCloudExecutionReport.parse(detail: #"{"executionName":"e","seconds":null}"#))
        XCTAssertNil(WiltedCloudExecutionReport.parse(detail: #"{"executionName":"e","seconds":99999999}"#))
        XCTAssertNil(WiltedCloudExecutionReport.parse(detail: #"{"seconds":5}"#))
        XCTAssertNil(WiltedCloudExecutionReport.parse(detail: "not json"))
    }

    // MARK: Image and file

    func testImageChangedMidWindowStopsAdmissionAndIsRecorded() async throws {
        let directory = wiltedTemporaryDirectory("cloud-cap-image")
        let now = Date()
        let opening = now.addingTimeInterval(-600)
        let changed = "sha256:" + String(repeating: "b", count: 64)

        let refused = await refusal {
            try await admit(directory, episode: "e1", opening: opening, now: now, admitted: digest, current: changed)
        }
        XCTAssertEqual(refused, .imageChanged)
        let missing = await refusal {
            try await WiltedCloudSpendAdmission.admit(
                directory: directory, episodeID: "e2", title: "e2", windowOpening: opening, duration: nil,
                caps: .defaults, admittedImageDigest: digest, currentImageDigest: nil, now: now)
        }
        XCTAssertEqual(missing, .imageChanged, "a missing config cannot prove the image")

        let none = try await WiltedCloudSpendLedger(directory: directory).entries(now: now)
        XCTAssertTrue(none.isEmpty)
        let record = try XCTUnwrap(try WiltedWindowLedger(directory: directory).current(opening: opening))
        XCTAssertEqual(record.episodes.first { $0.itemID == "e1" }?.failureReason, WiltedCloudSpendRefusal.imageChanged.reason)
    }

    func testLedgerFileIsOwnerOnlyAndAnUnreadableLedgerFailsClosed() async throws {
        let directory = wiltedTemporaryDirectory("cloud-cap-file")
        let now = Date()
        _ = try await admit(directory, episode: "e1", opening: nil, now: now)

        let path = directory.appendingPathComponent(WiltedCloudSpendLedger.fileName).path
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual((attributes[.ownerAccountID] as? NSNumber)?.uint32Value, getuid())
        XCTAssertTrue(try String(contentsOfFile: path, encoding: .utf8).hasSuffix("\n"), "one JSON object per line")

        try Data("not json\n".utf8).write(to: URL(fileURLWithPath: path))
        _ = Darwin.chmod(path, 0o600)
        let refused = await refusal { try await admit(directory, episode: "e2", opening: nil, now: now) }
        XCTAssertEqual(refused, .ledgerUnavailable, "a ledger that cannot be read cannot prove the spend")
    }

    func testLocalPreparationNeverTouchesTheSpendLedger() async throws {
        let directory = wiltedTemporaryDirectory("cloud-cap-local")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent(WiltedCloudSpendLedger.fileName).path))
        let ledger = WiltedWindowLedger(directory: directory)
        let opening = Date().addingTimeInterval(-60)
        _ = try ledger.open(opening: opening, now: Date())
        XCTAssertEqual(try ledger.current(opening: opening)?.transcriptionMode, .local)
        _ = try ledger.open(opening: opening, now: Date(), transcriptionMode: .cloud)
        _ = try ledger.open(opening: opening, now: Date())
        XCTAssertEqual(
            try ledger.current(opening: opening)?.transcriptionMode, .cloud,
            "a writer that does not know the mode never resets a Cloud window")
    }

    // MARK: Retry records (row 20)

    func testAnnotateFillsBlanksOnASettledEntryAndSavedOnlyTurnsOn() async throws {
        let directory = wiltedTemporaryDirectory("spend-annotate")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let ledger = WiltedCloudSpendLedger(directory: directory)
        let reservation = try await admit(directory, episode: "ep-1", opening: nil, now: now)
        let id = "123e4567-e89b-42d3-a456-426614174000"
        try await ledger.settle(id: reservation.id, seconds: 60, executionName: "wilted-transcription-abc12",
                                succeeded: true, now: now)
        try await ledger.annotate(
            id: reservation.id,
            note: WiltedCloudJobNote(executionName: "other", requestID: id, sourceHash: "sha256:one", imageDigest: digest),
            now: now)
        try await ledger.annotate(
            id: reservation.id,
            note: WiltedCloudJobNote(executionName: nil, requestID: "223e4567-e89b-42d3-a456-426614174000", sourceHash: "sha256:two"),
            now: now)
        var all = try await ledger.entries(now: now)
        var entry = try XCTUnwrap(all.first)
        XCTAssertEqual(entry.executionName, "wilted-transcription-abc12", "a recorded name is never replaced")
        XCTAssertEqual(entry.requestID, id)
        XCTAssertEqual(entry.sourceHash, "sha256:one")
        XCTAssertTrue(entry.isPaidUnsaved)
        XCTAssertEqual(entry.settledUSD ?? 0, 60 * rate, accuracy: 1e-9, "annotating never changes what was spent")

        try await ledger.markSaved(id: reservation.id, now: now)
        try await ledger.annotate(id: reservation.id, note: WiltedCloudJobNote(executionName: nil, requestID: nil), now: now)
        all = try await ledger.entries(now: now)
        entry = try XCTUnwrap(all.first)
        XCTAssertEqual(entry.saved, true, "a later note without it never turns it off")
        XCTAssertFalse(entry.isPaidUnsaved)
    }

    func testConcludeRecordsTheRunsSourceDigestSavedAndSuccessOnTheSettledEntry() async throws {
        let directory = wiltedTemporaryDirectory("spend-conclude-fields")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reservation = try await admit(directory, episode: "ep-1", opening: nil, now: now)
        let id = "123e4567-e89b-42d3-a456-426614174000"
        let report = await WiltedCloudSpendAdmission.conclude(
            reservation, directory: directory,
            progress: [
                ("cloud.run", #"{"job":"j","sourceHash":"sha256:one","imageDigest":"\#(digest)"}"#),
                ("cloud.execution", #"{"executionName":"wilted-transcription-abc12","seconds":30,"requestID":"\#(id)","state":"succeeded"}"#),
                ("cloud.saved", "3 segments"),
            ],
            notes: [WiltedCloudJobNote(executionName: nil, requestID: id)], now: now)
        XCTAssertEqual(report?.succeeded, true)
        let all = try await WiltedCloudSpendLedger(directory: directory).entries(now: now)
        let entry = try XCTUnwrap(all.first)
        XCTAssertEqual(entry.succeeded, true)
        XCTAssertEqual(entry.saved, true)
        XCTAssertEqual(entry.sourceHash, "sha256:one")
        XCTAssertEqual(entry.imageDigest, digest)
        XCTAssertEqual(entry.requestID, id)
        XCTAssertFalse(entry.isPaidUnsaved)
    }
}

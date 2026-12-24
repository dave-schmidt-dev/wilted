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

    // MARK: Prepare pricing and ledger

    private func constant(_ name: String, in source: String) -> String? {
        source.split(separator: "\n").first { $0.hasPrefix(name + " = ") }
            .map { String($0.dropFirst(name.count + 3)).trimmingCharacters(in: .whitespaces) }
    }

    func testPreparePricingMirrorsWorkerConstantsAndTimeoutExamples() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Producer/Workers/wilted_worker/constants.py"), encoding: .utf8)
        func value(_ name: String) -> String? { constant(name, in: source) }
        XCTAssertEqual(value("CLOUD_USD_PER_EXECUTION_SECOND").flatMap(Double.init), WiltedCloudPricing.usdPerExecutionSecond)
        XCTAssertEqual(value("CLOUD_PREPARE_TRANSCRIPTION_FLOOR_S").flatMap(Double.init), WiltedCloudPreparePricing.transcriptionFloorSeconds)
        XCTAssertEqual(value("CLOUD_PREPARE_TRANSCRIPTION_AUDIO_DIVISOR").flatMap(Double.init), WiltedCloudPreparePricing.transcriptionAudioDivisor)
        XCTAssertEqual(value("CLOUD_PREPARE_TRANSCRIPTION_BASE_S").flatMap(Double.init), WiltedCloudPreparePricing.transcriptionBaseSeconds)
        XCTAssertEqual(value("CLOUD_PREPARE_DOWNLOAD_TIMEOUT_S").flatMap(Double.init), WiltedCloudPreparePricing.downloadTimeoutSeconds)
        XCTAssertEqual(value("CLOUD_PREPARE_AI_RETRY_TIMEOUT_S").flatMap(Double.init), WiltedCloudPreparePricing.aiRetryTimeoutSeconds)
        XCTAssertEqual(value("CLOUD_PREPARE_RENDER_AUDIO_DIVISOR").flatMap(Double.init), WiltedCloudPreparePricing.renderAudioDivisor)
        XCTAssertEqual(value("CLOUD_PREPARE_RENDER_BASE_S").flatMap(Double.init), WiltedCloudPreparePricing.renderBaseSeconds)
        XCTAssertEqual(value("CLOUD_PREPARE_MODEL_USD_PER_MILLION_INPUT").flatMap(Double.init), WiltedCloudPreparePricing.modelInputUSDPerMillionTokens)
        XCTAssertEqual(value("CLOUD_PREPARE_MODEL_USD_PER_MILLION_OUTPUT").flatMap(Double.init), WiltedCloudPreparePricing.modelOutputUSDPerMillionTokens)
        XCTAssertEqual(value("CLOUD_PREPARE_TOKENS_PER_AUDIO_SECOND").flatMap(Double.init), WiltedCloudPreparePricing.tokensPerAudioSecond)
        XCTAssertEqual(value("CLOUD_PREPARE_MAX_OUTPUT_TOKENS").flatMap(Int.init), WiltedCloudPreparePricing.maxOutputTokens)
        XCTAssertEqual(value("CLOUD_TRANSFER_USD_PER_GIB").flatMap(Double.init), WiltedCloudPreparePricing.transferUSDPerGiB)
        let sourceBytes = value("CLOUD_PREPARE_MAX_SOURCE_BYTES")?
            .replacingOccurrences(of: "_", with: "")
        XCTAssertEqual(sourceBytes.flatMap { Int($0) }, WiltedCloudPreparePricing.maxSourceBytes)
        XCTAssertEqual(value("CLOUD_MAX_AUDIO_SECONDS"), "4 * 60 * 60")
        XCTAssertEqual(WiltedCloudPreparePricing.maximumStatedAudioSeconds, 4 * 60 * 60)

        XCTAssertEqual(WiltedCloudPreparePricing.taskTimeoutSeconds(audioSeconds: 600), 2_160)
        XCTAssertEqual(WiltedCloudPreparePricing.taskTimeoutSeconds(audioSeconds: 3_600), 3_360)
        XCTAssertEqual(WiltedCloudPreparePricing.taskTimeoutSeconds(audioSeconds: 14_400), 8_040)
        XCTAssertEqual(WiltedCloudPreparePricing.reservedAudioSeconds(statedAudioSeconds: 600), 1_050)
        XCTAssertEqual(WiltedCloudPreparePricing.reservedAudioSeconds(statedAudioSeconds: nil), 14_400)
        XCTAssertEqual(WiltedCloudPreparePricing.reservedAudioSeconds(statedAudioSeconds: 0), 14_400)
        XCTAssertEqual(WiltedCloudPreparePricing.reservedAudioSeconds(statedAudioSeconds: -10), 14_400)
        XCTAssertEqual(WiltedCloudPreparePricing.reservedAudioSeconds(statedAudioSeconds: .nan), 14_400)
        XCTAssertEqual(WiltedCloudPreparePricing.reservedAudioSeconds(statedAudioSeconds: 14_400), 14_400)

        let media = try String(contentsOf: root.appendingPathComponent("Server/media_shims.py"), encoding: .utf8)
        let render = try String(contentsOf: root.appendingPathComponent("Server/prepare_render.py"), encoding: .utf8)
        XCTAssertTrue(media.contains("MAX_INPUT_BYTES = 250 * 1024 * 1024 * 5 // 4 + 1024 * 1024"))
        XCTAssertTrue(render.contains("min(MAX_INPUT_BYTES, limit + 1_000_000)"))
        let largest = WiltedCloudPreparePricing.largestFileBytes(reservedAudioSeconds: 14_400)
        XCTAssertEqual(largest, 328_680_000)
        XCTAssertLessThanOrEqual(largest, 250 * 1024 * 1024 * 5 / 4 + 1024 * 1024)
    }

    func testPrepareReservationEqualsComputeModelAndTransferWorstCases() async throws {
        let directory = wiltedTemporaryDirectory("cloud-prepare-reserve")
        let ledger = WiltedCloudSpendLedger(directory: directory)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let id = "0b1f6c1e-3a52-4c64-9d3a-0a1b2c3d4e5f"
        let reservation = try await ledger.reservePrepare(
            episodeID: "ep-prepare", requestID: id, statedAudioSeconds: 600, modelRequests: 3,
            caps: WiltedCloudSpendCaps(perThirtyDaysUSD: 5), now: now)
        let foundEntry = try await ledger.prepareEntry(requestID: id, now: now)
        let entry = try XCTUnwrap(foundEntry)
        // The request carries the reserved length, so the run limit follows it.
        let reserved = WiltedCloudPreparePricing.reservedAudioSeconds(statedAudioSeconds: 600)
        let timeout = WiltedCloudPreparePricing.taskTimeoutSeconds(audioSeconds: reserved)
        XCTAssertEqual(timeout, 2_255)
        let compute = Double(timeout) * WiltedCloudPricing.usdPerExecutionSecond
        let model = 3 * (16 * reserved / 1_000_000 * 1.50 + 8_192 / 1_000_000 * 7.50)
        let bytes = Double(WiltedCloudPreparePricing.largestFileBytes(reservedAudioSeconds: reserved))
        let transfer = 2 * bytes / 1_073_741_824 * 0.12
        XCTAssertEqual(entry.worstCaseUSD, compute + model + transfer, accuracy: 1e-12)
        XCTAssertEqual(reservation.worstCaseUSD, entry.worstCaseUSD, accuracy: 1e-12)
        XCTAssertEqual(entry.kind, "prepare")
        XCTAssertEqual(entry.requestID, id)
        XCTAssertEqual(entry.reservedAudioSeconds, reserved)
        XCTAssertEqual(entry.modelRequests, 3)
        XCTAssertEqual(entry.startState, "reserved")
        XCTAssertEqual(entry.startAttempts, 0)
        XCTAssertEqual(entry.downloads, 0)
        let totals = try await ledger.totals(now: now)
        XCTAssertEqual(totals.reserved, entry.worstCaseUSD, accuracy: 1e-12)

        let unknown = try await ledger.reservePrepare(
            episodeID: "ep-unknown", requestID: "1b1f6c1e-3a52-4c64-9d3a-0a1b2c3d4e5f",
            statedAudioSeconds: nil, modelRequests: 1, caps: .defaults, now: now)
        let foundUnknown = try await ledger.prepareEntry(
            requestID: "1b1f6c1e-3a52-4c64-9d3a-0a1b2c3d4e5f", now: now)
        let unknownEntry = try XCTUnwrap(foundUnknown)
        XCTAssertEqual(unknownEntry.reservedAudioSeconds, 14_400)
        XCTAssertEqual(unknownEntry.prepareTimeoutSeconds, 8_040)
        XCTAssertEqual(unknown.worstCaseUSD, unknownEntry.worstCaseUSD, accuracy: 1e-12)
    }

    func testPrepareRefusesStatedAudioOverFourHoursBeforeReserving() async throws {
        let directory = wiltedTemporaryDirectory("cloud-prepare-four-hours")
        let ledger = WiltedCloudSpendLedger(directory: directory)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        do {
            _ = try await ledger.reservePrepare(
                episodeID: "ep", requestID: "0b1f6c1e-3a52-4c64-9d3a-0a1b2c3d4e5f",
                statedAudioSeconds: 14_401, modelRequests: 1, caps: .defaults, now: now)
            XCTFail("over four hours must be refused")
        } catch let refusal as WiltedCloudSpendRefusal {
            XCTAssertEqual(refusal.kind, .overFourHours)
        }
        let entriesAfterRefusal = try await ledger.entries(now: now)
        XCTAssertTrue(entriesAfterRefusal.isEmpty)
        _ = try await ledger.reservePrepare(
            episodeID: "ep", requestID: "2b1f6c1e-3a52-4c64-9d3a-0a1b2c3d4e5f",
            statedAudioSeconds: 14_400, modelRequests: 1, caps: .defaults, now: now)
        let entriesAfterLimit = try await ledger.entries(now: now)
        XCTAssertEqual(entriesAfterLimit.count, 1)
    }

    func testPrepareSettlementUsesReportedSecondsTokensAndBytes() async throws {
        let directory = wiltedTemporaryDirectory("cloud-prepare-settle")
        let ledger = WiltedCloudSpendLedger(directory: directory)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let id = "0b1f6c1e-3a52-4c64-9d3a-0a1b2c3d4e5f"
        _ = try await ledger.reservePrepare(
            episodeID: "ep", requestID: id, statedAudioSeconds: 600, modelRequests: 2,
            caps: .defaults, now: now)
        _ = try await ledger.updatePrepare(requestID: id, now: now) { entry in
            entry.bytesTransferred = 500_000
        }
        let executions = [
            WiltedCloudPrepareExecution(
                name: "exec-one", startedAt: now, completedAt: now.addingTimeInterval(40), state: "succeeded"),
            WiltedCloudPrepareExecution(
                name: "exec-two", startedAt: now.addingTimeInterval(5),
                completedAt: now.addingTimeInterval(25), state: "succeeded"),
        ]
        let usage = [
            WiltedCloudPrepareUsage(promptTokens: 1_000, answerTokens: 100, thinkingTokens: 50),
            WiltedCloudPrepareUsage(promptTokens: 500, answerTokens: 20, thinkingTokens: 0),
        ]
        let settledValue = try await ledger.settlePrepare(
            requestID: id, executions: executions, usage: usage, unansweredRequests: 1, now: now)
        let settled = try XCTUnwrap(settledValue)
        let reserved = WiltedCloudPreparePricing.reservedAudioSeconds(statedAudioSeconds: 600)
        let perRequest = WiltedCloudPreparePricing.modelRequestWorstCaseUSD(reservedAudioSeconds: reserved)
        let compute = 60 * WiltedCloudPricing.usdPerExecutionSecond
        let billed = 1_000.0 / 1_000_000 * 1.50 + 150.0 / 1_000_000 * 7.50
            + 500.0 / 1_000_000 * 1.50 + 20.0 / 1_000_000 * 7.50
        let transfer = 500_000.0 / 1_073_741_824 * 0.12
        let expected = compute + billed + perRequest + transfer
        XCTAssertEqual(try XCTUnwrap(settled.settledUSD), expected, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(settled.seconds), 60, accuracy: 0.001)
        XCTAssertEqual(settled.executionNames, ["exec-one", "exec-two"])
        XCTAssertTrue(settled.succeeded == nil || settled.succeeded == false)
        let totals = try await ledger.totals(now: now)
        XCTAssertEqual(totals.settled, expected, accuracy: 1e-12)
        XCTAssertEqual(totals.reserved, 0, accuracy: 1e-12)
    }

    func testPrepareSettlementMissingCountsKeepTheirWorstCase() async throws {
        let directory = wiltedTemporaryDirectory("cloud-prepare-worst")
        let ledger = WiltedCloudSpendLedger(directory: directory)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let id = "3b1f6c1e-3a52-4c64-9d3a-0a1b2c3d4e5f"
        _ = try await ledger.reservePrepare(
            episodeID: "ep", requestID: id, statedAudioSeconds: 600, modelRequests: 2,
            caps: .defaults, now: now)
        _ = try await ledger.claimDownload(requestID: id, caps: .defaults, now: now)
        let foundEntry = try await ledger.prepareEntry(requestID: id, now: now)
        let entry = try XCTUnwrap(foundEntry)
        let executions = [WiltedCloudPrepareExecution(
            name: "exec-no-times", startedAt: nil, completedAt: nil, state: "failed")]
        let settledValue = try await ledger.settlePrepare(
            requestID: id, executions: executions, usage: nil, unansweredRequests: nil, now: now)
        let settled = try XCTUnwrap(settledValue)
        let timeout = Double(entry.prepareTimeoutSeconds)
        let reserved = WiltedCloudPreparePricing.reservedAudioSeconds(statedAudioSeconds: 600)
        let perRequest = WiltedCloudPreparePricing.modelRequestWorstCaseUSD(reservedAudioSeconds: reserved)
        let largest = Double(WiltedCloudPreparePricing.largestFileBytes(reservedAudioSeconds: reserved))
        let expected = timeout * WiltedCloudPricing.usdPerExecutionSecond + 2 * perRequest
            + largest / 1_073_741_824 * 0.12
        XCTAssertEqual(try XCTUnwrap(settled.settledUSD), expected, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(settled.seconds), timeout, accuracy: 0.001)

        let unknownID = "4b1f6c1e-3a52-4c64-9d3a-0a1b2c3d4e5f"
        _ = try await ledger.reservePrepare(
            episodeID: "ep2", requestID: unknownID, statedAudioSeconds: 600, modelRequests: 1,
            caps: .defaults, now: now)
        let unknownEntry = try await ledger.prepareEntry(requestID: unknownID, now: now)
        let reservedWorst = try XCTUnwrap(unknownEntry).worstCaseUSD
        let unknownValue = try await ledger.settlePrepare(
            requestID: unknownID, executions: nil, usage: nil, unansweredRequests: nil, now: now)
        let unknown = try XCTUnwrap(unknownValue)
        XCTAssertEqual(try XCTUnwrap(unknown.settledUSD), reservedWorst, accuracy: 1e-12)
    }

    func testLedgerWrittenByTheCurrentBuildStillLoadsAndEncodesTheSame() async throws {
        let directory = wiltedTemporaryDirectory("cloud-prepare-legacy")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let legacyRow: [String: Any] = [
            "id": "legacy-prepare", "episodeID": "ep-legacy",
            "reservedAt": now.timeIntervalSince1970, "worstCaseUSD": 0.25,
            "settledUSD": 0.20, "seconds": 100.0, "executionName": "wilted-transcription-x",
            "settledAt": now.timeIntervalSince1970, "requestID": "5b1f6c1e-3a52-4c64-9d3a-0a1b2c3d4e5f",
            "sourceHash": "sha256:one", "imageDigest": digest, "succeeded": true, "saved": false,
        ]
        let line = try JSONSerialization.data(withJSONObject: legacyRow, options: [.sortedKeys]) + Data([0x0A])
        let path = directory.appendingPathComponent(WiltedCloudSpendLedger.fileName)
        try line.write(to: path)
        _ = Darwin.chmod(path.path, 0o600)
        let ledger = WiltedCloudSpendLedger(directory: directory)
        let loaded = try await ledger.entries(now: now)
        let entry = try XCTUnwrap(loaded.first)
        XCTAssertEqual(entry.entryKind, .transcribe)
        XCTAssertNil(entry.kind)
        XCTAssertNil(entry.reservedAudioSeconds)
        XCTAssertTrue(entry.isTranscribe)
        let totals = try await ledger.totals(now: now)
        XCTAssertEqual(totals.settled, 0.20, accuracy: 1e-12)
        XCTAssertEqual(totals.reserved, 0, accuracy: 1e-12)

        try ledger.write([entry])
        let encoded = try String(contentsOf: path, encoding: .utf8)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), Set(legacyRow.keys), "another build's line encodes unchanged")
    }

    func testUnknownKindIsKeptAndCountedAndNobodyActsOnIt() async throws {
        let directory = wiltedTemporaryDirectory("cloud-prepare-unknown-kind")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let ledger = WiltedCloudSpendLedger(directory: directory)
        try ledger.write([WiltedCloudSpendEntry(
            id: "future", episodeID: "ep", windowOpening: nil, reservedAt: now, worstCaseUSD: 0.5,
            requestID: "r", kind: "future-kind")])
        try await ledger.settle(id: "future", seconds: 1, executionName: "x", now: now)
        try await ledger.release(id: "future", now: now)
        let entries = try await ledger.entries(now: now)
        XCTAssertEqual(entries.map(\.kind), ["future-kind"])
        XCTAssertNil(entries.first?.settledUSD)
        let totals = try await ledger.totals(now: now)
        XCTAssertEqual(totals.reserved, 0.5, accuracy: 1e-12)
        let found = try await ledger.prepareEntry(requestID: "r", now: now)
        XCTAssertNil(found)
    }

    func testASecondReservationForTheSameRequestIDReservesNothing() async throws {
        let directory = wiltedTemporaryDirectory("cloud-prepare-duplicate")
        let ledger = WiltedCloudSpendLedger(directory: directory)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        async let first = ledger.reservePrepare(
            episodeID: "ep", requestID: "same", statedAudioSeconds: 600, modelRequests: 1,
            caps: .defaults, now: now)
        async let second = ledger.reservePrepare(
            episodeID: "ep", requestID: "same", statedAudioSeconds: 600, modelRequests: 1,
            caps: .defaults, now: now)
        let ids = try await (first.id, second.id)
        XCTAssertEqual(ids.0, ids.1)
        let entries = try await ledger.entries(now: now)
        XCTAssertEqual(entries.count, 1)
    }

    func testPrepareMatchingUsesRequestIDAndExistingWritersSkipPrepareEntries() async throws {
        let directory = wiltedTemporaryDirectory("cloud-prepare-match")
        let ledger = WiltedCloudSpendLedger(directory: directory)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let id = "0b1f6c1e-3a52-4c64-9d3a-0a1b2c3d4e5f"
        _ = try await ledger.reservePrepare(
            episodeID: "ep", requestID: id, statedAudioSeconds: 600, modelRequests: 1,
            caps: .defaults, now: now)
        let beforeValue = try await ledger.prepareEntry(requestID: id, now: now)
        let before = try XCTUnwrap(beforeValue)
        try await ledger.noteJob(
            episodeID: "ep", executionName: "wrong-name", requestID: "other-id",
            sourceHash: "sha256:wrong", imageDigest: digest, saved: true, succeeded: true, now: now)
        try await ledger.annotate(
            id: before.id, note: WiltedCloudJobNote(executionName: "wrong", requestID: "other"), now: now)
        try await ledger.settle(id: before.id, seconds: 10, executionName: "wrong", now: now)
        try await ledger.release(id: before.id, now: now)
        let afterValue = try await ledger.prepareEntry(requestID: id, now: now)
        let after = try XCTUnwrap(afterValue)
        XCTAssertEqual(after, before, "transcription writers skip prepare entries")
    }
}

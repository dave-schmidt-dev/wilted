import Foundation
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

/// Where each started window episode transcribed, and the window's computed
/// display mode (W-INV-054). Split from `WiltedWindowLedgerTests` at its size limit.
@MainActor
final class WiltedWindowLedgerLocationTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    func testEpisodeLocationsDriveDisplayModeAndRefusedCloudRunAddsNone() async throws {
        let opening = base
        for stored in [WiltedWindowRecord.TranscriptionMode.cloud, .local] {
            let directory = wiltedTemporaryDirectory("window-ledger-mixed-\(stored.rawValue)")
            let ledger = WiltedWindowLedger(directory: directory)
            _ = try ledger.open(opening: opening, now: opening, transcriptionMode: stored)
            try ledger.recordEpisode(opening: opening, episode: .init(itemID: "local", title: "Local", startedAt: opening, finishedAt: opening, outcome: .prepared, location: .local), now: opening)
            let record = try ledger.recordEpisode(opening: opening, episode: .init(itemID: "cloud", title: "Cloud", startedAt: opening, finishedAt: opening, outcome: .prepared, location: .cloud), now: opening)
            XCTAssertEqual(record.transcriptionMode, stored)
            XCTAssertEqual(record.displayMode, .mixed)
            let raw = try String(contentsOf: directory.appendingPathComponent(WiltedWindowLedger.fileName), encoding: .utf8)
            XCTAssertFalse(raw.contains("mixed"), "Mixed is computed, never stored")
        }
        XCTAssertEqual(WiltedWindowRecord(opening: opening, transcriptionMode: .local).displayMode, .local)
        let skippedDirectory = wiltedTemporaryDirectory("window-ledger-skipped-location")
        let skippedLedger = WiltedWindowLedger(directory: skippedDirectory)
        _ = try skippedLedger.open(opening: opening, now: opening, transcriptionMode: .cloud)
        await WiltedOffPeakWindowWriters.recordEpisode(directory: skippedDirectory, opening: opening, itemID: "skipped", title: "Skipped", startedAt: nil, finishedAt: opening, outcome: .skipped, failureReason: "held")
        await WiltedOffPeakWindowWriters.recordEpisode(directory: skippedDirectory, opening: opening, itemID: "local", title: "Local", startedAt: opening, finishedAt: opening, outcome: .prepared, location: .local)
        let skippedRecord = try XCTUnwrap(try skippedLedger.current(opening: opening))
        XCTAssertNil(skippedRecord.episodes.first { $0.itemID == "skipped" }?.location)
        XCTAssertEqual(skippedRecord.displayMode, .local, "a skipped episode adds no location")
        let capDirectory = wiltedTemporaryDirectory("window-ledger-cap-location")
        let now = Date(), capOpening = now.addingTimeInterval(-600), digest = "sha256:" + String(repeating: "a", count: 64)
        let capLedger = WiltedWindowLedger(directory: capDirectory)
        _ = try capLedger.open(opening: capOpening, now: now, transcriptionMode: .cloud)
        try capLedger.recordEpisode(opening: capOpening, episode: .init(itemID: "local", title: "Local", startedAt: now, finishedAt: now, outcome: .prepared, location: .local), now: now)
        do {
            _ = try await WiltedCloudSpendAdmission.admit(directory: capDirectory, episodeID: "refused", title: "Refused", windowOpening: capOpening, duration: 3_600, caps: WiltedCloudSpendCaps(perWindowUSD: 0.01, perThirtyDaysUSD: 5), admittedImageDigest: digest, currentImageDigest: digest, now: now)
            XCTFail("the window cap must refuse the Cloud job")
        } catch let refusal as WiltedCloudSpendRefusal {
            XCTAssertEqual(refusal.kind, .windowCap)
        } catch { XCTFail("unexpected refusal \(error)") }
        let capRecord = try XCTUnwrap(try capLedger.current(opening: capOpening))
        XCTAssertNil(capRecord.episodes.first { $0.itemID == "refused" }?.location)
        XCTAssertEqual(capRecord.displayMode, .local, "a refused Cloud run does not make the window Mixed")
    }

    func testWindowWhoseEveryCloudJobWasRefusedIsStillACloudWindow() async throws {
        let directory = wiltedTemporaryDirectory("window-ledger-all-refused")
        let now = Date(), opening = now.addingTimeInterval(-600), digest = "sha256:" + String(repeating: "a", count: 64)
        let ledger = WiltedWindowLedger(directory: directory)
        XCTAssertNil(try ledger.current(opening: opening), "no window record exists before the first refusal")
        let refusals: [(WiltedCloudSpendCaps, String, String)] = [
            (WiltedCloudSpendCaps(perWindowUSD: 0.01, perThirtyDaysUSD: 5), digest, digest),
            (.defaults, digest, "sha256:" + String(repeating: "b", count: 64)),
        ]
        for (index, (caps, admitted, current)) in refusals.enumerated() {
            do {
                _ = try await WiltedCloudSpendAdmission.admit(directory: directory, episodeID: "e\(index)", title: "E\(index)", windowOpening: opening, duration: 3_600, caps: caps, admittedImageDigest: admitted, currentImageDigest: current, now: now)
                XCTFail("the job must be refused")
            } catch is WiltedCloudSpendRefusal {}
            let record = try XCTUnwrap(try ledger.current(opening: opening))
            XCTAssertEqual(record.transcriptionMode, .cloud, "refusal \(index) still marks the window Cloud")
            XCTAssertEqual(record.episodes.first { $0.itemID == "e\(index)" }?.outcome, .failed)
        }
    }

    func testLaunchReconcilerRecordsCloudForTheCloudRunItSettles() async throws {
        let directory = wiltedTemporaryDirectory("window-ledger-reconciler-location")
        let opening = base.addingTimeInterval(-3_600), digest = "sha256:" + String(repeating: "a", count: 64)
        let spend = WiltedCloudSpendLedger(directory: directory)
        _ = try await spend.reserve(episodeID: "ep-1", windowOpening: opening, duration: 3_600, caps: WiltedCloudSpendCaps(perWindowUSD: 5, perThirtyDaysUSD: 5), now: base)
        try await spend.noteJob(episodeID: "ep-1", executionName: "wilted-transcription-abc12", now: base)
        let ledger = WiltedWindowLedger(directory: directory)
        _ = try ledger.open(opening: opening, now: opening, transcriptionMode: .cloud)
        try ledger.recordEpisode(opening: opening, episode: .init(itemID: "ep-1", title: "Episode", startedAt: base, finishedAt: base, outcome: .failed, failureReason: "earlier local attempt", location: .local), now: base)
        let configURL = directory.appendingPathComponent(PodcastCloudTranscriptionConfig.fileName)
        try WiltedBackgroundFile.write(Data(#"{"version":1,"project":"wilted-test-proj","region":"us-central1","bucket":"wilted-test-bucket","repository":"wilted-transcription","job":"wilted-transcription","serviceAccount":"wilted-transcription@wilted-test-proj.iam.gserviceaccount.com","imageDigest":"\#(digest)"}"#.utf8), to: configURL)
        let describe = #"{"status":{"startTime":"2027-01-15T08:00:00Z","completionTime":"2027-01-15T08:01:00Z","conditions":[{"type":"Completed","status":"True"}]}}"#
        let moment = base.addingTimeInterval(70)
        let reconciler = WiltedCloudReconciler(directory: directory, configURL: configURL, runner: { args, _ in args.starts(with: ["run", "jobs", "executions", "describe"]) ? .ok(describe) : .ok() }, reservedBefore: base.addingTimeInterval(50), now: { moment })
        let outcome = await reconciler.reconcile()
        XCTAssertEqual(outcome.settled, 1)
        let episode = try XCTUnwrap(try ledger.current(opening: opening)?.episodes.first { $0.itemID == "ep-1" })
        XCTAssertEqual(episode.outcome, .abandoned)
        XCTAssertEqual(episode.location, .cloud)
    }
}

import AppKit
import Foundation
import SwiftUI
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

@MainActor
final class WiltedBackgroundProcessTests: XCTestCase {
    func testBuiltBundleShipsClockAgentWithExactExecutableArguments() throws {
        let bundle = Bundle.main
        let executable = try XCTUnwrap(bundle.executableURL)
        let info = try XCTUnwrap(bundle.infoDictionary)
        XCTAssertEqual(info["CFBundleExecutable"] as? String, executable.lastPathComponent)
        XCTAssertEqual(executable.standardizedFileURL,
                       bundle.bundleURL.appendingPathComponent("Contents/MacOS/Wilted").standardizedFileURL)

        let agentURL = bundle.bundleURL.appendingPathComponent(
            "Contents/Library/LaunchAgents/\(WiltedBackgroundService.plistName)"
        )
        let agentData = try Data(contentsOf: agentURL)
        let agent = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: agentData, options: [], format: nil
        ) as? [String: Any])
        XCTAssertEqual(agent["Label"] as? String, "com.zerodelta.wilted.mac.background")
        XCTAssertEqual(agent["BundleProgram"] as? String, "Contents/MacOS/Wilted")
        XCTAssertEqual(agent["ProgramArguments"] as? [String], ["Wilted", WiltedBackgroundClock.argument])
        XCTAssertEqual(agent["StartInterval"] as? Int, nil)
        XCTAssertEqual(agent["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(agent["KeepAlive"] as? Bool, true)
        XCTAssertEqual(agent["ProcessType"] as? String, "Interactive")
        XCTAssertEqual(agent["LowPriorityIO"] as? Bool, true)
    }

    func testReservedArgumentsAreRoutedBeforeAppInitialization() throws {
        XCTAssertEqual(
            WiltedMacApplicationEntry.route(arguments: ["/build/Wilted", WiltedBackgroundRuntime.argument]),
            .legacyBackground
        )
        XCTAssertEqual(
            WiltedMacApplicationEntry.route(arguments: ["/build/Wilted", WiltedBackgroundRuntime.argument, "/tmp"]),
            .rejected
        )
        XCTAssertEqual(
            WiltedMacApplicationEntry.route(arguments: ["/build/Wilted", WiltedBackgroundClock.argument]),
            .backgroundClock
        )
        XCTAssertEqual(
            WiltedMacApplicationEntry.route(arguments: ["/build/Wilted", WiltedBackgroundClock.argument, "/tmp"]),
            .rejected
        )
        let directory = wiltedTemporaryDirectory("background-route")
        let fixtureRoute = WiltedMacApplicationEntry.route(arguments: [
            "/build/Wilted", WiltedBackgroundFixture.argument, directory.path, "helper"
        ])
        XCTAssertEqual(fixtureRoute, WiltedBackgroundFixture.isCompiled ? .fixture : .rejected)
    }

    func testLegacyArgumentExitsWithoutEnteringTheApp() async throws {
        let process = Process()
        process.executableURL = try XCTUnwrap(Bundle.main.executableURL)
        process.arguments = [WiltedBackgroundRuntime.argument]
        var environment = ProcessInfo.processInfo.environment
        environment = environment.filter {
            !$0.key.hasPrefix("XCTest") && $0.key != "XCInjectBundle" && !$0.key.hasPrefix("DYLD_INSERT_")
        }
        process.environment = environment
        try process.run()
        try await waitForExit(process, timeout: .seconds(2))
        XCTAssertEqual(process.terminationStatus, 0)
    }

    func testSeparateProcessesSerializeLibraryOwnershipAndPreferForeground() async throws {
        try requireFixtureProduct()
        let directory = try markedFixtureDirectory("background-process-owner")
        let helper = try launchFixture(in: directory, mode: "hold")
        defer { stopOwnedChild(helper) }
        try await waitForMarker("fixture-helper-started", in: directory)

        let contender = try launchFixture(in: directory, mode: "compete")
        defer { stopOwnedChild(contender) }
        try await waitForMarker("fixture-contender-blocked", in: directory)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("fixture-store-opened").path
        ), "the losing process never opens the library")

        let foreground = try launchFixture(in: directory, mode: "foreground")
        defer { stopOwnedChild(foreground) }
        try await waitFor("foreground intent was published") {
            WiltedBackgroundHandoff.foregroundIsWaiting(in: directory)
        }
        try await waitForMarker("fixture-helper-yielded", in: directory)
        try await waitForMarker("fixture-foreground-acquired", in: directory)
        try Data("release\n".utf8).write(
            to: directory.appendingPathComponent("fixture-release-foreground"), options: .atomic
        )
        try await waitForExit(foreground)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("fixture-foreground-app-init").path
        ), "the helper fixture never enters the SwiftUI App initializer")
    }

    func testStopIsVisibleDuringContentionAndSurvivesChildReceipt() async throws {
        try requireFixtureProduct()
        let directory = try markedFixtureDirectory("background-process-stop")
        let helper = try launchFixture(in: directory, mode: "hold")
        defer { stopOwnedChild(helper) }
        try await waitForMarker("fixture-helper-started", in: directory)

        let statusURL = directory.appendingPathComponent(WiltedBackgroundHandoff.statusFileName)
        var status: WiltedBackgroundHandoff.Status?
        try await waitFor("cancellable status is published") {
            guard let data = try? Data(contentsOf: statusURL) else { return false }
            status = try? JSONDecoder().decode(WiltedBackgroundHandoff.Status.self, from: data)
            return status?.cancellable == true
        }
        let activeStatus = try XCTUnwrap(status)
        let visibleText = try WiltedMacHeadless.recognizedText(
            WiltedBackgroundWaitingCard(directory: directory, status: activeStatus),
            size: CGSize(width: 680, height: 250)
        )
        XCTAssertTrue(visibleText.contains { $0.localizedCaseInsensitiveContains("stop") }, "visible: \(visibleText)")
        let protectedStatus = WiltedBackgroundHandoff.Status(
            runID: activeStatus.runID, title: activeStatus.title, status: activeStatus.status,
            cancellable: false, ownership: activeStatus.ownership
        )
        let protectedText = try WiltedMacHeadless.recognizedText(
            WiltedBackgroundWaitingCard(directory: directory, status: protectedStatus),
            size: CGSize(width: 680, height: 250)
        )
        XCTAssertFalse(protectedText.contains { $0.localizedCaseInsensitiveContains("stop") }, "visible: \(protectedText)")

        XCTAssertTrue(try WiltedBackgroundHandoff.requestStop(runID: activeStatus.runID, in: directory))
        try await waitForMarker("fixture-helper-stopped", in: directory)
        let event = try XCTUnwrap(WiltedBackgroundHistory(directory: directory).load().first)
        XCTAssertEqual(event.outcome, .stopped)
        XCTAssertEqual(event.reason, .stoppedByUser)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent(WiltedBackgroundOwner.activeRunName).path
        ), "the exact Stop receipt is acknowledged before the child releases ownership")
    }

    func testRealHelperProcessPreparesOneAdmittedEpisodeOnTheSharedRuntimePath() async throws {
        try requireFixtureProduct()
        let directory = try markedFixtureDirectory("background-process-preparation")
        let libraryURL = directory.appendingPathComponent("library.sqlite")
        let store = try LocalLibraryStore(url: libraryURL)
        let now = Date()
        let admittedAt = now.addingTimeInterval(-2 * 3_600)
        let created = Timestamp(admittedAt)
        let feedURL = try XCTUnwrap(URL(string: "https://feeds.example.test/after-quit.xml"))
        let enclosureURL = try XCTUnwrap(URL(string: "https://media.example.test/after-quit.mp3"))
        let guid = "after-quit-\(UUID().uuidString)"
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let episodeID = try ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: guid, enclosureURL: enclosureURL)
        try await store.save(feed: PodcastFeed(itemID: feedID, canonicalURL: feedURL, title: "Fixture", createdAt: created))
        try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
        try await WiltedBackgroundPreparationFixture.seedDownloadedEpisode(
            episodeID: episodeID, guid: guid, feedID: feedID, feedURL: feedURL,
            enclosureURL: enclosureURL, directory: directory, store: store, created: created
        )

        let calendar = Calendar.current
        func localTime(_ date: Date) -> WiltedAutomationLocalTime? {
            let pieces = calendar.dateComponents([.hour, .minute], from: date)
            guard let hour = pieces.hour, let minute = pieces.minute else { return nil }
            return WiltedAutomationLocalTime(hour: hour, minute: minute)
        }
        let window = try XCTUnwrap(WiltedAutomationOffPeakWindow(
            start: try XCTUnwrap(localTime(now.addingTimeInterval(-3_600))),
            end: try XCTUnwrap(localTime(now.addingTimeInterval(3_600)))
        ))
        let processing = WiltedAutomationProcessingPolicy.offPeak(window)
        let policy = PodcastPreparationPolicySnapshot(transcriptPolicy: .noLocalSTT, removeAds: false)
        let policyData = try JSONEncoder().encode(policy)
        let processingData = try XCTUnwrap(
            WiltedMacModel.encodeOffPeakProcessingPolicy(processing, admittedAt: admittedAt)
        )
        let sequence = 23
        try await store.issueWorkTicket(
            kind: .podcastPreparation, subjectID: episodeID.rawValue,
            policySnapshot: policyData, processingPolicy: processingData,
            requestedAt: created, requestSequence: sequence
        )

        let suite = WiltedBackgroundFixture.preferencesSuiteName(in: directory)
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let settings = WiltedAutomationSettings(
            refreshPolicy: .manual, downloadPolicy: .manual, processingPolicy: processing,
            transcriptPolicy: .noLocalSTT, removeAds: false
        )
        preferences.set(try JSONEncoder().encode(settings), forKey: WiltedMacModel.automationSettingsPreferenceKey)
        WiltedMacModel.persistDeferredAutomaticPreparations([.init(
            episodeID: episodeID.rawValue, processingPolicy: processing,
            policySnapshot: policy, admittedAt: admittedAt, requestSequence: sequence
        )], to: preferences)
        preferences.synchronize()

        let child = try launchFixture(in: directory, mode: "helper")
        defer { stopOwnedChild(child) }
        try await waitForMarker("fixture-helper-finished", in: directory, timeout: .seconds(30))
        try await waitForExit(child, timeout: .seconds(30))

        let savedTicket = try await store.workTicket(kind: .podcastPreparation, subjectID: episodeID.rawValue)
        XCTAssertEqual(savedTicket?.state, .succeeded)
        XCTAssertEqual(savedTicket?.attemptCount, 1)
        let storedReady = try await store.readyRevision(for: episodeID)
        let ready = try XCTUnwrap(storedReady)
        let outcome = try await store.preparationOutcome(for: episodeID, revisionID: ready.revisionID)
        XCTAssertEqual(outcome?.eligibility, .current,
                       "the child committed the source revision as a prepared result")
        XCTAssertEqual(try WiltedBackgroundHistory(directory: directory).load().count, 1)
        XCTAssertEqual(try WiltedBackgroundHistory(directory: directory).load().first?.outcome, .completed)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("fixture-foreground-app-init").path
        ))
    }

    private func requireFixtureProduct() throws {
        guard WiltedBackgroundFixture.isCompiled else { throw XCTSkip("subprocess fixtures are Debug only") }
    }

    private func markedFixtureDirectory(_ suffix: String) throws -> URL {
        let directory = wiltedTemporaryDirectory(suffix)
        try WiltedMacTemporaryState.markTestRoot(directory)
        return directory
    }

    private func launchFixture(in directory: URL, mode: String) throws -> Process {
        let bundleURL = Bundle.main.bundleURL.standardizedFileURL
        XCTAssertFalse(bundleURL.path.hasPrefix("/Applications/"), "fixture child must use this built product")
        let process = Process()
        process.executableURL = try XCTUnwrap(Bundle.main.executableURL)
        process.arguments = [WiltedBackgroundFixture.argument, directory.path, mode]
        var environment = ProcessInfo.processInfo.environment
        environment = environment.filter {
            !$0.key.hasPrefix("XCTest") && $0.key != "XCInjectBundle" && !$0.key.hasPrefix("DYLD_INSERT_")
        }
        process.environment = environment
        try process.run()
        return process
    }

    private func stopOwnedChild(_ process: Process) {
        guard process.isRunning, process.processIdentifier > 0 else { return }
        process.terminate()
        process.waitUntilExit()
    }

    private func waitForMarker(
        _ name: String, in directory: URL, timeout: Duration = .seconds(10)
    ) async throws {
        try await waitFor("\(name) marker", timeout: timeout) {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path)
        }
    }

    private func waitForExit(_ process: Process, timeout: Duration = .seconds(10)) async throws {
        let deadline = ContinuousClock.now + timeout
        while process.isRunning, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(process.isRunning, "fixture subprocess exits within \(timeout)")
    }

    private func waitFor(
        _ description: String,
        timeout: Duration = .seconds(10),
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out waiting for \(description)")
        throw CancellationError()
    }
}

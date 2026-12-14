import AppKit
import Darwin
import Foundation
import WiltedDomain
import WiltedProducer
import XCTest
@testable import WiltedMac

@MainActor
final class WiltedBackgroundOwnerTests: XCTestCase {
    func testForegroundIntentSharesAcrossWaitersAndFencesNewHelperOwners() throws {
        let directory = wiltedTemporaryDirectory("background-intent-lock")
        try WiltedBackgroundOwner.prepareDirectory(directory)
        let first = try XCTUnwrap(WiltedBackgroundOwner.tryForegroundIntent(in: directory, shared: true))
        let second = try XCTUnwrap(WiltedBackgroundOwner.tryForegroundIntent(in: directory, shared: true))
        XCTAssertNil(try WiltedBackgroundOwner.tryForegroundIntent(in: directory, shared: false))

        first.release()
        XCTAssertNil(try WiltedBackgroundOwner.tryForegroundIntent(in: directory, shared: false),
                     "one live foreground waiter keeps the helper fenced")
        second.release()
        XCTAssertNotNil(try WiltedBackgroundOwner.tryForegroundIntent(in: directory, shared: false))
    }

    func testHelperOwnsInstallationAndLibraryLocksTogether() throws {
        let directory = wiltedTemporaryDirectory("background-owner-locks")
        let owner = WiltedBackgroundOwner(directory: directory)
        XCTAssertTrue(try owner.tryBackgroundOwnership())
        XCTAssertNil(try WiltedBackgroundOwner.tryLibraryLock(in: directory))
        XCTAssertNil(try WiltedBackgroundOwner.tryInstallationLock(in: directory))
        owner.release()
        XCTAssertNotNil(try WiltedBackgroundOwner.tryLibraryLock(in: directory))
    }

    func testForegroundSessionCannotClaimAfterQuitHistory() throws {
        let directory = wiltedTemporaryDirectory("background-foreground-session")
        let foreground = WiltedBackgroundSession.foreground(directory: directory)
        let forbidden = WiltedBackgroundHistory.Event(
            kind: .episode, title: "Episode", startedAt: Date(), outcome: .running, afterQuit: true
        )
        XCTAssertThrowsError(try foreground.begin(forbidden))

        let allowed = WiltedBackgroundHistory.Event(
            kind: .episode, title: "Episode", startedAt: Date(), outcome: .running, afterQuit: false
        )
        XCTAssertNoThrow(try foreground.begin(allowed))
        XCTAssertEqual(foreground.activeRun()?.event.afterQuit, false)
        try foreground.finish(.init(
            id: allowed.id, kind: allowed.kind, title: allowed.title, startedAt: allowed.startedAt,
            finishedAt: Date(), outcome: .completed, afterQuit: false
        ))
    }

    func testInjectedSessionCanRunAfterQuitWorkAndExactStopSurvivesRestart() throws {
        let directory = wiltedTemporaryDirectory("background-session-stop")
        let session = WiltedBackgroundSession(directory: directory, enabled: { true })
        let event = WiltedBackgroundHistory.Event(
            kind: .episode, title: "Episode", startedAt: Date(), outcome: .running, afterQuit: true
        )
        try session.begin(event, episodeID: "episode", sequence: 9, attempt: 2)
        session.progress("Preparing", for: event.id)
        XCTAssertTrue(try WiltedBackgroundHandoff.requestStop(runID: event.id, in: directory))

        let restarted = WiltedBackgroundSession(directory: directory, enabled: { true })
        XCTAssertTrue(restarted.stopRequested(for: event.id))
        XCTAssertEqual(restarted.activeRun()?.sequence, 9)
        try session.finish(.init(
            id: event.id, kind: event.kind, title: event.title, startedAt: event.startedAt,
            finishedAt: Date(), outcome: .stopped, reason: .stoppedByUser, afterQuit: true
        ))
        XCTAssertFalse(WiltedBackgroundHandoff.stopRequested(runID: event.id, in: directory))
    }

    func testUnreadableOrSymlinkActiveRunFailsClosed() throws {
        let directory = wiltedTemporaryDirectory("background-active-run-symlink")
        let active = directory.appendingPathComponent(WiltedBackgroundOwner.activeRunName)
        let target = directory.appendingPathComponent("not-an-active-run.json")
        try Data("{}".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: active, withDestinationURL: target)
        if case .uncertain = WiltedBackgroundSession(directory: directory, enabled: { true }).activeRunState() {
            return
        }
        XCTFail("a symlink active marker must fail closed")
    }

    func testUnreadableHistoryRejectsAdmissionWithoutLeavingAFalseOwner() throws {
        let directory = wiltedTemporaryDirectory("background-admission-history")
        let file = directory.appendingPathComponent("background-processing-history.json")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        let untouched = file.appendingPathComponent("unrelated")
        let damaged = Data("not a history file".utf8)
        try damaged.write(to: untouched)
        let session = WiltedBackgroundSession(directory: directory, enabled: { true })
        let event = WiltedBackgroundHistory.Event(kind: .report, startedAt: Date(), outcome: .running)
        XCTAssertThrowsError(try session.begin(event))
        if case .none = session.activeRunState() {} else {
            XCTFail("No work was started. A later foreground launch must still be able to open its library.")
        }
        XCTAssertNil(WiltedBackgroundHandoff.currentWaitingStatus(in: directory))
        XCTAssertEqual(try Data(contentsOf: untouched), damaged)
    }

    func testReadinessSurvivesLibraryWritesButFailsWhenLibraryIsReplaced() throws {
        let directory = wiltedTemporaryDirectory("background-readiness-identity")
        let bundle = try makeStampedBundle(in: directory)
        let libraryURL = directory.appendingPathComponent("library.sqlite")
        try Data(repeating: 0x31, count: 512).write(to: libraryURL)
        try WiltedBackgroundReadiness.writeSuccessfulStartup(in: directory, bundle: bundle, libraryURL: libraryURL)
        XCTAssertTrue(WiltedBackgroundReadiness.isCurrent(in: directory, bundle: bundle, libraryURL: libraryURL))

        let handle = try FileHandle(forWritingTo: libraryURL)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Data([0x72]))
        try handle.close()
        XCTAssertTrue(WiltedBackgroundReadiness.isCurrent(in: directory, bundle: bundle, libraryURL: libraryURL),
                      "ordinary database writes keep the same library identity")

        let replacement = directory.appendingPathComponent("library-replacement.sqlite")
        try Data(repeating: 0x42, count: 512).write(to: replacement)
        let renamed = replacement.path.withCString { source in
            libraryURL.path.withCString { destination in Darwin.rename(source, destination) }
        }
        XCTAssertEqual(renamed, 0)
        XCTAssertFalse(WiltedBackgroundReadiness.isCurrent(in: directory, bundle: bundle, libraryURL: libraryURL),
                       "a new file at the same path is not the library that opened successfully")
    }

    func testReadinessRejectsMissingAndChangedBuildStamp() throws {
        let directory = wiltedTemporaryDirectory("background-readiness-stamp")
        let bundleURL = try makeStampedBundleURL(in: directory)
        let bundle = try XCTUnwrap(Bundle(url: bundleURL))
        let libraryURL = directory.appendingPathComponent("library.sqlite")
        try Data("SQLite fixture".utf8).write(to: libraryURL)
        XCTAssertFalse(WiltedBackgroundReadiness.isCurrent(in: directory, bundle: bundle, libraryURL: libraryURL))

        try WiltedBackgroundReadiness.writeSuccessfulStartup(in: directory, bundle: bundle, libraryURL: libraryURL)
        XCTAssertTrue(WiltedBackgroundReadiness.isCurrent(in: directory, bundle: bundle, libraryURL: libraryURL))
        try writeInfoPlist(in: bundleURL, version: "99")
        let changedBundle = try XCTUnwrap(Bundle(url: bundleURL))
        XCTAssertFalse(WiltedBackgroundReadiness.isCurrent(
            in: directory, bundle: changedBundle, libraryURL: libraryURL
        ), "a different installed build cannot reuse the old startup proof")
    }

    func testDebugReadinessDoesNotRequireAnUnstampedSourceCommit() throws {
        let directory = wiltedTemporaryDirectory("background-readiness-debug-unstamped")
        let bundleURL = try makeStampedBundleURL(in: directory)
        try writeInfoPlist(in: bundleURL, version: "1", sourceCommit: nil)
        let bundle = try XCTUnwrap(Bundle(url: bundleURL))
        let libraryURL = directory.appendingPathComponent("library.sqlite")
        try Data("SQLite fixture".utf8).write(to: libraryURL)

        try WiltedBackgroundReadiness.writeSuccessfulStartup(in: directory, bundle: bundle, libraryURL: libraryURL)
        XCTAssertTrue(WiltedBackgroundReadiness.isCurrent(in: directory, bundle: bundle, libraryURL: libraryURL))
    }

    func testClockReceiptRequiresTheSameLiveImageAndListsScheduleOnly() throws {
        let directory = wiltedTemporaryDirectory("background-clock-receipt")
        let bundle = try makeStampedBundle(in: directory)
        let executableURL = try XCTUnwrap(bundle.executableURL)
        let executable = try WiltedBackgroundReadiness.FileIdentity(url: executableURL)
        let process = try WiltedBackgroundClockStatus.ProcessIdentity(processID: getpid())
        let deadline = Date().addingTimeInterval(300)
        try WiltedBackgroundClockStatus.write(
            process: process, executable: executable, startedAt: Date(),
            nextDeadline: deadline, nextEvent: "offPeak", revision: 7,
            in: directory, bundle: bundle
        )

        let status = try XCTUnwrap(WiltedBackgroundClockStatus.current(in: directory, bundle: bundle))
        XCTAssertEqual(status.process, process)
        XCTAssertEqual(status.executable, executable)
        XCTAssertEqual(status.nextDeadline, deadline)
        XCTAssertEqual(status.nextEvent, "offPeak")
        XCTAssertEqual(status.revision, 7)

        try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: executableURL.path)
        XCTAssertNotNil(WiltedBackgroundClockStatus.current(in: directory, bundle: bundle),
                        "A metadata-only change must not retire the running image")
        try Data("replaced executable".utf8).write(to: executableURL, options: .atomic)
        XCTAssertNil(WiltedBackgroundClockStatus.current(in: directory, bundle: bundle))
        let replacement = try WiltedBackgroundReadiness.FileIdentity(url: executableURL)
        XCTAssertFalse(WiltedBackgroundClock.shouldRetire(launched: executable, current: nil, ownsLibrary: false))
        XCTAssertFalse(WiltedBackgroundClock.shouldRetire(launched: nil, current: replacement, ownsLibrary: false))
        XCTAssertFalse(WiltedBackgroundClock.shouldRetire(
            launched: executable, current: replacement, ownsLibrary: true
        ))
        XCTAssertTrue(WiltedBackgroundClock.shouldRetire(
            launched: executable, current: replacement, ownsLibrary: false
        ))
    }

    func testManualPreparationStillDrainsWithoutAfterQuitAccess() async throws {
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("manual-preparation-quit"),
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        XCTAssertNil(model.backgroundSession)
        XCTAssertFalse(model.isProcessingForTermination)
        let manual = Task<Void, Never> { @MainActor in
            try? await Task.sleep(for: .seconds(10))
        }
        model.podcastPreparationTasks["manual"] = manual
        XCTAssertTrue(model.isProcessingForTermination)
        manual.cancel()
        await manual.value
        model.podcastPreparationTasks["manual"] = nil
        XCTAssertFalse(model.isProcessingForTermination)
        try await model.waitForAutomaticEffectsForTermination()
        await model.close()
    }

    func testBusyAutomaticRunRestoresQuitThenAllowsRetryAfterReceipt() async throws {
        let directory = wiltedTemporaryDirectory("termination-background-run")
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        let session = WiltedBackgroundSession.foreground(directory: directory)
        model.backgroundSession = session
        let event = WiltedBackgroundHistory.Event(
            kind: .episode, title: "Saved episode", startedAt: Date(), outcome: .running, afterQuit: false
        )
        try session.begin(event, episodeID: "saved-episode", sequence: 4, attempt: 1)

        var visible = true
        var replies: [Bool] = []
        let coordinator = WiltedMacTerminationCoordinator(
            owner: model, budget: .milliseconds(100),
            reply: { replies.append($0) },
            dismissForPendingTermination: { visible = false },
            restoreAfterCancelledTermination: { visible = true },
            presentFailure: { _ in }
        )
        XCTAssertEqual(coordinator.shouldTerminate(), .terminateLater)
        for _ in 0..<200 where replies != [false] { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(replies, [false])
        XCTAssertTrue(visible, "a busy saved run cancels Quit and restores the app")
        XCTAssertEqual(coordinator.state, .failed(.processing), "an active job is distinct from a save timeout")
        XCTAssertFalse(model.isClosingTemporaryState, "admission resumes after the cancelled Quit")
        XCTAssertEqual(try session.history.load().first?.outcome, .running,
                       "normal Quit leaves the active attempt intact")

        try session.finish(.init(
            id: event.id, kind: event.kind, title: event.title, startedAt: event.startedAt,
            finishedAt: Date(), outcome: .completed, afterQuit: false
        ))
        XCTAssertEqual(coordinator.shouldTerminate(), .terminateLater)
        for _ in 0..<200 where replies != [false, true] { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(replies, [false, true])
        XCTAssertFalse(visible, "the retry exits only after the saved run has a receipt")
        await model.close()
    }

    func testParkedOffPeakPreparationDoesNotBlockQuitAndRemainsEligible() async throws {
        let directory = wiltedTemporaryDirectory("termination-parked-off-peak")
        let preferences = WiltedMacTestPreferences.ephemeral()
        let store = try LocalLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        let now = Date()
        let feedURL = URL(string: "https://feeds.example.test/termination-parked.xml")!
        let enclosureURL = URL(string: "https://media.example.test/termination-parked.mp3")!
        let guid = "parked-\(UUID().uuidString)"
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let episodeID = try ItemID.derivePodcastEpisode(
            feedURL: feedURL, rssGUID: guid, enclosureURL: enclosureURL
        )
        let timestamp = Timestamp(now)
        try await store.save(feed: PodcastFeed(
            itemID: feedID, canonicalURL: feedURL, title: "Fixture", createdAt: timestamp
        ))
        try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: timestamp))
        try await WiltedBackgroundPreparationFixture.seedDownloadedEpisode(
            episodeID: episodeID, guid: guid, feedID: feedID, feedURL: feedURL,
            enclosureURL: enclosureURL, directory: directory, store: store, created: timestamp
        )

        let scheduledAt = now.addingTimeInterval(2 * 60 * 60)
        let eligibleAt = now.addingTimeInterval(3 * 60 * 60)
        let windowEnd = now.addingTimeInterval(4 * 60 * 60)
        func localTime(_ date: Date) -> WiltedAutomationLocalTime {
            let components = Calendar.current.dateComponents([.hour, .minute], from: date)
            return WiltedAutomationLocalTime(hour: components.hour!, minute: components.minute!)!
        }
        let window = try XCTUnwrap(WiltedAutomationOffPeakWindow(
            start: localTime(scheduledAt), end: localTime(windowEnd)
        ))
        let processing = WiltedAutomationProcessingPolicy.offPeak(window)
        let savedSettings = WiltedAutomationSettings(
            refreshPolicy: .manual, downloadPolicy: .manual,
            processingPolicy: processing, transcriptPolicy: .noLocalSTT, removeAds: false
        )
        preferences.set(
            try JSONEncoder().encode(savedSettings),
            forKey: WiltedMacModel.automationSettingsPreferenceKey
        )
        let session = WiltedBackgroundSession.foreground(directory: directory)
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            podcastPipelineRunnerFactory: { WiltedBackgroundParkedWorkRunner() },
            preferences: preferences, backgroundExecution: true
        )
        addTeardownBlock { [model] in await model.close() }
        model.backgroundSession = session
        model.store = store
        model.configurePreparationPipeline(store, background: true)
        let duplicateHolds = await model.refreshPossibleDuplicateHolds(from: store)
        XCTAssertNotNil(duplicateHolds)
        let episode = WiltedMacEpisode(
            id: episodeID.rawValue, title: "Fixture episode", feedTitle: "Fixture",
            summary: "Fixture episode", artworkURL: nil, releasedAt: now,
            durationSeconds: 10, playbackSeconds: 0, downloadState: .completed,
            feedID: feedID.rawValue, feedURL: feedURL, enclosureURL: enclosureURL
        )
        model.episodes = [episode]
        let policy = WiltedMacModel.preparationPolicySnapshot(
            from: model.automationSettings, feedID: feedID.rawValue, preferences: preferences
        )

        XCTAssertFalse(model.prepareEpisode(
            episode, policySnapshot: policy, automatic: true,
            processingPolicy: processing, at: now
        ), "an automatic caller cannot bypass the daily alarm")
        model.admitAutomaticPreparation(for: episode, at: now)
        var parkedTicket: WorkTicket?
        for _ in 0..<200 {
            parkedTicket = try await store.workTicket(kind: .podcastPreparation, subjectID: episode.id)
            if parkedTicket?.policySnapshot != nil { break }
            await Task.yield()
        }
        XCTAssertTrue(model.podcastPreparationTasks.isEmpty,
                      "a parked admission does not keep a worker running")
        XCTAssertEqual(model.deferredAutomaticPreparations.map(\.episodeID), [episode.id])
        XCTAssertEqual(parkedTicket?.state, .pending)
        XCTAssertNotNil(parkedTicket?.policySnapshot)
        XCTAssertNotNil(parkedTicket?.processingPolicy)

        var replies: [Bool] = []
        let coordinator = WiltedMacTerminationCoordinator(
            owner: model, budget: .seconds(2), reply: { replies.append($0) }, presentFailure: { _ in }
        )
        XCTAssertEqual(coordinator.shouldTerminate(), .terminateLater)
        for _ in 0..<400 where replies.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(replies, [true], "a persisted Off-peak wait does not hold normal Quit")

        let opening = try XCTUnwrap(WiltedOffPeakSchedule.nextOpening(for: window, after: now))
        let candidates = try await model.savedOffPeakPreparationCandidates(
            in: store, opening: opening, window: window, session: session,
            now: eligibleAt, members: nil
        )
        XCTAssertEqual(candidates.map { $0.ticket.subjectID }, [episode.id],
                       "the parked ticket remains eligible inside its saved window after Quit drains")
        let afterQuitTicket = try await store.workTicket(kind: .podcastPreparation, subjectID: episode.id)
        XCTAssertEqual(afterQuitTicket?.requestSequence, parkedTicket?.requestSequence)
        XCTAssertEqual(afterQuitTicket?.state, .pending)
    }

    func testHeadlessModelStoreAttachmentSkipsForegroundRecoveryObservers() async throws {
        let directory = wiltedTemporaryDirectory("background-headless-model")
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            preferences: WiltedMacTestPreferences.ephemeral(), backgroundExecution: true
        )
        let store = try LocalLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        model.store = store

        XCTAssertTrue(model.isBackgroundExecution)
        XCTAssertNil(model.manualCompletionRecoveryTask,
                     "attaching the existing store does not start GUI-only recovery")
        XCTAssertTrue(model.podcastPreparationTasks.isEmpty)
        await model.close()
    }

    private func makeStampedBundle(in directory: URL) throws -> Bundle {
        try XCTUnwrap(Bundle(url: makeStampedBundleURL(in: directory)))
    }

    private func makeStampedBundleURL(in directory: URL) throws -> URL {
        let bundle = directory.appendingPathComponent("WiltedFixture.app", isDirectory: true)
        let contents = bundle.appendingPathComponent("Contents", isDirectory: true)
        let executableDirectory = contents.appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: executableDirectory, withIntermediateDirectories: true)
        try Data("fixture executable".utf8).write(to: executableDirectory.appendingPathComponent("Wilted"))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: executableDirectory.appendingPathComponent("Wilted").path
        )
        try writeInfoPlist(in: bundle, version: "1")
        return bundle
    }

    private func writeInfoPlist(in bundle: URL, version: String, sourceCommit: String? = "fixture-source-commit") throws {
        let contents = bundle.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        var values: [String: Any] = [
            "CFBundleExecutable": "Wilted",
            "CFBundleIdentifier": "com.zerodelta.wilted.fixture",
            "CFBundleName": "WiltedFixture",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": version,
            "CFBundleVersion": "7"
        ]
        if let sourceCommit { values["WiltedSourceCommit"] = sourceCommit }
        try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
    }
}

private struct WiltedBackgroundParkedWorkRunner: PodcastPipelineRunning, Sendable {
    func run(
        request: Data,
        onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws -> Data {
        throw CocoaError(.featureUnsupported)
    }
}

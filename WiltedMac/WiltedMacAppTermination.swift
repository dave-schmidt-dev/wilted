import AppKit
import Foundation
import WiltedDomain
import WiltedProducer

/// What a normal quit has to finish before the process may exit.
///
/// The local step must succeed inside the budget or the quit is cancelled.
/// The network step only gets whatever budget remains. Pending cloud work is
/// already durable in the local outbox, so the network step never waits for
/// cloud success, and running out of time there does not cancel the quit.
@MainActor
protocol WiltedMacTerminationDraining: AnyObject {
    /// Distinguishes work still running from a slow playback save.
    var isProcessingForTermination: Bool { get }
    /// Pause now, stop admitting new work, then write the playhead,
    /// lifetime totals and in-flight download bytes. Throws when a write fails.
    func drainLocalWorkForTermination() async throws
    /// Cancel outstanding network generations, then close and join the
    /// library controllers.
    func closeNetworkWorkForTermination() async
    /// Undo what the drain stopped, because the app is staying open.
    func resumeAfterCancelledTermination()
}

extension WiltedMacTerminationDraining {
    var isProcessingForTermination: Bool { false }
}

/// Why a quit was cancelled.
enum WiltedMacTerminationFailure: Error, Equatable {
    case timedOut
    case processing
    case saveFailed(String)

    var message: String {
        switch self {
        case .timedOut: "Saving took longer than 10 seconds."
        case .processing: "An episode or daily report is still being prepared. Let it finish, then quit again."
        case let .saveFailed(detail): "Saving failed: \(detail)"
        }
    }
}

/// Runs a normal quit as `applicationShouldTerminate` → `terminateLater`:
/// drain the local work, close the network work, then reply exactly once.
///
/// A failed or timed-out local drain replies `false`, so the app stays open,
/// and offers a retry that quits again. Forced exits and crashes skip all of
/// this. They lose at most the disclosed tails: about 10 s of listening time
/// and 1 s of download bytes since the last periodic flush.
@MainActor
final class WiltedMacTerminationCoordinator {
    enum State: Equatable {
        case idle
        case draining
        case failed(WiltedMacTerminationFailure)
        case approved
    }

    static let localBudget: Duration = .seconds(10)

    private(set) var state: State = .idle
    private(set) var replies: [Bool] = []
    private weak var owner: (any WiltedMacTerminationDraining)?
    private let budget: Duration
    private let reply: @MainActor (Bool) -> Void
    private let presentFailure: @MainActor (WiltedMacTerminationFailure) -> Void
    private let dismissForPendingTermination: @MainActor () -> Void
    private let restoreAfterCancelledTermination: @MainActor () -> Void
    private let journal: WiltedMacTerminationJournal?
    private let sleep: @Sendable (Duration) async throws -> Void
    private var attempt: UInt64 = 0

    init(
        owner: any WiltedMacTerminationDraining,
        budget: Duration = WiltedMacTerminationCoordinator.localBudget,
        journal: WiltedMacTerminationJournal? = nil,
        reply: @escaping @MainActor (Bool) -> Void = { NSApplication.shared.reply(toApplicationShouldTerminate: $0) },
        dismissForPendingTermination: @escaping @MainActor () -> Void = {},
        restoreAfterCancelledTermination: @escaping @MainActor () -> Void = {},
        presentFailure: @escaping @MainActor (WiltedMacTerminationFailure) -> Void = WiltedMacTerminationAlert.present,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.owner = owner
        self.budget = budget
        self.journal = journal
        self.reply = reply
        self.dismissForPendingTermination = dismissForPendingTermination
        self.restoreAfterCancelledTermination = restoreAfterCancelledTermination
        self.presentFailure = presentFailure
        self.sleep = sleep
    }

    /// The delegate's answer. Starts at most one drain at a time. A repeated
    /// quit while one runs joins it rather than starting another, so there is
    /// still exactly one reply.
    func shouldTerminate() -> NSApplication.TerminateReply {
        journal?.record("should-terminate")
        switch state {
        case .approved:
            return .terminateNow
        case .draining:
            return .terminateLater
        case .idle, .failed:
            break
        }
        guard owner != nil else { return .terminateNow }
        state = .draining
        attempt &+= 1
        let current = attempt
        dismissForPendingTermination()
        Task { await self.drain(attempt: current) }
        return .terminateLater
    }

    private func drain(attempt current: UInt64) async {
        let started = ContinuousClock.now
        let local = await Self.withinBudget(budget, sleep: sleep) { [weak owner] in
            try await owner?.drainLocalWorkForTermination()
        }
        guard current == attempt, state == .draining else { return }
        if case let .failure(cause) = local {
            let failure = cause == .timedOut && owner?.isProcessingForTermination == true ? .processing : cause
            owner?.resumeAfterCancelledTermination()
            state = .failed(failure)
            send(false)
            restoreAfterCancelledTermination()
            journal?.record("failed", detail: failure.message)
            presentFailure(failure)
            return
        }
        journal?.record("local-drained")
        let remaining = budget - (ContinuousClock.now - started)
        if remaining > .zero {
            let network = await Self.withinBudget(remaining, sleep: sleep) { [weak owner] in
                await owner?.closeNetworkWorkForTermination()
            }
            if case .failure = network { journal?.record("network-join-abandoned") }
        }
        guard current == attempt, state == .draining else { return }
        state = .approved
        send(true)
    }

    private func send(_ answer: Bool) {
        replies.append(answer)
        journal?.record("reply", detail: answer ? "terminate" : "cancel")
        reply(answer)
    }

    /// Runs `work`, giving up after `budget`. On timeout the work is
    /// cancelled, and its late completion can no longer change the answer.
    /// `sleep` is the timer, so a test can expire the budget without waiting for it.
    static func withinBudget(
        _ budget: Duration,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        _ work: @escaping @MainActor () async throws -> Void
    ) async -> Result<Void, WiltedMacTerminationFailure> {
        let box = WiltedMacTerminationOutcome()
        return await withCheckedContinuation { continuation in
            box.continuation = continuation
            let worker = Task { @MainActor in
                do {
                    try await work()
                    box.resolve(.success(()))
                } catch {
                    box.resolve(.failure(.saveFailed(String(describing: error))))
                }
            }
            Task { @MainActor in
                try? await sleep(budget)
                if box.resolve(.failure(.timedOut)) { worker.cancel() }
            }
        }
    }
}

/// Resolves a budgeted wait once, whichever side finishes first.
@MainActor
private final class WiltedMacTerminationOutcome {
    var continuation: CheckedContinuation<Result<Void, WiltedMacTerminationFailure>, Never>?

    @discardableResult
    func resolve(_ result: Result<Void, WiltedMacTerminationFailure>) -> Bool {
        guard let continuation else { return false }
        self.continuation = nil
        continuation.resume(returning: result)
        return true
    }
}

/// The visible retry state for a cancelled quit.
@MainActor
enum WiltedMacTerminationAlert {
    static func present(_ failure: WiltedMacTerminationFailure) {
        // After the reply, on the next turn, so AppKit has left its
        // terminate-later state before a sheet or modal runs.
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.alertStyle = .warning
            if failure == .processing {
                alert.messageText = "Wilted stayed open to finish processing."
                alert.informativeText = failure.message
            } else {
                alert.messageText = "Wilted didn't quit because it couldn't finish saving."
                alert.informativeText = "\(failure.message) Wilted stays open so your place and statistics are kept."
            }
            alert.addButton(withTitle: "Try Quitting Again")
            alert.addButton(withTitle: "Keep Wilted Open")
            let respond: (NSApplication.ModalResponse) -> Void = { response in
                if response == .alertFirstButtonReturn { NSApplication.shared.terminate(nil) }
            }
            if let window = NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first(where: \.isVisible) {
                alert.beginSheetModal(for: window, completionHandler: respond)
            } else {
                respond(alert.runModal())
            }
        }
    }
}

/// Fixture-only record of what the quit path did, one JSON object per line.
/// A fixture process writes it so a separate test process can assert
/// delegate entry, the reply and the drained position after exit.
final class WiltedMacTerminationJournal: @unchecked Sendable {
    static let argument = "--wilted-termination-journal"
    static let failFirstDrainArgument = "--wilted-termination-fail-first-drain"
    static let fixtureWindowTraceArgument = "--wilted-ui-fixture-window-trace"
    static let fixtureStateDirectoryArgument = "--wilted-ui-fixture-state-directory"
    static let fixtureWindowTraceFilename = "ns-window-lifecycle.jsonl"

    let url: URL
    private let lock = NSLock()

    init(url: URL) { self.url = url }

    /// The journal a fixture launch asked for; nil for every normal launch.
    static func forLaunch(arguments: [String], isFixture: Bool) -> WiltedMacTerminationJournal? {
        guard isFixture, let index = arguments.firstIndex(of: argument),
              arguments.indices.contains(index + 1) else { return nil }
        return WiltedMacTerminationJournal(url: URL(fileURLWithPath: arguments[index + 1]))
    }

    /// The opt-in lifecycle trace is rooted only in an existing fixture state directory.
    static func windowLifecycleTraceForLaunch(
        arguments: [String], isFixture: Bool
    ) -> WiltedMacTerminationJournal? {
        guard isFixture,
              arguments.contains(fixtureWindowTraceArgument),
              let index = arguments.firstIndex(of: fixtureStateDirectoryArgument),
              arguments.indices.contains(index + 1) else { return nil }
        let directory = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return nil }
        return WiltedMacTerminationJournal(
            url: directory.appendingPathComponent(fixtureWindowTraceFilename)
        )
    }

    func record(_ event: String, detail: String? = nil, values: [String: String] = [:]) {
        var entry = values
        entry["event"] = event
        if let detail { entry["detail"] = detail }
        append(entry.mapValues { $0 as Any })
    }

    /// Records only native window geometry and visibility for an opted-in fixture.
    @MainActor
    func recordWindowLifecycle(_ event: String, application: NSApplication) {
        let windows = application.windows
        var entry: [String: Any] = [
            "event": event,
            "pid": ProcessInfo.processInfo.processIdentifier,
            "windowCount": windows.count,
            "appHidden": application.isHidden,
        ]
        let edit = application.mainMenu?.item(withTitle: "Edit")
        let find = edit?.submenu?.item(withTitle: "Find…")
            ?? edit?.submenu?.item(withTitle: "Find...")
        entry["editMenuPresent"] = edit != nil
        entry["editMenuEnabled"] = edit?.isEnabled ?? false
        entry["findMenuPresent"] = find != nil
        entry["findMenuEnabled"] = find?.isEnabled ?? false
        let exactFindItems = edit?.submenu?.items.filter { $0.title == "Find…" || $0.title == "Find..." } ?? []
        entry["findMenuExactMatchCount"] = exactFindItems.count
        entry["findMenuExactMatches"] = exactFindItems.map { item -> [String: Any] in
            ["title": item.title, "enabled": item.isEnabled, "keyEquivalent": item.keyEquivalent,
             "action": item.action.map { NSStringFromSelector($0) } ?? "nil",
             "targetClass": item.target.map { String(describing: type(of: $0)) } ?? "nil"]
        }
        entry["appActive"] = application.isActive
        entry["mainWindowPresent"] = application.mainWindow != nil
        let fieldEditor = application.keyWindow?.firstResponder as? NSTextView
        entry["firstResponderIsTextView"] = fieldEditor != nil
        entry["firstResponderIsFieldEditor"] = fieldEditor?.isFieldEditor ?? false
        for (index, window) in windows.enumerated() {
            let prefix = "window\(index)_"
            entry[prefix + "frameWidth"] = Double(window.frame.width)
            entry[prefix + "frameHeight"] = Double(window.frame.height)
            entry[prefix + "visible"] = window.isVisible
            entry[prefix + "key"] = window.isKeyWindow
            entry[prefix + "main"] = window.isMainWindow
            entry[prefix + "canBecomeMain"] = window.canBecomeMain
            entry[prefix + "onActiveSpace"] = window.isOnActiveSpace
        }
        append(entry)
    }

    private func append(_ entry: [String: Any]) {
        guard var line = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]) else { return }
        line.append(0x0A)
        lock.lock()
        defer { lock.unlock() }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        } else {
            try? line.write(to: url, options: .atomic)
        }
    }
}

/// The app delegate SwiftUI hosts through `NSApplicationDelegateAdaptor`.
/// It owns the termination answer and nothing else.
@MainActor
final class WiltedMacAppDelegate: NSObject, NSApplicationDelegate {
    /// Installed by `WiltedMacApp.init`. Nil in a hosted test run, where
    /// quitting must never wait on the owner's library.
    static var termination: WiltedMacTerminationCoordinator?
    static var windowLifecycleTrace: WiltedMacTerminationJournal?
    static weak var scheduleModel: WiltedMacModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.recordWindowLifecycle("did-finish-launch")
        Self.scheduleWindowLifecycleSnapshot("did-finish-launch-plus-1s", after: 1)
        Self.scheduleWindowLifecycleSnapshot("did-finish-launch-plus-5s", after: 5)
        Self.scheduleModel?.startDailyScheduleClock()
        Self.onLaunch?()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        Self.recordWindowLifecycle("did-become-active")
        Self.scheduleModel?.dailyScheduleDidBecomeActive()
    }

    private static func recordWindowLifecycle(_ event: String) {
        guard let windowLifecycleTrace else { return }
        windowLifecycleTrace.recordWindowLifecycle(event, application: NSApplication.shared)
    }

    private static func scheduleWindowLifecycleSnapshot(_ event: String, after delay: TimeInterval) {
        guard windowLifecycleTrace != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            Self.recordWindowLifecycle(event)
        }
    }

    /// Fixture hook: lets a fixture record that it is ready to be quit.
    static var onLaunch: (@MainActor () -> Void)?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Self.termination?.shouldTerminate() ?? .terminateNow
    }
}

extension WiltedMacModel: WiltedMacTerminationDraining {
    func drainLocalWorkForTermination() async throws {
        stopAdmittingWorkForTermination()
#if canImport(WiltedProducer)
        await cancelCloudPreparationsForTermination()
#endif
        try await waitForAutomaticEffectsForTermination()
        try await flushPlaybackForTermination()
#if canImport(WiltedProducer)
        // A natural end retires its episode after the successor starts; a
        // quit right after that start still writes the retirement here.
        await drainLibraryFollowUpsForTermination()
#endif
        try await cancelAndAwaitDownloadsForTermination()
    }

    var isProcessingForTermination: Bool {
        if case .active? = backgroundSession?.activeRunState() { return true }
        // A Cloud preparation never holds Quit: it is cancelled at once, not drained.
        return morningReport.state.isBuilding
            || podcastPreparationTasks.keys.contains { !cloudPreparationEpisodes.contains($0) }
    }

    /// A normal quit gives active preparations and reports up to ten seconds
    /// to finish, even when after-Quit scheduling is off. Parked jobs can wait.
    /// If the budget expires, the coordinator restores the app and admission.
    func waitForAutomaticEffectsForTermination() async throws {
        while true {
            try Task.checkCancellation()
            let runState = backgroundSession?.activeRunState()
            if case .uncertain? = runState {
                throw WiltedBackgroundOwnerError.workerStateUncertain
            }
            guard isProcessingForTermination else { return }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    func closeNetworkWorkForTermination() async {
        await closeLibraryControllersForTermination()
        // After the library closes, so its shutdown warnings reach the file. The periodic
        // pass keeps running, so a cancelled quit keeps archiving.
        await WiltedMacLogArchive.launch?.archivePass()
    }

    func resumeAfterCancelledTermination() {
#if canImport(WiltedProducer)
        SubprocessPodcastPipelineRunner.setAppTerminating(false)
#endif
        resumeAdmittingWorkAfterCancelledTermination()
    }
}

/// Fixture-only owner: optionally fails its first drain before writing
/// anything, and journals the drained playhead so a process test can compare
/// it with what the reopened store committed.
@MainActor
final class WiltedMacFixtureDrain: WiltedMacTerminationDraining {
    private let model: WiltedMacModel
    private let journal: WiltedMacTerminationJournal
    private var failsNext: Bool

    init(model: WiltedMacModel, journal: WiltedMacTerminationJournal, failsFirst: Bool) {
        self.model = model
        self.journal = journal
        failsNext = failsFirst
    }

    func drainLocalWorkForTermination() async throws {
        if failsNext {
            failsNext = false
            throw CocoaError(.fileWriteUnknown)
        }
        try await model.drainLocalWorkForTermination()
        let summary = try? await model.store?.lifetimeStatisticsSummary()
        journal.record("playhead", values: [
            "item": model.playback?.itemID?.rawValue ?? "",
            "revision": model.playback?.revisionID?.rawValue ?? "",
            "position": String(model.playback?.livePositionSeconds ?? -1),
            "summaryState": summary?.state.rawValue ?? "",
            "playedMilliseconds": String(summary?.measured.playedMilliseconds ?? -1),
        ])
    }

    func closeNetworkWorkForTermination() async { await model.closeNetworkWorkForTermination() }
    func resumeAfterCancelledTermination() { model.resumeAfterCancelledTermination() }
}

extension WiltedMacModel {
    /// A normal quit's playback step. The audio stops now, not behind the
    /// command queue, a Stop fences any pending start or selection so nothing
    /// starts afterwards, and the playhead and lifetime totals are written
    /// with their errors surfaced. A failure here cancels the quit.
    func flushPlaybackForTermination() async throws {
        stopAutomationTicker()
        stopArrivalFlagRetryTicker()
        stopDailyScheduleClock()
        cancelSeamMarker()
#if canImport(WiltedProducer)
        guard let playback else { return }
        _ = issuePlaybackCommand(.stop, pending: nil) { _ in }
        guard playback.revisionID != nil else { return }
        if playbackCommands.checkpoints.tailToken != nil {
            // Silence first; then queued checkpoints land before the quit's own.
            try? playback.pauseAudio()
            await joinPlaybackCheckpoints()
        }
        try await playback.handlePauseOrQuit()
        isPlaying = playback.liveIsPlaying
        try await playback.flushLifetimeMeasures()
        refreshPlaybackReadout()
        refreshLifetimeStatisticsAfterPlayback()
#endif
    }
}

extension WiltedMacAppDelegate {
    /// Wires the quit path for a launch. A hosted test run gets none, so the
    /// delegate answers `terminateNow` and the test host is never held open.
    /// A fixture launch with a journal records instead of showing an alert.
    static func installTermination(for model: WiltedMacModel, arguments: [String], hostsTests: Bool) {
        scheduleModel = hostsTests ? nil : model
        guard !hostsTests else { return }
        // A fixture session installs again for each fixture it switches to;
        // nothing from the previous fixture's quit path may survive that.
        fixtureOwner = nil
        onLaunch = nil
        guard let journal = WiltedMacTerminationJournal.forLaunch(
            arguments: arguments, isFixture: WiltedMacModel.isFixtureLaunch(arguments: arguments)
        ) else {
            termination = WiltedMacTerminationCoordinator(
                owner: model,
                dismissForPendingTermination: { NSApplication.shared.hide(nil) },
                restoreAfterCancelledTermination: { NSApplication.shared.unhide(nil) }
            )
            return
        }
        let owner = WiltedMacFixtureDrain(
            model: model, journal: journal,
            failsFirst: arguments.contains(WiltedMacTerminationJournal.failFirstDrainArgument)
        )
        fixtureOwner = owner
        termination = WiltedMacTerminationCoordinator(
            owner: owner, journal: journal,
            dismissForPendingTermination: { NSApplication.shared.hide(nil) },
            restoreAfterCancelledTermination: { NSApplication.shared.unhide(nil) },
            presentFailure: { _ in }
        )
        onLaunch = { [weak model] in
            Task { @MainActor in
                // Ready once the fixture is actually playing and has seeked,
                // so the quit has a position and listening time to save.
                for _ in 0..<400 where !(model?.playback?.liveIsPlaying ?? false) {
                    try? await Task.sleep(for: .milliseconds(25))
                }
                // The fixture backend's clock never advances on its own, so a
                // distinctive seek gives the quit a playhead worth saving.
                model?.seek(by: 37)
                for _ in 0..<200 where (model?.playback?.livePositionSeconds ?? 0) < 37 {
                    try? await Task.sleep(for: .milliseconds(25))
                }
                // The listening the quit must save: the playback clock moves on
                // now, so ready needs no wait.
                model?.playback?.advanceListeningClockForFixture(by: 1.5)
                journal.record("ready", values: [
                    "pid": String(ProcessInfo.processInfo.processIdentifier),
                    "playing": String(model?.playback?.liveIsPlaying ?? false),
                ])
            }
        }
    }

    /// Keeps a fixture's owner alive; the coordinator holds its owner weakly.
    private static var fixtureOwner: WiltedMacFixtureDrain?
}

import AppKit
import Darwin
import Dispatch
import Foundation
import os
import WiltedLibrary
import WiltedProducer

/// The long-lived, signed LaunchAgent. Idle lifetime owns only its clock and
/// invalidation observers; library ownership begins inside a delivered event.
@MainActor
enum WiltedBackgroundClock {
    nonisolated static let argument = "--wilted-background-clock"
    private static var activeRuntime: WiltedBackgroundClockRuntime?

    static func run(arguments: [String] = ProcessInfo.processInfo.arguments) async -> Int32 {
        guard arguments.count == 2, arguments.last == argument,
              !WiltedMacModel.hostsTests else { return 64 }
        let runtime = WiltedBackgroundClockRuntime()
        activeRuntime = runtime
        guard runtime.start() else { return 1 }
        return 0
    }

    /// A momentary metadata read failure does not prove an app replacement.
    /// Never end the helper process while it owns an active library session.
    static func shouldRetire(
        launched: WiltedBackgroundReadiness.FileIdentity?,
        current: WiltedBackgroundReadiness.FileIdentity?,
        ownsLibrary: Bool
    ) -> Bool {
        guard !ownsLibrary, let launched, let current else { return false }
        return launched != current
    }
}

@MainActor
private final class WiltedBackgroundClockRuntime {
    private static let log = Logger(subsystem: "com.zerodelta.wilted.mac", category: "BackgroundClock")
    private var ownsLibrary = false
    private let directory: URL?
    private let launchedExecutable: WiltedBackgroundReadiness.FileIdentity?
    private let processIdentity: WiltedBackgroundClockStatus.ProcessIdentity?
    private let startedAt = Date()
    private let handoff: WiltedBackgroundClockHandoff?
    private var executableWatch: WiltedBackgroundClockExecutableWatch?
    private var readinessCoordinator: WiltedWindowReadinessCoordinator?
    private lazy var scheduleClock = WiltedScheduleClock(
        settings: { Self.currentSettings() },
        fire: { [weak self] event in await self?.handle(event) },
        deadlineDidChange: { [weak self] deadline, revision in
            self?.writeReceipt(deadline: deadline, revision: revision)
        }
    )

    init() {
        let stateDirectory = try? WiltedBackgroundOwner.productionDirectory()
        if let stateDirectory {
            try? WiltedBackgroundOwner.prepareDirectory(stateDirectory)
        }
        directory = stateDirectory
        handoff = stateDirectory.map(WiltedBackgroundClockHandoff.init(directory:))
        if let executableURL = Bundle.main.executableURL {
            launchedExecutable = try? WiltedBackgroundReadiness.FileIdentity(url: executableURL)
        } else {
            launchedExecutable = nil
        }
        processIdentity = try? WiltedBackgroundClockStatus.ProcessIdentity(processID: getpid())
    }

    func start() -> Bool {
        guard launchedExecutable != nil, processIdentity != nil, directory != nil else {
            Self.log.error("Cannot confirm the installed clock at launch. Requesting a fresh start.")
            if let directory { WiltedBackgroundWarning.write(.stateUnavailable, in: directory) }
            return false
        }
        writeReceipt(deadline: nil, revision: 0)
        executableWatch = WiltedBackgroundClockExecutableWatch { [weak self] in
            self?.exitForReplacementIfNeeded()
        }
        executableWatch?.start()
        scheduleClock.start()
        Task { @MainActor [weak self] in await self?.resumeExistingOpeningIfNeeded() }
        return true
    }

    private static func currentSettings() -> WiltedAutomationSettings {
        _ = UserDefaults.standard.synchronize()
        return WiltedMacModel.loadAutomationSettings(from: .standard)
    }

    private func readiness(in directory: URL) -> WiltedWindowReadinessCoordinator {
        if let coordinator = readinessCoordinator { return coordinator }
        let coordinator = WiltedWindowReadinessCoordinator.production(
            directory: directory, preferences: .standard
        )
        readinessCoordinator = coordinator
        return coordinator
    }

    private func writeReceipt(deadline: Date?, revision: UInt64) {
        guard let directory, let launchedExecutable, let processIdentity else { return }
        try? WiltedBackgroundClockStatus.write(
            process: processIdentity,
            executable: launchedExecutable,
            startedAt: startedAt,
            nextDeadline: deadline,
            nextEvent: scheduleClock.nextEventDescription,
            revision: revision,
            in: directory
        )
    }

    private func exitForReplacementIfNeeded() {
        guard WiltedBackgroundClock.shouldRetire(
            launched: launchedExecutable, current: currentExecutable, ownsLibrary: ownsLibrary
        ) else { return }
        Self.log.notice("The installed Wilted executable changed. Retiring its previous clock.")
        scheduleClock.stop()
        handoff?.invalidate()
        executableWatch?.stop()
        if let directory, let launchedExecutable, let processIdentity {
            WiltedBackgroundClockStatus.clearIfOwned(
                by: processIdentity, executable: launchedExecutable, in: directory
            )
        }
        Darwin.exit(0)
    }

    private var currentExecutable: WiltedBackgroundReadiness.FileIdentity? {
        guard let url = Bundle.main.executableURL else { return nil }
        return try? WiltedBackgroundReadiness.FileIdentity(url: url)
    }

    private var isCurrentExecutable: Bool {
        guard let launchedExecutable else { return false }
        return launchedExecutable == currentExecutable
    }

    private func resumeExistingOpeningIfNeeded() async {
        guard isCurrentExecutable, let directory,
              case let .offPeak(window) = Self.currentSettings().processingPolicy else { return }
        let date = Date()
        let ledger = WiltedOffPeakLedger(directory: directory)
        guard let opening = WiltedOffPeakSchedule.currentOpening(for: window, at: date),
              let batch = try? await ledger.perform({ try $0.current(window: window, now: date) }),
              batch.opening == opening, batch.members?.isEmpty != true else { return }
        // The ledger proves this opening came from a real alarm. The model's
        // idempotent signal returns the exact frozen state and cannot add work.
        scheduleClock.resume(.offPeak(opening: opening))
    }

    private func handle(_ event: WiltedScheduleClock.Event) async {
        exitForReplacementIfNeeded()
        guard let directory else { return }
        guard isCurrentExecutable else {
            WiltedBackgroundWarning.write(.stateUnavailable, in: directory)
            return
        }
        switch event {
        case let .preWindow(opening):
            // The checks never touch the library, so no ownership is taken.
            guard case let .offPeak(window) = Self.currentSettings().processingPolicy,
                  WiltedOffPeakSchedule.nextOpening(for: window, after: Date()) == opening,
                  WiltedBackgroundService.isEnabled(preferences: .standard) else { return }
            _ = await readiness(in: directory).runBeforeWindow(
                opening: opening, settings: Self.currentSettings(), now: Date()
            )

        case let .offPeak(opening):
            let current = Self.currentSettings()
            guard case let .offPeak(window) = current.processingPolicy,
                  WiltedOffPeakSchedule.currentOpening(for: window, at: Date()) == opening else { return }
            guard WiltedBackgroundService.isEnabled(preferences: .standard) else {
                WiltedBackgroundWarning.write(.serviceNotEnabled, in: directory)
                return
            }
            let libraryURL = directory.appendingPathComponent("library.sqlite")
            guard WiltedBackgroundReadiness.isCurrent(in: directory, libraryURL: libraryURL) else {
                WiltedBackgroundWarning.write(.readinessMissing, in: directory)
                return
            }
            do {
                guard let batch = try await WiltedOffPeakLedger(directory: directory).signalAtAlarm(
                    opening: opening, window: window, now: Date(), afterQuit: true
                ), batch.members?.isEmpty != true else { return }
            } catch {
                WiltedBackgroundWarning.write(.stateUnavailable, in: directory)
                return
            }
            // Real work exists. Reuse the pre-window result when it still
            // matches, otherwise rerun now, and attach it to the window record.
            _ = await readiness(in: directory).ensureForOpening(
                opening: opening, settings: Self.currentSettings(), now: Date(),
                isStillCurrent: { [weak self] in self?.eventIsStillValid(event, directory: directory) == true }
            )
            await acquireAndRun(event, directory: directory)

        case let .report(scheduled):
            guard Self.reportStillScheduled(scheduled),
                  WiltedBackgroundService.isEnabled(preferences: .standard) else { return }
            let libraryURL = directory.appendingPathComponent("library.sqlite")
            guard WiltedBackgroundReadiness.isCurrent(in: directory, libraryURL: libraryURL) else {
                WiltedBackgroundWarning.write(.readinessMissing, in: directory)
                return
            }
            await acquireAndRun(event, directory: directory)
            guard Self.reportStillScheduled(scheduled), afterQuitIsEnabled(in: directory) else { return }
            do {
                try WiltedBackgroundReportClaims(directory: directory).recordMissedIfUnclaimed(
                    scheduled: scheduled, now: Date(),
                    legacyDay: UserDefaults.standard.string(forKey: WiltedMorningReportController.lastRunPreferenceKey)
                )
            } catch {
                WiltedBackgroundWarning.write(.stateUnavailable, in: directory)
            }
        }
    }

    private static func reportStillScheduled(_ scheduled: Date) -> Bool {
        let settings = currentSettings()
        return settings.reportEnabled && MorningReportSchedule.scheduledDate(
            on: scheduled, at: settings.reportTime, calendar: .current
        ) == scheduled
    }

    private func afterQuitIsEnabled(in directory: URL) -> Bool {
        WiltedBackgroundService.isEnabled(preferences: .standard)
            && WiltedBackgroundReadiness.isCurrent(
                in: directory, libraryURL: directory.appendingPathComponent("library.sqlite")
            )
    }

    private func eventIsStillValid(_ event: WiltedScheduleClock.Event, directory: URL) -> Bool {
        guard isCurrentExecutable, afterQuitIsEnabled(in: directory) else { return false }
        switch event {
        case .preWindow:
            return false
        case let .offPeak(opening):
            guard case let .offPeak(window) = Self.currentSettings().processingPolicy else { return false }
            return WiltedOffPeakSchedule.currentOpening(for: window, at: Date()) == opening
        case let .report(scheduled):
            let now = Date()
            guard Self.reportStillScheduled(scheduled), Calendar.current.isDate(scheduled, inSameDayAs: now)
            else { return false }
            let elapsed = now.timeIntervalSince(scheduled)
            return (0...MorningReportSchedule.missedRunWindow).contains(elapsed)
        }
    }

    private func acquireAndRun(_ event: WiltedScheduleClock.Event, directory: URL) async {
        var races = 0
        while eventIsStillValid(event, directory: directory) {
            if WiltedBackgroundHandoff.foregroundIsWaiting(in: directory) { return }
            let owner = WiltedBackgroundOwner(directory: directory)
            do {
                if try owner.tryBackgroundOwnership() {
                    await runOwned(event, directory: directory, owner: owner)
                    return
                }
                if WiltedBackgroundHandoff.foregroundIsWaiting(in: directory) { return }
                guard let lockName = try owner.contendedBackgroundLockName() else {
                    races += 1
                    guard races <= 3 else {
                        WiltedBackgroundWarning.write(.stateUnavailable, in: directory)
                        return
                    }
                    await Task.yield()
                    continue
                }
                // Park the handoff, not the daily clock. The foreground app
                // can own the library across several independent alarms.
                handoff?.enqueue(event, blockedBy: lockName) { [weak self] pending in
                    self?.scheduleClock.resume(pending)
                }
                return
            } catch {
                WiltedBackgroundWarning.write(.stateUnavailable, in: directory)
                return
            }
        }
    }

    private func runOwned(
        _ event: WiltedScheduleClock.Event,
        directory: URL,
        owner: WiltedBackgroundOwner
    ) async {
        ownsLibrary = true
        defer {
            owner.release()
            ownsLibrary = false
            exitForReplacementIfNeeded()
        }
        guard eventIsStillValid(event, directory: directory),
              !WiltedBackgroundHandoff.foregroundIsWaiting(in: directory) else { return }
        do {
            guard try await WiltedBackgroundRuntime.waitForWorkerDrain(in: directory, timeout: .seconds(2)) else {
                WiltedBackgroundWarning.write(.workerStillRunning, in: directory)
                return
            }
            guard eventIsStillValid(event, directory: directory),
                  !WiltedBackgroundHandoff.foregroundIsWaiting(in: directory) else { return }
            let libraryURL = directory.appendingPathComponent("library.sqlite")
            let store = try LocalLibraryStore(url: libraryURL, migrate: false)
            let session = WiltedBackgroundSession.background(directory: directory)
            defer { session.releaseActivity() }
            let model = WiltedMacModel(
                arguments: [], stateDirectoryOverride: directory, preferences: .standard,
                backgroundExecution: true
            )
            model.store = store
            let now = Date()
            try await session.reconcileInterruptedRun(in: store, now: now)
            try? session.history.reconcileForegroundRuns(at: Date())
            guard eventIsStillValid(event, directory: directory), !session.shouldYield else { return }
            switch event {
            case .preWindow:
                break
            case let .offPeak(opening):
                try await model.runOffPeakOpening(opening, session: session, now: { Date() })
            case .report:
                await model.runBackgroundReportIfDue(session: session, now: Date())
            }
            WiltedBackgroundWarning.clear(in: directory)
        } catch WiltedBackgroundOwnerError.workerStateUncertain {
            WiltedBackgroundWarning.write(.interruptedRun, in: directory)
        } catch {
            WiltedBackgroundWarning.write(.stateUnavailable, in: directory)
        }
    }
}

/// Watches only the containing directories. An unrelated sibling change is
/// harmless; the clock exits only when this running image no longer matches.
@MainActor
private final class WiltedBackgroundClockExecutableWatch {
    private let changed: @MainActor () -> Void
    private var sources: [DispatchSourceFileSystemObject] = []

    init(changed: @escaping @MainActor () -> Void) {
        self.changed = changed
    }

    func start(bundle: Bundle = .main) {
        guard let executable = bundle.executableURL else { return }
        let directories = [
            executable.deletingLastPathComponent(),
            bundle.bundleURL.deletingLastPathComponent()
        ]
        for url in Set(directories.map(\.standardizedFileURL)) {
            let fd = Darwin.open(url.path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .delete, .rename, .revoke],
                queue: .main
            )
            source.setEventHandler { [weak self] in
                Task { @MainActor [weak self] in self?.changed() }
            }
            source.setCancelHandler { Darwin.close(fd) }
            source.resume()
            sources.append(source)
        }
    }

    func stop() {
        sources.forEach { $0.cancel() }
        sources.removeAll()
    }
}

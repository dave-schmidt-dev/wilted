import Darwin
import Foundation
#if WILTED_BACKGROUND_FIXTURE && !WILTED_CLOUDKIT_LIVE
import WiltedDomain
import WiltedProducer
#endif

/// A disposable subprocess harness compiled into the Mac Debug product only.
/// Production builds recognize the switch but reject it before app startup.
enum WiltedBackgroundFixture {
    static let argument = "--wilted-background-fixture"

    static func preferencesSuiteName(in directory: URL) -> String {
        "com.zerodelta.Wilted.background-fixture.\(directory.lastPathComponent)"
    }

#if WILTED_BACKGROUND_FIXTURE && !WILTED_CLOUDKIT_LIVE

    static let isCompiled = true

    @MainActor
    static func run(arguments: [String]) async -> Int32 {
        guard arguments.count == 4, arguments[1] == argument,
              let mode = FixtureMode(rawValue: arguments[3]) else { return 64 }
        let directory = URL(fileURLWithPath: arguments[2], isDirectory: true).standardizedFileURL
        guard WiltedMacTemporaryState.markedTestRoot(containing: directory) == directory,
              let production = try? WiltedBackgroundOwner.productionDirectory(),
              production.standardizedFileURL != directory else { return 64 }
        do { try WiltedBackgroundOwner.prepareDirectory(directory) }
        catch { return 73 }

        switch mode {
        case .compete:
            return compete(in: directory)
        case .foreground:
            return await takeForeground(in: directory)
        case .helper:
            return await runHelper(in: directory)
        case .hold:
            return await holdForHandoff(in: directory)
        }
    }

    /// Called only from the real SwiftUI App initializer. A subprocess fixture
    /// test asserts this marker remains absent.
    @MainActor
    static func recordForegroundAppInitialization(arguments: [String]) {
        guard arguments.contains(argument), arguments.indices.contains(2) else { return }
        let directory = URL(fileURLWithPath: arguments[2], isDirectory: true)
        try? Data("entered\n".utf8).write(
            to: directory.appendingPathComponent("fixture-foreground-app-init"), options: .atomic
        )
    }

    private enum FixtureMode: String {
        case helper, hold, compete, foreground
    }

    @MainActor
    private static func compete(in directory: URL) -> Int32 {
        let owner = WiltedBackgroundOwner(directory: directory)
        do {
            guard try owner.tryBackgroundOwnership() else {
                try marker("fixture-contender-blocked", in: directory)
                return 0
            }
            defer { owner.release() }
            guard createOnce("fixture-store-opened", in: directory) else { return 74 }
            try marker("fixture-contender-opened", in: directory)
            return 0
        } catch { return 75 }
    }

    @MainActor
    private static func takeForeground(in directory: URL) async -> Int32 {
        let owner = WiltedBackgroundOwner(directory: directory)
        do {
            try await owner.waitForForegroundOwnership()
            defer { owner.release() }
            try marker("fixture-foreground-acquired", in: directory)
            let deadline = ContinuousClock.now + .seconds(20)
            while !FileManager.default.fileExists(atPath: directory.appendingPathComponent("fixture-release-foreground").path) {
                guard ContinuousClock.now < deadline else { return 76 }
                try await Task.sleep(for: .milliseconds(50))
            }
            return 0
        } catch { return 77 }
    }

    @MainActor
    private static func runHelper(in directory: URL) async -> Int32 {
        let owner = WiltedBackgroundOwner(directory: directory)
        do {
            guard try owner.tryBackgroundOwnership() else {
                try marker("fixture-helper-blocked", in: directory)
                return 0
            }
            defer { owner.release() }
            guard try await WiltedBackgroundRuntime.waitForWorkerDrain(in: directory, timeout: .seconds(2)) else {
                try marker("fixture-helper-worker-busy", in: directory)
                return 0
            }
            let libraryURL = directory.appendingPathComponent("library.sqlite")
            guard FileManager.default.fileExists(atPath: libraryURL.path),
                  let preferences = UserDefaults(suiteName: preferencesSuiteName(in: directory)) else { return 74 }
            let store = try LocalLibraryStore(url: libraryURL, migrate: false)
            let model = WiltedMacModel(
                arguments: [],
                stateDirectoryOverride: directory,
                podcastPipelineRunnerFactory: { WiltedBackgroundFixtureNoChangeRunner() },
                preferences: preferences,
                backgroundExecution: true
            )
            model.store = store
            let session = WiltedBackgroundSession(directory: directory, enabled: { true })
            guard createOnce("fixture-store-opened", in: directory) else { return 74 }
            try marker("fixture-helper-started", in: directory)
            guard case let .offPeak(window) = WiltedMacModel.loadAutomationSettings(from: preferences).processingPolicy,
                  let opening = WiltedOffPeakSchedule.currentOpening(for: window, at: Date()) else { return 75 }
            try await model.runOffPeakOpening(opening, session: session, now: { Date() })
            try marker("fixture-helper-finished", in: directory)
            return 0
        } catch { return 79 }
    }

    @MainActor
    private static func holdForHandoff(in directory: URL) async -> Int32 {
        let owner = WiltedBackgroundOwner(directory: directory)
        do {
            guard try owner.tryBackgroundOwnership() else {
                try marker("fixture-helper-blocked", in: directory)
                return 0
            }
            defer { owner.release() }
            let session = WiltedBackgroundSession(directory: directory, enabled: { true })
            let event = WiltedBackgroundHistory.Event(
                kind: .episode, title: "Fixture episode", startedAt: Date(), outcome: .running, afterQuit: true
            )
            try session.begin(event, episodeID: "fixture-episode", sequence: 1, attempt: 1)
            session.progress("Preparing", for: event.id)
            try marker("fixture-helper-started", in: directory)

            let deadline = ContinuousClock.now + .seconds(20)
            while !session.stopRequested(for: event.id) && !session.shouldYield {
                guard ContinuousClock.now < deadline else { return 78 }
                try await Task.sleep(for: .milliseconds(50))
            }
            let stopped = session.exactStopRequested(for: event.id)
            let terminal = WiltedBackgroundHistory.Event(
                id: event.id, kind: event.kind, title: event.title, startedAt: event.startedAt,
                finishedAt: Date(), outcome: stopped ? .stopped : .completed,
                reason: stopped ? .stoppedByUser : nil, afterQuit: true
            )
            try session.finish(terminal)
            try marker(stopped ? "fixture-helper-stopped" : "fixture-helper-yielded", in: directory)
            return 0
        } catch { return 79 }
    }

    private static func marker(_ name: String, in directory: URL) throws {
        try Data("ok\n".utf8).write(to: directory.appendingPathComponent(name), options: .atomic)
    }

    private static func createOnce(_ name: String, in directory: URL) -> Bool {
        let descriptor = Darwin.open(
            directory.appendingPathComponent(name).path,
            O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
            mode_t(S_IRUSR | S_IWUSR)
        )
        guard descriptor >= 0 else { return false }
        let bytes = Array("opened\n".utf8)
        _ = bytes.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
        _ = Darwin.close(descriptor)
        return true
    }

    private struct WiltedBackgroundFixtureNoChangeRunner: PodcastPipelineRunning {
        func run(
            request: Data,
            onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void
        ) async throws -> Data {
            guard let object = try JSONSerialization.jsonObject(with: request) as? [String: Any],
                  let audioPath = object["audioPath"] as? String, !audioPath.isEmpty else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return try JSONSerialization.data(withJSONObject: [
                "ok": true,
                "protocolVersion": 2,
                "report": ["outcome": "disabled", "rawNominations": []],
                "audioPath": audioPath,
                "timing": "none",
                "cues": [],
                "audioChanged": false,
                "removedSeconds": 0,
                "adSegments": [],
                "keepIntervals": []
            ], options: [.sortedKeys])
        }
    }
#else
    static let isCompiled = false
#endif
}

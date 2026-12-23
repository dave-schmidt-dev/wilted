import Foundation
import Darwin
import ObjectiveC

#if canImport(WiltedProducer)
import WiltedProducer
#endif

/// A fixture directory this process created and may therefore remove.
///
/// Overrides are deliberately excluded: a caller can share one across model
/// instances to simulate a relaunch, and production state is never temporary.
final class WiltedMacTemporaryState {
    typealias OwnerMarkerWriter = (URL) throws -> Void

    fileprivate struct FixtureDirectoryIdentity: Equatable {
        let device: UInt64
        let inode: UInt64
    }

    private static let ownershipFile = ".wilted-fixture-owner"
    private static let testRootFile = ".wilted-model-test-root"
    // A marked XCTest root owns its models until awaited teardown. A fixture
    // writer can retain only its store, so weak model references cannot drain
    // that writer after a test drops its last local model reference.
    @MainActor private static var modelsByTestRoot: [String: [WiltedMacModel]] = [:]
    let directory: URL
    /// Present only when the fixture factory created this exact directory.
    /// The marker remains the recovery proof for a later process; this identity
    /// permits this live instance to close an otherwise unmarked root safely.
    private let createdDirectoryIdentity: FixtureDirectoryIdentity?
    /// Trusted at creation through the existing runner proof, never marker presence alone.
    private let managedByTestRunner: Bool
    private(set) var ownerMarkerWriteError: Error? = nil
    private var isClosed = false

    fileprivate init(
        directory: URL,
        createdDirectoryIdentity: FixtureDirectoryIdentity?,
        managedByTestRunner: Bool = false,
        markerWriter: OwnerMarkerWriter = WiltedMacTemporaryState.writeOwnerMarker
    ) {
        self.directory = directory
        self.createdDirectoryIdentity = createdDirectoryIdentity
        self.managedByTestRunner = managedByTestRunner
        guard createdDirectoryIdentity != nil else { return }
        do {
            try markerWriter(directory)
        } catch {
            ownerMarkerWriteError = error
        }
    }

    static func writeOwnerMarker(at directory: URL) throws {
        let owner = "pid=\(ProcessInfo.processInfo.processIdentifier)\n"
        try Data(owner.utf8).write(to: directory.appendingPathComponent(ownershipFile))
    }

    func closeSynchronously(fileManager: FileManager = .default) {
        guard !isClosed else { return }
        isClosed = true
        // Only the existing terminal-host gate can unlink this SQLite root.
        guard !managedByTestRunner else { return }
        // This check binds cleanup to the factory's exact live directory. The
        // owner marker remains required for stale-process sweeping below.
        guard let createdDirectoryIdentity,
              Self.matchesCreatedFixtureDirectory(
                  directory, identity: createdDirectoryIdentity, fileManager: fileManager
              )
        else { return }
        // A drained model can still have a retained SwiftData container. Retire
        // database roots under their PID marker; the dead-owner sweep reclaims
        // them later. Exact owned media-only roots can still close immediately.
        guard !["library.sqlite", "library.sqlite-wal", "library.sqlite-shm"].contains(where: {
            fileManager.fileExists(atPath: directory.appendingPathComponent($0).path)
        }) else { return }
        try? fileManager.removeItem(at: directory)
    }

    private static func matchesCreatedFixtureDirectory(
        _ directory: URL,
        identity: FixtureDirectoryIdentity,
        fileManager: FileManager
    ) -> Bool {
        guard directory.lastPathComponent.hasPrefix("wilted-ui-fixture-"),
              (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true,
              directoryIdentity(at: directory) == identity
        else { return false }
        return true
    }

    fileprivate static func directoryIdentity(at directory: URL) -> FixtureDirectoryIdentity? {
        directory.withUnsafeFileSystemRepresentation { path -> FixtureDirectoryIdentity? in
            guard let path else { return nil }
            var metadata = stat()
            guard lstat(path, &metadata) == 0,
                  metadata.st_mode & S_IFMT == S_IFDIR
            else { return nil }
            return FixtureDirectoryIdentity(device: UInt64(metadata.st_dev), inode: UInt64(metadata.st_ino))
        }
    }

    fileprivate static func createFixtureDirectory(at directory: URL) -> FixtureDirectoryIdentity? {
        guard directory.withUnsafeFileSystemRepresentation({ path in
            guard let path else { return false }
            return mkdir(path, mode_t(S_IRWXU)) == 0
        }) else { return nil }
        return directoryIdentity(at: directory)
    }

    static func isOwnedFixtureDirectory(_ directory: URL, fileManager: FileManager = .default) -> Bool {
        guard directory.lastPathComponent.hasPrefix("wilted-ui-fixture-"),
              (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true,
              let data = try? Data(contentsOf: directory.appendingPathComponent(ownershipFile)),
              String(data: data, encoding: .utf8)?.hasPrefix("pid=") == true
        else { return false }
        return true
    }

    static func ownerIsLive(_ directory: URL) -> Bool? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(ownershipFile)),
              let value = String(data: data, encoding: .utf8)?.split(separator: "=").last,
              let pid = Int32(value.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0
        else { return nil }
        if kill(pid, 0) == 0 { return true }
        return errno == ESRCH ? false : nil
    }

    static func markTestRoot(_ directory: URL, fileManager: FileManager = .default) throws {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("owned-by-xctest\n".utf8).write(to: directory.appendingPathComponent(testRootFile))
    }

    static func isMarkedTestRoot(_ directory: URL, fileManager: FileManager = .default) -> Bool {
        fileManager.fileExists(atPath: directory.appendingPathComponent(testRootFile).path)
    }

    static func markedTestRoot(containing directory: URL) -> URL? {
        let candidate = directory.standardizedFileURL
        if isMarkedTestRoot(candidate) { return candidate }
        let parent = candidate.deletingLastPathComponent()
        return isMarkedTestRoot(parent) ? parent : nil
    }

    @MainActor static func register(_ model: WiltedMacModel, forTestRoot root: URL) {
        let key = root.standardizedFileURL.path
        var models = modelsByTestRoot[key] ?? []
        if !models.contains(where: { $0 === model }) { models.append(model) }
        modelsByTestRoot[key] = models
    }

    /// XCTest calls this before removing its marked root. It deliberately
    /// releases the root's ownership only after awaiting its finite writers.
    @MainActor static func closeRegisteredModels(forTestRoot root: URL) async {
        let key = root.standardizedFileURL.path
        let models = modelsByTestRoot.removeValue(forKey: key) ?? []
        for model in models {
            await model.close()
        }
    }

    @MainActor static func unregister(_ model: WiltedMacModel, forTestRoot root: URL) {
        let key = root.standardizedFileURL.path
        guard var models = modelsByTestRoot[key] else { return }
        models.removeAll { $0 === model }
        if models.isEmpty { modelsByTestRoot[key] = nil }
        else { modelsByTestRoot[key] = models }
    }
}

#if canImport(WiltedProducer)
/// Settles work captured before a model deinitializes without retaining the
/// model itself. A fixture writer can retain its store after the model goes
/// away, so its owned directory must outlive that writer.
@MainActor
func closeOwnedTemporaryStateAfterDeinit(
    _ temporaryState: WiltedMacTemporaryState?,
    voidTasks: [Task<Void, Never>],
    downloadTasks: [Task<PodcastDownloadResult, Error>],
    automation: WiltedAutomationCoordinator?,
    preferencesSuite: String? = nil
) async {
    for task in voidTasks {
        await task.value
    }
    for task in downloadTasks {
        _ = try? await task.value
    }
    await automation?.cancel()
    temporaryState?.closeSynchronously()
    if let preferencesSuite { UserDefaults().removePersistentDomain(forName: preferencesSuite) }
}
#endif

extension WiltedMacModel {
#if canImport(WiltedProducer)
    static func makeOwnedFixtureState(
        in explicitParent: URL? = nil,
        markerWriter: @escaping WiltedMacTemporaryState.OwnerMarkerWriter = WiltedMacTemporaryState.writeOwnerMarker
    ) -> WiltedMacTemporaryState {
        let managed = explicitParent == nil && hostsTests
        let parent: URL
        if managed {
            do {
                guard let supplied = ProcessInfo.processInfo.environment["WILTED_TEST_TMPDIR"] else {
                    fatalError("XCTest fixture requires the runner-owned temporary parent")
                }
                parent = try WiltedMacTestRootOwnership.parent(rawValue: supplied)
            } catch { fatalError("Invalid XCTest fixture parent: \(error)") }
        } else {
            parent = explicitParent ?? FileManager.default.temporaryDirectory
        }
        sweepStaleFixtureDirectories(in: parent)
        sweepStaleFixturePreferenceSuites()
        let prefix = managed ? "wilted-mac-test-ui-fixture" : "wilted-ui-fixture"
        let directory = parent.appendingPathComponent(
            "\(prefix)-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)", isDirectory: true)
        guard managed else { return makeOwnedFixtureState(at: directory, markerWriter: markerWriter) }
        guard let identity = WiltedMacTemporaryState.createFixtureDirectory(at: directory) else {
            fatalError("Could not create XCTest fixture root")
        }
        do {
            try WiltedMacTestRootOwnership.bindCreatedRoot(directory, parent: parent)
            guard try WiltedMacTestRootOwnership.isManaged(directory) else {
                fatalError("XCTest fixture requires verified runner ownership")
            }
        } catch { fatalError("Invalid XCTest fixture ownership: \(error)") }
        return WiltedMacTemporaryState(directory: directory, createdDirectoryIdentity: identity,
            managedByTestRunner: true, markerWriter: markerWriter)
    }

    static func makeOwnedFixtureState(
        at directory: URL,
        markerWriter: @escaping WiltedMacTemporaryState.OwnerMarkerWriter = WiltedMacTemporaryState.writeOwnerMarker
    ) -> WiltedMacTemporaryState {
        let createdDirectoryIdentity = WiltedMacTemporaryState.createFixtureDirectory(at: directory)
        return WiltedMacTemporaryState(
            directory: directory,
            createdDirectoryIdentity: createdDirectoryIdentity,
            markerWriter: markerWriter
        )
    }

    /// Explicit teardown is the correctness path. It settles all finite work
    /// before removing only a root this fixture created itself.
    func close() async {
        if let temporaryStateCloseTask {
            await temporaryStateCloseTask.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.finishClosingTemporaryState()
        }
        temporaryStateCloseTask = task
        await task.value
    }

    private func finishClosingTemporaryState() async {
        isClosingTemporaryState = true
        cancelPendingTemporaryStateWork()
        await waitForPendingTemporaryStateWork()
        if let registeredTestRoot {
            WiltedMacTemporaryState.unregister(self, forTestRoot: registeredTestRoot)
        }
        temporaryState?.closeSynchronously()
        if let fixturePreferencesSuite { UserDefaults().removePersistentDomain(forName: fixturePreferencesSuite) }
        temporaryStateCloseTask = nil
    }

    func cancelPendingTemporaryStateWork() {
        stopLibrarySync()
#if canImport(WiltedProducer)
        stopDailyScheduleClock()
        preparationRetryTimers.values.forEach { $0.cancel() }
        preparationRetryTimers.removeAll()
        stopBulletinsWithoutResuming()
        cancelPlaybackPresentation()
        processorRunsRefreshTask?.cancel()
#endif
        startupTask?.cancel()
        preparationTask?.cancel()
        podcastRefreshTask?.cancel()
        bootstrapRecoveryTask?.cancel()
        statisticsTask?.cancel()
        linkClassificationTask?.cancel()
        podcastSubscriptionClassificationTask?.cancel()
        fixturePodcastInstallTask?.cancel()
        fixtureInstallTask?.cancel()
        playbackOperationTask?.cancel()
        importedPositionLibraryReloadTask?.cancel()
        manualCompletionRecoveryTask?.cancel()
        manualCompletionExpiryTask?.cancel()
        undoToast.withdrawAll()
        larderAdditionTask?.cancel()
        cloudPrepareReloadTask?.cancel()
        for task in podcastDownloadTasks.values { task.cancel() }
        for task in podcastPreparationTasks.values { task.cancel() }
        for task in podcastRestoreTasks.values { task.cancel() }
        for task in subscriptionWriteTasks.values { task.cancel() }
        for task in playbackPresentationTasks.values { task.cancel() }
        cancelAutomationForTemporaryState()
    }

    func waitForPendingTemporaryStateWork() async {
        let startup = startupTask
        await startup?.value
        // Stops watching Google runs; the runs themselves go on.
        await stopCloudPreparationLifecycle()
        for task in Array(cloudPreparationTasks.values) { await task.value }
        // Startup can schedule a recovery or refresh after its first await.
        // Drain two post-start snapshots so that child work cannot outlive a
        // root merely because it appeared after the original cancellation.
        for _ in 0..<2 {
            let preparation = preparationTask
            let refresh = podcastRefreshTask
            let recovery = bootstrapRecoveryTask
            let statistics = statisticsTask
            let classification = linkClassificationTask
            let subscriptionClassification = podcastSubscriptionClassificationTask
            let fixtureInstall = fixturePodcastInstallTask
            let articleFixtureInstall = fixtureInstallTask
            let playbackOperation = playbackOperationTask
            let importedPositionReload = importedPositionLibraryReloadTask
#if canImport(WiltedProducer)
            let processorRefresh = processorRunsRefreshTask
#endif
            let completionRecovery = manualCompletionRecoveryTask
            let completionExpiry = manualCompletionExpiryTask
            let larderAddition = larderAdditionTask
            let downloads = Array(podcastDownloadTasks.values)
            let preparations = Array(podcastPreparationTasks.values)
            let restores = Array(podcastRestoreTasks.values)
            let subscriptionWrites = Array(subscriptionWriteTasks.values)
            let presentations = Array(playbackPresentationTasks.values)
            await preparation?.value
            await refresh?.value
            await recovery?.value
            await statistics?.value
            await classification?.value
            await subscriptionClassification?.value
            await fixtureInstall?.value
            await articleFixtureInstall?.value
            await playbackOperation?.value
            await importedPositionReload?.value
#if canImport(WiltedProducer)
            await processorRefresh?.value
            await libraryFollowUps.drain()
#endif
            await completionRecovery?.value
            await completionExpiry?.value
            await larderAddition?.value
            for task in downloads { _ = try? await task.value }
            for task in preparations { await task.value }
            for task in restores { await task.value }
            for task in subscriptionWrites { await task.value }
            for task in presentations { await task.value }
        }
        // A drained command can queue one last checkpoint after the snapshots.
        await joinPlaybackCheckpoints()
        await waitForAutomationForTemporaryState()
        await waitForLibrarySyncShutdown()
    }

    // MARK: Normal quit

    /// Stops admitting new work for a quit: the same gate fixture teardown
    /// uses, so refreshes, feed decisions, intake, automation and every
    /// playback command but Pause and Stop are refused while the drain runs.
    func stopAdmittingWorkForTermination() {
        terminationAdmission = WiltedMacTerminationAdmission(
            wasClosing: isClosingTemporaryState,
            librarySyncWasRunning: librarySyncController != nil
        )
        isClosingTemporaryState = true
        stopDailyScheduleClock()
#if canImport(WiltedProducer)
        stopBulletinsWithoutResuming()
#endif
    }

    /// Cancels in-flight podcast downloads and waits for each to finish. A
    /// cancelled download writes its received bytes on its terminal path.
    func cancelAndAwaitDownloadsForTermination() async throws {
        let downloads = podcastDownloadTasks
        // A user Cancel that already happened keeps its explicit disposition.
        for (id, task) in downloads where !task.isCancelled {
            interruptedTerminationDownloads.insert(id)
        }
        await automation?.cancel()
        for task in downloads.values { task.cancel() }
        var firstFailure: Error?
        for task in downloads.values {
            do { _ = try await task.value }
            catch is PodcastDownloadCoordinatorError { /* Classified transfer outcome is durable. */ }
            catch is CancellationError {}
            catch { if firstFailure == nil { firstFailure = error } }
        }
        if let firstFailure { throw firstFailure }
    }

    /// Retained independently of admission reopening after a timed-out quit;
    /// the matching download clears its reason only after terminal writes.
    func downloadWasInterruptedForTermination(_ id: String) -> Bool {
        interruptedTerminationDownloads.contains(id)
    }

    func clearDownloadTerminationInterruption(_ id: String) {
        interruptedTerminationDownloads.remove(id)
    }

    private var interruptedTerminationDownloads: Set<String> {
        get { objc_getAssociatedObject(self, &terminationDownloadInterruptionKey) as? Set<String> ?? [] }
        set { objc_setAssociatedObject(self, &terminationDownloadInterruptionKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    /// The quit was cancelled: admit work again, unless a fixture teardown
    /// had already closed admission, and restart what the drain stopped.
    func resumeAdmittingWorkAfterCancelledTermination() {
        guard let admission = terminationAdmission else { return }
        terminationAdmission = nil
        guard !admission.wasClosing, temporaryStateCloseTask == nil else { return }
        isClosingTemporaryState = false
        startDailyScheduleClock()
        Task { await dailyScheduleDidBecomeReady() }
        startAutomationTicker()
        startArrivalFlagRetryTicker()
        // The drain stopped watching Google runs; they went on regardless.
        trackCloudPreparationOperation { [weak self] in await self?.beginCloudPreparationLifecycle() }
        if admission.librarySyncWasRunning { startLibrarySyncIfEnabled() }
    }

    /// True from the Quit drain's first step until a cancelled quit reopens admission.
    var isQuitInProgress: Bool { terminationAdmission != nil }

    private var terminationAdmission: WiltedMacTerminationAdmission? {
        get { objc_getAssociatedObject(self, &terminationAdmissionKey) as? WiltedMacTerminationAdmission }
        set { objc_setAssociatedObject(self, &terminationAdmissionKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }
#endif
}

/// What admission looked like before a quit drain closed it.
private final class WiltedMacTerminationAdmission {
    let wasClosing: Bool
    let librarySyncWasRunning: Bool

    init(wasClosing: Bool, librarySyncWasRunning: Bool) {
        self.wasClosing = wasClosing
        self.librarySyncWasRunning = librarySyncWasRunning
    }
}

private nonisolated(unsafe) var terminationAdmissionKey: UInt8 = 0

private nonisolated(unsafe) var terminationDownloadInterruptionKey: UInt8 = 0

private nonisolated(unsafe) var backgroundOwnerKey: UInt8 = 0
private nonisolated(unsafe) var backgroundSessionKey: UInt8 = 0
private nonisolated(unsafe) var backgroundExecutionKey: UInt8 = 0

extension WiltedMacModel {
    /// Retains the process lock without adding stored state to the model.
    @MainActor var backgroundOwner: WiltedBackgroundOwner? {
        get { objc_getAssociatedObject(self, &backgroundOwnerKey) as? WiltedBackgroundOwner }
        set { objc_setAssociatedObject(self, &backgroundOwnerKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    @MainActor var backgroundSession: WiltedBackgroundSession? {
        get { objc_getAssociatedObject(self, &backgroundSessionKey) as? WiltedBackgroundSession }
        set { objc_setAssociatedObject(self, &backgroundSessionKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    /// Headless helper mode is injected at initialization without adding a
    /// stored property to the already large model.
    @MainActor var isBackgroundExecution: Bool {
        get { (objc_getAssociatedObject(self, &backgroundExecutionKey) as? NSNumber)?.boolValue ?? false }
        set { objc_setAssociatedObject(self, &backgroundExecutionKey, NSNumber(value: newValue), .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }
}

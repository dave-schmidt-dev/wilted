import Foundation

/// Stored state for Cloud preparation, kept together so the model file stays small.
@MainActor
final class WiltedCloudKeepState {
    /// Cloud spend-note writes Quit waits for.
    let noteWrites = WiltedCloudNoteWrites()
    /// Episodes whose preparation uses Google Cloud: Quit cancels them at once rather than waiting.
    var cloudPreparationEpisodes: Set<String> = []
    /// The out-of-process Cloud prepare tracker, and the seams tests and fixtures use.
    var cloudPrepareTrackerStorage: WiltedCloudPrepareTracker?
    var cloudPrepareNowOverride: (@Sendable () -> Date)?
    var cloudPrepareLauncherOverride: (any WiltedCloudStartLaunching)?
    var cloudPrepareHostOverride: WiltedCloudPrepareHost?
    var cloudPrepareAskWorkerOverride: (@Sendable (Data) async throws -> Data)?
    var cloudPrepareWakeObserver: (center: NotificationCenter, token: NSObjectProtocol)?
    /// Row presentation for marked Cloud tickets, reapplied over library reloads.
    var cloudPreparationRowStates: [String: WiltedMacCloudPrepareRowState] = [:]
    /// Bumped on each row change so a slower reload cannot overwrite a newer report.
    var cloudPreparationRowGeneration: Int = 0
    /// Request ID currently owning each episode's row, and finite local Cloud work.
    var cloudPreparationOpenRequestIDs: [String: String] = [:]
    var cloudPreparationTasks: [UUID: Task<Void, Never>] = [:]
    var cloudPrepareReloadTask: Task<Void, Never>?
}

extension WiltedMacModel {
    var cloudNoteWrites: WiltedCloudNoteWrites { cloudKeep.noteWrites }
    var cloudPreparationEpisodes: Set<String> {
        get { cloudKeep.cloudPreparationEpisodes }
        set { cloudKeep.cloudPreparationEpisodes = newValue }
    }
    var cloudPrepareTrackerStorage: WiltedCloudPrepareTracker? {
        get { cloudKeep.cloudPrepareTrackerStorage }
        set { cloudKeep.cloudPrepareTrackerStorage = newValue }
    }
    var cloudPrepareNowOverride: (@Sendable () -> Date)? {
        get { cloudKeep.cloudPrepareNowOverride }
        set { cloudKeep.cloudPrepareNowOverride = newValue }
    }
    var cloudPrepareLauncherOverride: (any WiltedCloudStartLaunching)? {
        get { cloudKeep.cloudPrepareLauncherOverride }
        set { cloudKeep.cloudPrepareLauncherOverride = newValue }
    }
    var cloudPrepareHostOverride: WiltedCloudPrepareHost? {
        get { cloudKeep.cloudPrepareHostOverride }
        set { cloudKeep.cloudPrepareHostOverride = newValue }
    }
    var cloudPrepareAskWorkerOverride: (@Sendable (Data) async throws -> Data)? {
        get { cloudKeep.cloudPrepareAskWorkerOverride }
        set { cloudKeep.cloudPrepareAskWorkerOverride = newValue }
    }
    var cloudPrepareWakeObserver: (center: NotificationCenter, token: NSObjectProtocol)? {
        get { cloudKeep.cloudPrepareWakeObserver }
        set { cloudKeep.cloudPrepareWakeObserver = newValue }
    }
    var cloudPreparationRowStates: [String: WiltedMacCloudPrepareRowState] {
        get { cloudKeep.cloudPreparationRowStates }
        set { cloudKeep.cloudPreparationRowStates = newValue }
    }
    var cloudPreparationRowGeneration: Int {
        get { cloudKeep.cloudPreparationRowGeneration }
        set { cloudKeep.cloudPreparationRowGeneration = newValue }
    }
    var cloudPreparationOpenRequestIDs: [String: String] {
        get { cloudKeep.cloudPreparationOpenRequestIDs }
        set { cloudKeep.cloudPreparationOpenRequestIDs = newValue }
    }
    var cloudPreparationTasks: [UUID: Task<Void, Never>] {
        get { cloudKeep.cloudPreparationTasks }
        set { cloudKeep.cloudPreparationTasks = newValue }
    }
    var cloudPrepareReloadTask: Task<Void, Never>? {
        get { cloudKeep.cloudPrepareReloadTask }
        set { cloudKeep.cloudPrepareReloadTask = newValue }
    }
}

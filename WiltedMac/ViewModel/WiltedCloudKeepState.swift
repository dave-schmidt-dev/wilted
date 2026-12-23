import Foundation
import Observation

/// Stored state for Cloud preparation, kept together so the model file stays small.
@MainActor @Observable
final class WiltedCloudKeepState {
    /// Cloud spend-note writes Quit waits for.
    @ObservationIgnored let noteWrites = WiltedCloudNoteWrites()
    /// Episodes whose preparation uses Google Cloud: Quit cancels them at once rather than waiting.
    @ObservationIgnored var cloudPreparationEpisodes: Set<String> = []
    /// The out-of-process Cloud prepare tracker, and the seams tests and fixtures use.
    @ObservationIgnored var cloudPrepareTrackerStorage: WiltedCloudPrepareTracker?
    @ObservationIgnored var cloudPrepareNowOverride: (@Sendable () -> Date)?
    @ObservationIgnored var cloudPrepareLauncherOverride: (any WiltedCloudStartLaunching)?
    @ObservationIgnored var cloudPrepareHostOverride: WiltedCloudPrepareHost?
    @ObservationIgnored var cloudPrepareAskWorkerOverride: (@Sendable (Data) async throws -> Data)?
    @ObservationIgnored var cloudPrepareWakeObserver: (center: NotificationCenter, token: NSObjectProtocol)?
    /// Row presentation for marked Cloud tickets, reapplied over library reloads.
    @ObservationIgnored var cloudPreparationRowStates: [String: WiltedMacCloudPrepareRowState] = [:]
    /// Bumped on each row change so a slower reload cannot overwrite a newer report.
    @ObservationIgnored var cloudPreparationRowGeneration: Int = 0
    /// Request ID currently owning each episode's row, and finite local Cloud work.
    @ObservationIgnored var cloudPreparationOpenRequestIDs: [String: String] = [:]
    @ObservationIgnored var cloudPreparationTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var cloudPrepareReloadTask: Task<Void, Never>?
    /// Ticket cancellations still being saved: a new Keep of the same episode waits for them.
    @ObservationIgnored var withdrawals: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    /// The spending record could not be read at launch, so saved tickets still wait to be resumed.
    @ObservationIgnored var resumeIsOwed = false
    /// One-time Gemini confirmation sheet state and revision counter for Settings.
    var isPresentingGoogleAIConsent = false
    var googleAIConsentRevision = 0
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

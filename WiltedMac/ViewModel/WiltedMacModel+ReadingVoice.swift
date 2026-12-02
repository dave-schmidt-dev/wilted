import AppKit
import Foundation
import Observation
import WiltedLibrary
import WiltedProducer

private nonisolated(unsafe) var readingVoiceSelectionKey: UInt8 = 0

@MainActor
@Observable
final class WiltedMacReadingVoiceSelection {
    static let preferenceKey = "wilted.headlines.readingVoiceID"
    static let headlinePreferenceKey = "wilted.reports.headlineVoiceID"
    static let weatherPreferenceKey = "wilted.reports.weatherVoiceID"
    static let morningReportPreferenceKey = "wilted.reports.morningReportVoiceID"

    @ObservationIgnored private let preferences: UserDefaults
    @ObservationIgnored private let availabilityChecker: @Sendable () async -> [ApprovedReadingVoiceID: ArticleVoiceAvailability]
    @ObservationIgnored private var availabilityTask: Task<[ApprovedReadingVoiceID: ArticleVoiceAvailability], Never>?
    @ObservationIgnored private var availabilityTaskID: UUID?
    private(set) var selectedReadingVoiceID: String?
    private(set) var headlineVoiceID: ApprovedReadingVoiceID
    private(set) var weatherVoiceID: ApprovedReadingVoiceID
    private(set) var morningReportVoiceID: ApprovedReadingVoiceID
    private(set) var cachedAvailabilities: [ApprovedReadingVoiceID: ArticleVoiceAvailability] = [:]

    init(
        preferences: UserDefaults,
        availabilityChecker: @escaping @Sendable () async -> [ApprovedReadingVoiceID: ArticleVoiceAvailability] = {
            ArticleNarrationCoordinator().availabilities()
        }
    ) {
        self.preferences = preferences
        self.availabilityChecker = availabilityChecker
        // Retired clone IDs and unknown values become Heart; an unset story voice defaults to Heart
        // so narration works out of the box.
        selectedReadingVoiceID = Self.storedVoice(forKey: Self.preferenceKey, in: preferences).rawValue
        headlineVoiceID = Self.storedVoice(forKey: Self.headlinePreferenceKey, in: preferences)
        weatherVoiceID = Self.storedVoice(forKey: Self.weatherPreferenceKey, in: preferences)
        morningReportVoiceID = Self.storedVoice(forKey: Self.morningReportPreferenceKey, in: preferences)
    }

    /// An approved stored voice is kept as is; anything else is rewritten to Heart.
    private static func storedVoice(forKey key: String, in preferences: UserDefaults) -> ApprovedReadingVoiceID {
        if let stored = preferences.string(forKey: key), let voice = ApprovedReadingVoiceID(rawValue: stored) {
            return voice
        }
        preferences.set(ApprovedReadingVoiceID.heart.rawValue, forKey: key)
        return .heart
    }

    var selectedVoice: ApprovedReadingVoiceID? {
        selectedReadingVoiceID.flatMap(ApprovedReadingVoiceID.init(rawValue:))
    }

    var readingVoiceRevision: String? {
        selectedVoice.map(ArticleNarrationCoordinator.voiceRevision(for:))
    }

    func select(_ rawValue: String?) {
        guard let rawValue, let voice = ApprovedReadingVoiceID(rawValue: rawValue) else {
            selectedReadingVoiceID = nil
            preferences.removeObject(forKey: Self.preferenceKey)
            return
        }
        selectedReadingVoiceID = voice.rawValue
        preferences.set(voice.rawValue, forKey: Self.preferenceKey)
    }

    func selectHeadlineVoice(_ voice: ApprovedReadingVoiceID) {
        headlineVoiceID = voice
        preferences.set(voice.rawValue, forKey: Self.headlinePreferenceKey)
    }

    func selectWeatherVoice(_ voice: ApprovedReadingVoiceID) {
        weatherVoiceID = voice
        preferences.set(voice.rawValue, forKey: Self.weatherPreferenceKey)
    }

    func selectMorningReportVoice(_ voice: ApprovedReadingVoiceID) {
        morningReportVoiceID = voice
        preferences.set(voice.rawValue, forKey: Self.morningReportPreferenceKey)
    }

    func availability(for voice: ApprovedReadingVoiceID) -> ArticleVoiceAvailability? {
        cachedAvailabilities[voice]
    }

    /// Checks local voice files off the render path and coalesces concurrent refreshes.
    func refreshAvailability() async {
        let task: Task<[ApprovedReadingVoiceID: ArticleVoiceAvailability], Never>
        let taskID: UUID
        if let availabilityTask, let availabilityTaskID {
            task = availabilityTask
            taskID = availabilityTaskID
        } else {
            cachedAvailabilities = [:]
            let checker = availabilityChecker
            task = Task.detached(priority: .utility) { await checker() }
            taskID = UUID()
            availabilityTask = task
            availabilityTaskID = taskID
        }

        let result = await task.value
        guard availabilityTaskID == taskID else { return }
        cachedAvailabilities = result
        availabilityTask = nil
        availabilityTaskID = nil
    }

    var selectedStatus: String {
        guard let voice = selectedVoice else { return "Choose a voice for stories you queue." }
        guard let availability = availability(for: voice) else { return "Checking voice availability…" }
        switch availability {
        case .available: return "\(voice.displayName) is ready for story narration."
        case .missingRuntime: return "The local narration runtime is unavailable."
        }
    }

    var selectedVoiceIsAvailable: Bool {
        guard let selectedVoice else { return false }
        return isAvailable(availability(for: selectedVoice))
    }

    func availabilityText(for voice: ApprovedReadingVoiceID) -> String {
        guard let availability = availability(for: voice) else { return "Checking…" }
        return switch availability {
        case .available: "Ready"
        case .missingRuntime: "Runtime unavailable"
        }
    }

    func isAvailable(_ availability: ArticleVoiceAvailability?) -> Bool {
        guard let availability else { return false }
        if case .available = availability { return true }
        return false
    }
}

extension WiltedMacModel {
    var readingVoiceSelection: WiltedMacReadingVoiceSelection {
        if let state = objc_getAssociatedObject(self, &readingVoiceSelectionKey) as? WiltedMacReadingVoiceSelection {
            return state
        }
        let state = WiltedMacReadingVoiceSelection(preferences: preferences)
        objc_setAssociatedObject(self, &readingVoiceSelectionKey, state, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return state
    }

    /// Raw stable voice ID shared with the local request and narration services.
    var selectedReadingVoiceID: String? { readingVoiceSelection.selectedReadingVoiceID }

    var headlineVoiceID: ApprovedReadingVoiceID { readingVoiceSelection.headlineVoiceID }

    var weatherVoiceID: ApprovedReadingVoiceID { readingVoiceSelection.weatherVoiceID }

    var morningReportVoiceID: ApprovedReadingVoiceID { readingVoiceSelection.morningReportVoiceID }

    /// Local voice/model/runtime revision attached to queued requests.
    var readingVoiceRevision: String? { readingVoiceSelection.readingVoiceRevision }

    func selectReadingVoice(_ rawValue: String?) {
        readingVoiceSelection.select(rawValue)
        bulletinHub.readingVoiceSelectionChanged()
    }

    func selectHeadlineVoice(_ voice: ApprovedReadingVoiceID) {
        readingVoiceSelection.selectHeadlineVoice(voice)
        bulletinHub.readingVoiceSelectionChanged()
    }

    func selectWeatherVoice(_ voice: ApprovedReadingVoiceID) {
        readingVoiceSelection.selectWeatherVoice(voice)
        bulletinHub.readingVoiceSelectionChanged()
    }

    func selectMorningReportVoice(_ voice: ApprovedReadingVoiceID) {
        readingVoiceSelection.selectMorningReportVoice(voice)
        bulletinHub.readingVoiceSelectionChanged()
    }

    func readingVoiceAvailability(for voice: ApprovedReadingVoiceID) -> ArticleVoiceAvailability? {
        readingVoiceSelection.availability(for: voice)
    }

    func readingVoiceAvailabilityText(for voice: ApprovedReadingVoiceID) -> String {
        readingVoiceSelection.availabilityText(for: voice)
    }

    func readingVoiceIsAvailable(_ voice: ApprovedReadingVoiceID) -> Bool {
        readingVoiceSelection.isAvailable(readingVoiceAvailability(for: voice))
    }

    func refreshReadingVoiceAvailability() async {
        await readingVoiceSelection.refreshAvailability()
    }

    /// The UI action fixes its queue anchor at the moment the listener presses Listen next.
    func requestListenNext(_ story: LibraryHeadlineStory) {
        let anchor = playback?.itemID
        Task { @MainActor [weak self] in
            guard let self else { return }
            do { try await listenNextRequest(story: story, anchorID: anchor) }
            catch { /* The request presentation object carries the visible failure state. */ }
        }
    }

    func openReadingVoiceSettings() {
        selectedNavigation = .settings
        settingsSection = .reports
    }
}

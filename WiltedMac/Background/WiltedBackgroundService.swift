import Foundation
import ServiceManagement
import Observation

/// The explicit user preference and Service Management adapter for the login item.
enum WiltedBackgroundService {
    static let plistName = "com.zerodelta.wilted.mac.background.plist"
    static let consentPreferenceKey = "wilted.background.afterQuit.consent"

    enum Status: Equatable {
        case enabled, requiresApproval, notRegistered, notFound, unsupported, unknown

        var isApproved: Bool { self == .enabled }
    }

    enum ChangeError: Error {
        case unavailable, registrationDidNotTakeEffect
    }

    static func status() -> Status {
        guard #available(macOS 13.0, *) else { return .unsupported }
        return switch SMAppService.agent(plistName: plistName).status {
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notRegistered: .notRegistered
        case .notFound: .notFound
        @unknown default: .unknown
        }
    }

    /// Registration alone is not consent; startup and status reads never register the service.
    static func isEnabled(preferences: UserDefaults) -> Bool {
        isEnabled(preferences: preferences, status: status())
    }

    static func isEnabled(preferences: UserDefaults, status: Status) -> Bool {
        preferences.bool(forKey: consentPreferenceKey) && status.isApproved
    }

    /// A bundled agent can report notFound before its first registration.
    /// Only the explicit Settings action may ask macOS to create that record.
    @MainActor
    static func requestRegistration(from current: Status, register: () throws -> Status) throws -> Status {
        switch current {
        case .notRegistered, .notFound: return try register()
        case .enabled, .requiresApproval: return current
        case .unsupported, .unknown: throw ChangeError.unavailable
        }
    }

    /// Called only from the visible Settings switch after a direct user action.
    @MainActor
    static func setEnabled(_ enabled: Bool, preferences: UserDefaults) async throws -> Status {
        guard #available(macOS 13.0, *) else { throw ChangeError.unavailable }
        let service = SMAppService.agent(plistName: plistName)
        if enabled {
            let current = try requestRegistration(from: status()) {
                try service.register()
                return status()
            }
            switch current {
            case .enabled, .requiresApproval:
                preferences.set(true, forKey: consentPreferenceKey)
                return current
            case .notRegistered, .notFound, .unsupported, .unknown:
                preferences.set(false, forKey: consentPreferenceKey)
                throw ChangeError.registrationDidNotTakeEffect
            }
        }

        // Revoke app-side authority before asking launchd to remove the item.
        preferences.set(false, forKey: consentPreferenceKey)
        if service.status == .enabled || service.status == .requiresApproval {
            try await service.unregister()
        }
        return status()
    }

    @MainActor
    static func openLoginItems() {
        guard #available(macOS 13.0, *) else { return }
        SMAppService.openSystemSettingsLoginItems()
    }
}

@MainActor
protocol WiltedBackgroundServiceClient {
    func status() -> WiltedBackgroundService.Status
    var clockIsCurrent: Bool { get }
    func isEnabled(preferences: UserDefaults) -> Bool
    func setEnabled(_ enabled: Bool, preferences: UserDefaults) async throws -> WiltedBackgroundService.Status
    func openLoginItems()
}

@MainActor
extension WiltedBackgroundServiceClient {
    var clockIsCurrent: Bool { true }
}

@MainActor
struct WiltedSystemBackgroundServiceClient: WiltedBackgroundServiceClient {
    let libraryURL: URL

    func status() -> WiltedBackgroundService.Status { WiltedBackgroundService.status() }
    var clockIsCurrent: Bool {
        WiltedBackgroundClockStatus.isCurrent(in: libraryURL.deletingLastPathComponent())
    }
    func isEnabled(preferences: UserDefaults) -> Bool {
        WiltedBackgroundService.isEnabled(preferences: preferences)
            && clockIsCurrent
            && WiltedBackgroundReadiness.isCurrent(
                in: libraryURL.deletingLastPathComponent(), libraryURL: libraryURL
            )
    }
    func setEnabled(
        _ enabled: Bool, preferences: UserDefaults
    ) async throws -> WiltedBackgroundService.Status {
        try await WiltedBackgroundService.setEnabled(enabled, preferences: preferences)
    }
    func openLoginItems() { WiltedBackgroundService.openLoginItems() }
}

@MainActor
@Observable
final class WiltedBackgroundSettingsController {
    private let preferences: UserDefaults
    private let service: any WiltedBackgroundServiceClient
    private let history: WiltedBackgroundHistory

    private(set) var optedIn: Bool
    private(set) var serviceStatus: WiltedBackgroundService.Status
    private(set) var isChanging = false
    private(set) var events: [WiltedBackgroundHistory.Event] = []
    private(set) var showsAllHistory = false
    private(set) var historyIsUnavailable = false
    private(set) var historyErrorMessage: String?
    private(set) var changeMessage: String?

    init(
        preferences: UserDefaults,
        service: any WiltedBackgroundServiceClient,
        history: WiltedBackgroundHistory
    ) {
        self.preferences = preferences
        self.service = service
        self.history = history
        self.optedIn = preferences.bool(forKey: WiltedBackgroundService.consentPreferenceKey)
        self.serviceStatus = service.status()
        refreshHistory()
    }

    var isEnabled: Bool { service.isEnabled(preferences: preferences) }
    var visibleEvents: [WiltedBackgroundHistory.Event] {
        Array(events.prefix(showsAllHistory ? events.count : 5))
    }

    func toggleHistoryExpansion() { showsAllHistory.toggle() }

    /// Refreshes current OS state on activation without changing registration or consent.
    func refresh() {
        serviceStatus = service.status()
        optedIn = preferences.bool(forKey: WiltedBackgroundService.consentPreferenceKey)
        refreshHistory()
    }

    func setEnabled(_ enabled: Bool) async {
        guard !isChanging else { return }
        isChanging = true
        changeMessage = nil
        defer { isChanging = false }
        do {
            serviceStatus = try await service.setEnabled(enabled, preferences: preferences)
            optedIn = preferences.bool(forKey: WiltedBackgroundService.consentPreferenceKey)
        } catch {
            serviceStatus = service.status()
            optedIn = preferences.bool(forKey: WiltedBackgroundService.consentPreferenceKey)
            changeMessage = enabled
                ? "Wilted could not enable the Login Item. Check Login Items, then try again."
                : "Wilted will not start after quitting. Check Login Items to finish turning it off."
        }
    }

    func openLoginItems() { service.openLoginItems() }

    func refreshHistory() {
        do {
            events = try history.load()
            historyIsUnavailable = false
            historyErrorMessage = nil
        } catch let error as WiltedBackgroundHistory.HistoryError {
            events = []
            historyIsUnavailable = true
            switch error {
            case .lockUnavailable:
                historyErrorMessage = "Another Wilted task is updating history. Refresh in a moment."
            case .unreadable:
                historyErrorMessage = "History could not be read. Your saved records were left untouched. Try Refresh."
            case .oversized:
                historyErrorMessage = "History is too large to open. Your saved records were left untouched."
            }
        } catch {
            events = []
            historyIsUnavailable = true
            historyErrorMessage = "History could not be read. Your saved records were left untouched. Try Refresh."
        }
    }

    var statusMessage: String {
        if !optedIn {
            if serviceStatus == .enabled || serviceStatus == .requiresApproval {
                return "After Quit is off in Wilted, but its Login Item remains registered. It cannot start work. Open Login Items to remove it."
            }
            return "After Quit is off. Keep Wilted open for scheduled work."
        }
        switch serviceStatus {
        case .enabled:
            guard service.clockIsCurrent else {
                return "Wilted’s current clock is not running. Turn After Quit off and on to reload its Login Item."
            }
            guard isEnabled else {
                return "Wilted couldn’t confirm that this library is ready for work after Quit. Reopen Wilted before relying on the schedule."
            }
            return "After Quit is on. Stay logged in and keep this Mac awake."
        case .requiresApproval:
            return "Wilted will not run after quitting until you approve it in System Settings → General → Login Items."
        case .notRegistered:
            return "Wilted is not registered. Turn this switch off and on to retry, or check System Settings → General → Login Items."
        case .notFound:
            return "macOS can’t find Wilted’s Login Item. Turn this switch off and on to retry."
        case .unsupported:
            return "After Quit needs macOS 13 or later. Automatic work runs while Wilted is open."
        case .unknown:
            return "Wilted could not confirm Login Item approval. Check System Settings → General → Login Items."
        }
    }

    var canOpenLoginItems: Bool {
        (optedIn && serviceStatus != .enabled)
            || (!optedIn && (serviceStatus == .enabled || serviceStatus == .requiresApproval))
            || changeMessage != nil
    }
}

/// A no-op adapter used in fixture launches and test hosts so no test can touch Login Items.
@MainActor
struct WiltedIsolatedBackgroundServiceClient: WiltedBackgroundServiceClient {
    func status() -> WiltedBackgroundService.Status { .notRegistered }
    func isEnabled(preferences: UserDefaults) -> Bool { false }
    func setEnabled(
        _ enabled: Bool, preferences: UserDefaults
    ) async throws -> WiltedBackgroundService.Status {
        throw WiltedBackgroundService.ChangeError.unavailable
    }
    func openLoginItems() {}
}

import Foundation
import Observation
import UserNotifications

/// The reader's opt-in and the last failure Wilted already alerted, kept in
/// one file so the app and the after-Quit helper agree about what was said.
struct WiltedReadinessAlertsState: Codable, Equatable, Sendable {
    var isEnabled = false
    /// Non-nil after an alert; cleared by recovery. Older per-reason values
    /// also mean this failure streak was already alerted.
    var lastAlertedFailureID: String? = nil
}

/// Reads and writes the alerts state under the window ledger's cross-process
/// lock. A missing or damaged file reads as the safe default and the next
/// write replaces it.
struct WiltedReadinessAlertsStore: Sendable {
    static let fileName = "readiness-alerts.json"
    private let file: WiltedLockedFile

    init(directory: URL) {
        file = WiltedLockedFile(
            directory: directory, fileName: Self.fileName,
            lockName: WiltedWindowLedger.lockName, maximumBytes: 16 * 1024
        )
    }

    func load() async -> WiltedReadinessAlertsState {
        (try? await file.perform { file in
            try file.withLock { Self.read(file) }
        }) ?? WiltedReadinessAlertsState()
    }

    /// One atomic read-modify-write. Nil means the locked update did not
    /// land; a caller that claims an alert treats nil as "not claimed".
    func update<Value: Sendable>(
        _ change: @escaping @Sendable (inout WiltedReadinessAlertsState) -> Value
    ) async -> Value? {
        try? await file.perform { file in
            try file.withLock { () -> Value in
                var state = Self.read(file)
                let value = change(&state)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                try file.write(try encoder.encode(state))
                return value
            }
        }
    }

    private static func read(_ file: WiltedLockedFile) -> WiltedReadinessAlertsState {
        guard let data = try? file.read(),
              let state = try? JSONDecoder().decode(WiltedReadinessAlertsState.self, from: data)
        else { return WiltedReadinessAlertsState() }
        return state
    }
}

/// The notification surface, so tests inject a fake and production talks to
/// UserNotifications. Asking and posting are separate on purpose: only the
/// app's Preparing toggle ever asks, while both processes post while granted.
struct WiltedReadinessNotificationSink: Sendable {
    var isAuthorized: @Sendable () async -> Bool
    var requestAuthorization: @Sendable () async -> Bool
    var post: @Sendable (_ title: String, _ body: String) -> Void

    static func production() -> Self {
        Self(
            isAuthorized: {
                let settings = await UNUserNotificationCenter.current().notificationSettings()
                return settings.authorizationStatus == .authorized
                    || settings.authorizationStatus == .provisional
            },
            requestAuthorization: {
                (try? await UNUserNotificationCenter.current()
                    .requestAuthorization(options: [.alert, .sound])) ?? false
            },
            post: { title, body in
                let content = UNMutableNotificationContent()
                content.title = title
                content.body = body
                let request = UNNotificationRequest(
                    identifier: "wilted-readiness-alert", content: content, trigger: nil
                )
                UNUserNotificationCenter.current().add(request)
            }
        )
    }
}

/// One alert per failed readiness streak. The opt-in and alert latch persist
/// under the window ledger's cross-process lock, so repeated
/// scheduled checks stay quiet across the app, the helper and relaunches
/// until a ready check recovers the state.
@MainActor
@Observable
final class WiltedReadinessNotifier {
    static let alertTitle = "Off-peak window not ready"

    private let store: WiltedReadinessAlertsStore
    private let sink: WiltedReadinessNotificationSink
    private(set) var isEnabled = false
    private(set) var isDenied = false
    private(set) var isUpdating = false
    private var updateGeneration = 0
    private var choiceWrite: Task<Bool?, Never>?

    init(directory: URL, sink: WiltedReadinessNotificationSink = .production()) {
        store = WiltedReadinessAlertsStore(directory: directory)
        self.sink = sink
    }

    /// Reads the saved choice. It never asks for permission: launch, the
    /// helper and a reopened Settings page only read.
    func reload() async {
        let generation = updateGeneration
        async let state = store.load()
        async let authorized = sink.isAuthorized()
        let saved = await state
        let canNotify = await authorized
        guard generation == updateGeneration else { return }
        isEnabled = saved.isEnabled
        isDenied = saved.isEnabled && !canNotify
    }

    /// The Preparing toggle's action. Turning alerts on is the only path in
    /// either process that asks the system for notification permission.
    func setAlertsEnabled(_ enabled: Bool) async {
        updateGeneration += 1
        let generation = updateGeneration
        isUpdating = true
        let previous = choiceWrite
        let store = self.store
        let write = Task { @MainActor in
            if let previous { _ = await previous.value }
            return await store.update { state -> Bool in
                state.isEnabled = enabled
                return true
            }
        }
        choiceWrite = write
        guard await write.value != nil else {
            if generation == updateGeneration {
                isUpdating = false
                choiceWrite = nil
                await reload()
            }
            return
        }
        guard generation == updateGeneration else { return }
        isEnabled = enabled
        if enabled {
            _ = await sink.requestAuthorization()
            let canNotify = await sink.isAuthorized()
            guard generation == updateGeneration else { return }
            isDenied = !canNotify
        } else {
            isDenied = false
        }
        if generation == updateGeneration {
            isUpdating = false
            choiceWrite = nil
        }
    }

    /// A scheduled check finished. A failure posts one notification naming
    /// the first problem. Later reasons stay quiet until a ready check
    /// recovers. Manual checks never reach this method.
    func scheduledCheckDidFinish(_ result: WiltedWindowReadiness.Result) async {
        guard let failure = result.checks.first(where: { $0.status == .failed }) else {
            // Recovery: a ready check lets the next failure alert again.
            _ = await store.update { $0.lastAlertedFailureID = nil }
            return
        }
        guard await sink.isAuthorized() else { return }
        // The claim is atomic under the lock. One notification covers the
        // whole failed streak, even when a later opening has a new reason.
        let claimed = await store.update { state -> Bool in
            guard state.isEnabled, state.lastAlertedFailureID == nil else { return false }
            state.lastAlertedFailureID = "failed-streak"
            return true
        } ?? false
        guard claimed else { return }
        sink.post(Self.alertTitle, Self.message(about: failure))
    }

    /// Names the first problem and its fix in plain words. The checks already
    /// carry generic copy; no raw provider detail is added here.
    static func message(about failure: WiltedWindowReadiness.CheckResult) -> String {
        var sentence = "\(failure.title) is not ready: \(failure.reason ?? "the check did not pass")"
        if let fix = failure.fix?.trimmingCharacters(in: .whitespacesAndNewlines), !fix.isEmpty {
            sentence += " " + fix
        }
        return sentence
    }
}

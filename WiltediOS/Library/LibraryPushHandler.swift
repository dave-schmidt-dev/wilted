@preconcurrency import Intents
import Foundation
import UIKit

/// The silent-push routing the runtime needs. `LibraryPushHandler` is the production implementation;
/// tests hand the runtime a fake to count attachments and drive an early push.
@MainActor
protocol LibraryPushHandling: AnyObject {
    /// Installs the fetch to run on a silent push; replays one that arrived early.
    func attach(_ onSilentPush: @escaping @MainActor () async -> Bool)
    /// Installs the recorder called with whether each silent push's round returned new data.
    func attachCounter(_ onPushResult: @escaping @MainActor (Bool) -> Void)
    /// Runs the fetch a silent push asks for and reports whether anything changed.
    func receiveSilentPush() async -> UIBackgroundFetchResult
}

extension LibraryPushHandling {
    func attachCounter(_ onPushResult: @escaping @MainActor (Bool) -> Void) {}
}

/// Routes silent CloudKit pushes to the library model.
///
/// The app root attaches the delegate with
/// `@UIApplicationDelegateAdaptor(LibraryPushAppDelegate.self)`; that is what lets a
/// SwiftUI app register for remote notifications and receive `didReceiveRemoteNotification`.
/// A push that lands before `LibraryRoot` has attached is remembered and replayed on attach.
@MainActor
final class LibraryPushHandler: LibraryPushHandling {
    static let shared = LibraryPushHandler()

    private var onSilentPush: (@MainActor () async -> Bool)?
    private var onPushResult: (@MainActor (Bool) -> Void)?
    private var pushWaiting = false

    /// Installs the fetch to run on a silent push; replays one that arrived early.
    func attach(_ onSilentPush: @escaping @MainActor () async -> Bool) {
        self.onSilentPush = onSilentPush
        guard pushWaiting else { return }
        pushWaiting = false
        let recorder = onPushResult
        Task {
            let changed = await onSilentPush()
            recorder?(changed)
        }
    }

    /// Installs the recorder called with whether each silent push's round returned new data.
    func attachCounter(_ onPushResult: @escaping @MainActor (Bool) -> Void) {
        self.onPushResult = onPushResult
    }

    /// Runs the fetch a silent push asks for and reports whether anything changed.
    func receiveSilentPush() async -> UIBackgroundFetchResult {
        guard let onSilentPush else {
            pushWaiting = true
            return .noData
        }
        let changed = await onSilentPush()
        onPushResult?(changed)
        return changed ? .newData : .noData
    }
}

/// Registers for remote notifications and forwards silent pushes to `LibraryPushHandler`.
@MainActor
final class LibraryPushAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        application.registerForRemoteNotifications()
        if !isTestOrFixtureLaunch {
            startBackgroundEntryPoints()
            registerHourlyLibraryRefresh()
        }
        return true
    }

    private var isTestOrFixtureLaunch: Bool {
        if NSClassFromString("XCTestCase") != nil { return true }
        #if DEBUG
        return LibraryUITestFixture.scenario() != nil
        #else
        return false
        #endif
    }

    /// The hourly library refresh: `BGTaskScheduler` needs its launch handler registered before
    /// this method returns, exactly once, for the real app only. A test host or a UI-test fixture
    /// launch never touches the live scheduler; the hosted tests drive the same registration path
    /// with their own fake.
    private func registerHourlyLibraryRefresh() {
        guard LibraryBackgroundRefresh.shared.registerLaunchHandler() else { return }
        Task { await LibraryBackgroundRefresh.shared.scheduleNextHour() }
    }

    /// A background launch for a silent push or a Watch message has no scene, so the shared runtime
    /// attaches its push handler and Watch session here. A fixture launch and the XCTest host keep
    /// the lazy runtime unbuilt, exactly as the rest of the launch path does.
    private func startBackgroundEntryPoints() {
        LibraryRuntime.shared.bootstrapBackgroundEntryPoints()
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any]
    ) async -> UIBackgroundFetchResult {
        await LibraryPushHandler.shared.receiveSilentPush()
    }

    /// The Intents extension answers `.handleInApp`; the app then plays the request itself, so playback
    /// runs in the app (an extension's lifespan is short), through the shared player.
    func application(
        _ application: UIApplication, handle intent: INIntent, completionHandler: @escaping (INIntentResponse) -> Void
    ) {
        guard let play = intent as? INPlayMediaIntent else {
            completionHandler(INPlayMediaIntentResponse(code: .failure, userActivity: nil))
            return
        }
        nonisolated(unsafe) let complete = completionHandler
        Task { complete(await PlayMediaIntentHandler().handle(intent: play)) }
    }

    /// SiriKit media requests are also handled in the app itself when no extension is in the way.
    func application(_ application: UIApplication, handlerFor intent: INIntent) -> Any? {
        intent is INPlayMediaIntent ? PlayMediaIntentHandler() : nil
    }
}

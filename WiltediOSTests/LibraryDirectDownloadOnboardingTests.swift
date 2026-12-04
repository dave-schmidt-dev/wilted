import Foundation
import SwiftUI
import UIKit
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

/// Tests for Task 3.3: direct-download onboarding step and Settings row.
/// Asserts the step shows once for fresh and updated installs, defaults on,
/// no browse runs before Continue, off skips the browse, and denial shows the instruction.
@MainActor
final class LibraryDirectDownloadOnboardingTests: XCTestCase {
    private let suite = "library-direct-download-onboarding-tests"
    private var defaults: UserDefaults!
    private var fixture: LibraryViewFixture?

    override func setUp() async throws {
        await HostedAccessibility.prepare()
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        fixture?.tearDown()
        fixture = nil
    }

    // MARK: - Step shows once for fresh and updated installs

    func testFreshInstallNeedsOnboardingOnce() {
        let cases: [(label: String, seed: (UserDefaults) -> Void)] = [
            ("fresh install", { _ in }),
            // An existing user updating to this version has other preferences stored
            // but has never seen the direct download onboarding step.
            ("updated install", { defaults in
                defaults.set(1.75, forKey: LibrarySettingsStore.speedKey)
                defaults.set(false, forKey: LibrarySettingsStore.autoPlayNextKey)
                defaults.set("title", forKey: LibrarySettingsStore.listSortKey)
            }),
        ]
        for testCase in cases {
            defaults.removePersistentDomain(forName: suite)
            testCase.seed(defaults)

            XCTAssertTrue(LibraryDirectDownloadOnboarding.needsOnboarding(in: defaults), "[\(testCase.label)]")
            let store = LibrarySettingsStore(defaults: defaults)
            XCTAssertTrue(store.needsDirectDownloadsOnboarding, "[\(testCase.label)]")

            LibraryDirectDownloadOnboarding.recordOnboardingShown(in: defaults)
            XCTAssertFalse(LibraryDirectDownloadOnboarding.needsOnboarding(in: defaults), "[\(testCase.label)]")

            let reloaded = LibrarySettingsStore(defaults: defaults)
            XCTAssertFalse(reloaded.needsDirectDownloadsOnboarding, "[\(testCase.label)]")
        }
    }

    // MARK: - Defaults on, and the Settings row toggles direct downloads

    func testDefaultsOn() {
        let store = LibrarySettingsStore(defaults: defaults)
        XCTAssertTrue(store.directDownloads, "direct downloads defaults to ON")
        XCTAssertTrue(LibrarySettingsStore.directDownloadsEnabled(in: defaults))

        let onboarding = LibraryDirectDownloadOnboarding(settings: store)
        XCTAssertTrue(onboarding.settings.directDownloads)

        store.directDownloads = false
        XCTAssertFalse(store.directDownloads, "[settings row off]")
        XCTAssertFalse(defaults.bool(forKey: LibrarySettingsStore.directDownloadsKey), "[settings row off]")
        XCTAssertFalse(LibrarySettingsStore.directDownloadsEnabled(in: defaults), "[settings row off]")

        store.directDownloads = true
        XCTAssertTrue(store.directDownloads, "[settings row on]")
        XCTAssertTrue(defaults.bool(forKey: LibrarySettingsStore.directDownloadsKey), "[settings row on]")
        XCTAssertTrue(LibrarySettingsStore.directDownloadsEnabled(in: defaults), "[settings row on]")
    }

    // MARK: - No browse runs before Continue

    func testNoBrowseRunsBeforeContinue() {
        let store = LibrarySettingsStore(defaults: defaults)
        let locator = DirectFakeLocator()
        let onboarding = LibraryDirectDownloadOnboarding(settings: store, locator: locator)

        let hosted = HostedView(onboarding)
        hosted.settle()

        XCTAssertEqual(locator.calls, 0, "no browse runs before Continue is tapped")
        XCTAssertNotNil(hosted.element("wilted-library-direct-downloads-onboarding-toggle"))
        XCTAssertNotNil(hosted.element("wilted-library-direct-downloads-onboarding-continue"))
    }

    // MARK: - Continue with ON starts one short browse, with OFF skips it

    func testContinueWithOnStartsOneShortBrowse() async {
        let cases: [(label: String, on: Bool, browses: Int, message: String)] = [
            ("on", true, 1, "Continue with ON starts exactly one short browse"),
            ("off", false, 0, "Continue with OFF skips the browse entirely"),
        ]
        for testCase in cases {
            defaults.removePersistentDomain(forName: suite)
            let store = LibrarySettingsStore(defaults: defaults)
            store.directDownloads = testCase.on
            let locator = DirectFakeLocator()
            var completed = false
            let onboarding = LibraryDirectDownloadOnboarding(
                settings: store,
                locator: locator,
                browseBudget: .milliseconds(50),
                onContinue: { completed = true }
            )

            await onboarding.continueAction()

            XCTAssertEqual(locator.calls, testCase.browses, "[\(testCase.label)] \(testCase.message)")
            XCTAssertTrue(completed, "[\(testCase.label)]")
            XCTAssertFalse(LibraryDirectDownloadOnboarding.needsOnboarding(in: defaults), "[\(testCase.label)]")
        }
    }

    // MARK: - Denial shows instruction in onboarding

    func testDenialShowsInstructionInOnboarding() async throws {
        let store = LibrarySettingsStore(defaults: defaults)
        store.directDownloads = true
        let locator = DirectFakeLocator(.denied)
        var completed = false
        let onboarding = LibraryDirectDownloadOnboarding(
            settings: store,
            locator: locator,
            browseBudget: .milliseconds(50),
            onContinue: { completed = true }
        )

        let hosted = HostedView(onboarding)
        hosted.settle()
        XCTAssertNil(hosted.element("wilted-library-direct-downloads-denied"))

        await onboarding.continueAction()
        hosted.settle()

        XCTAssertTrue(onboarding.isDenied)
        XCTAssertFalse(completed, "does not dismiss immediately on denial so user sees instruction")

        let instruction = try XCTUnwrap(hosted.element("wilted-library-direct-downloads-denied"))
        let label = try XCTUnwrap(instruction.label)
        XCTAssertTrue(
            label.contains(LibraryDirectDownloadOnboarding.localNetworkDeniedInstruction),
            "expected denial instruction in label: \(label)"
        )
    }

    // MARK: - Denial shows instruction in Settings

    func testDenialShowsInstructionInSettings() async throws {
        let fix = try LibraryViewFixture(linked: true)
        fixture = fix
        let store = LibrarySettingsStore(defaults: fix.defaults)

        fix.model.directState.localNetworkDenied = false
        let allowedSettingsView = LibrarySettingsView(
            settings: store, model: fix.model, playingID: nil, onDone: {}
        )
        let hostedAllowed = HostedView(allowedSettingsView)
        hostedAllowed.settle()
        XCTAssertNil(hostedAllowed.element("wilted-library-settings-direct-downloads-denied"))

        fix.model.directState.localNetworkDenied = true
        let deniedSettingsView = LibrarySettingsView(
            settings: store, model: fix.model, playingID: nil, onDone: {}
        )
        let hostedDenied = HostedView(deniedSettingsView)
        hostedDenied.settle()

        let instruction = try XCTUnwrap(hostedDenied.element("wilted-library-settings-direct-downloads-denied"))
        let label = try XCTUnwrap(instruction.label)
        XCTAssertTrue(
            label.contains(LibraryDirectDownloadOnboarding.localNetworkDeniedInstruction),
            "expected denial instruction in settings label: \(label)"
        )
    }
}

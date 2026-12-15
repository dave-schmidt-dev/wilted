import AppKit
import SwiftUI
import WiltedDomain
import XCTest
@testable import WiltedMac

/// Headless form of the Settings and Larder journeys that used to launch the app under XCUITest:
/// library publisher sync review, automation controls, and Prepare now.
@MainActor
final class WiltedMacSettingsJourneyTests: XCTestCase {
    func testEveryLifetimeTimeRowUsesTheSameAbbreviatedDurationUnits() async throws {
        let model = await WiltedMacHeadless.model(self, ["--wilted-ui-fixture-ready"])
        await model.waitForLifetimeStatisticsForTesting()
        for zero in [true, false] {
            model.statisticsState = .ready(LifetimeStatisticsSummary(state: .ready,
                legacy: LifetimeStatistics(audioProcessedSeconds: zero ? 0 : 3723, speechGeneratedSeconds: zero ? 0 : 120,
                    confirmedAdTimeRemovedSeconds: zero ? 0 : 45, fasterPlaybackTimeSavedSeconds: zero ? 0 : 15),
                measured: LifetimeMeasuredTotals(playedMilliseconds: zero ? 0 : 5_400_999, receivedBytes: zero ? 0 : 1_234_567_890, manuallySkippedMilliseconds: zero ? 0 : 59_999)))
            let view = WiltedMacLifetimeStatisticsCard(model: model)
            let size = CGSize(width: 800, height: 800)
            let text = try WiltedMacHeadless.recognizedText(view, size: size).joined(separator: " ")
            if zero {
                // Vision confuses this monospaced zero with O/Ø. Restrict the
                // normalization to the complete zero-seconds value token.
                XCTAssertEqual(WiltedMacEpisodePresentation.durationLabel(0), "0s")
                let zeroText = text.replacingOccurrences(of: #"\b[OØ]s\b"#, with: "0s", options: .regularExpression)
                XCTAssertEqual(zeroText.components(separatedBy: "0s").count - 1, 6, text)
            }
            else { for value in ["1h 02m", "2m 00s", "45s", "15s", "1h 30m", "59s", "1.23 GB"] { XCTAssertTrue(text.contains(value), text) } }
            XCTAssertFalse(text.contains(" min"), text); XCTAssertFalse(text.contains("seconds"), text)
        }
    }

    func testExplanatorySettingsCopyMovesToHelpWhileStatusRemainsVisible() async throws {
        let model = await WiltedMacHeadless.model(self, ["--wilted-ui-fixture-ready"])
        await model.waitForLifetimeStatisticsForTesting()
        model.selectedNavigation = .settings
        let view = WiltedMacSettingsView(model: model)
        let mounted = WiltedMacHeadless.hosted(WiltedMacRootView(model: model))
        defer { withExtendedLifetime(mounted.window) {} }
        let appearance = try await visibleSettingsText(
            .general, model: model, view: mounted.view, window: mounted.window)
        XCTAssertTrue(appearance.contains("Appearance"), appearance)
        XCTAssertFalse(appearance.contains("Applies to every screen"), appearance)
        let automation = try await visibleSettingsText(
            .newEpisodes, model: model, view: mounted.view, window: mounted.window)
        XCTAssertTrue(automation.contains("Feed checks"), automation)
        XCTAssertFalse(automation.contains("Manual waits for Refresh"), automation)
        for paragraph in ["Refresh adds metadata only", "Both overrides stay on", "An episode joins Larder"] {
            XCTAssertFalse(automation.contains(paragraph), automation)
        }
        let preparing = try WiltedMacHeadless.recognizedText(
            view.preparingCard, size: CGSize(width: 1_000, height: 1_000)).joined(separator: " ")
        XCTAssertFalse(preparing.contains("Immediately starts downloaded episodes"), preparing)
        XCTAssertFalse(preparing.contains("waits for these hours"), preparing)
        XCTAssertFalse(preparing.contains("waits for the local-time window"), preparing)
        let statistics = WiltedMacLifetimeStatisticsCard(model: model)
        let syncCard = WiltedMacLibrarySyncCard(model: model)
        let stats = try await visibleSettingsText(
            .about, model: model, view: mounted.view, window: mounted.window)
        XCTAssertTrue(stats.contains("counted from"), "actual tracking date remains visible: \(stats)")
        for (name, help, marker) in [
            ("appearance", view.appearanceHelp, "Applies"),
            ("automation", view.automationHelp, "Manual waits for Refresh"),
            ("processing", view.processingHelp, "Immediately starts downloaded episodes"),
            ("adRemoval", view.adRemovalHelp, "Remove ads"),
            ("sync", syncCard.help, WiltedMacLibrarySyncStatus.scopeNote),
            ("statistics", statistics.statisticsHelp, "measured"),
        ] {
            let size = CGSize(width: 400, height: 420)
            let text = try WiltedMacHeadless.recognizedText(help, size: size).joined(separator: " ")
            XCTAssertTrue(text.localizedCaseInsensitiveContains(marker), "\(name) help: \(text)")
            if name == "processing" {
                // Vision separates the two halves of a hyphenated line break.
                let joined = text.replacingOccurrences(of: "Off- peak", with: "Off-peak")
                XCTAssertTrue(joined.contains("Off-peak checks once a day at Start for ready episodes"), text)
                XCTAssertTrue(text.contains("Later downloads wait until the next day"), text)
                XCTAssertFalse(text.contains("waits for the local-time window"), text)
            }
        }
    }

    private let held = "Account changed. Library changes are held for review"

    /// Was `testLibraryPublisherSyncReviewAndSyncNowJourney`.
    func testLibraryPublisherSyncReviewAndSyncNowJourney() async throws {
        let model = await WiltedMacHeadless.model(
            self, ["--wilted-ui-fixture-ready", "--wilted-ui-fixture-library-sync", "switched"])
        XCTAssertEqual(model.librarySyncStatus.headline, held)
        XCTAssertFalse(model.librarySyncStatus.canSyncNow, "a held library has no Sync now")
        XCTAssertNil(model.syncLibraryNow(), "Sync now does nothing while held")
        let context = try XCTUnwrap(model.librarySyncStatus.reviewContext)
        XCTAssertTrue(context.contains("previous account"), "the dialog says why the library is held")

        // "Keep held" is an empty action, so it changes nothing; "Use reviewed account" approves.
        let settings = try WiltedMacHeadless.viewSource("WiltedMacLibrarySyncCard.swift")
        XCTAssertTrue(settings.contains("Button(WiltedMacLibrarySyncStatus.keepHeld, role: .cancel) {}"))
        XCTAssertTrue(settings.contains("Button(WiltedMacLibrarySyncStatus.approveReview) { model.reviewLibraryAccount() }"))
        XCTAssertEqual(model.librarySyncStatus.headline, held, "Keep held changes nothing")

        await model.reviewLibraryAccount().value
        XCTAssertEqual(model.librarySyncStatus.headline, "Account reviewed. 2 library changes waiting to send")
        XCTAssertNil(model.librarySyncStatus.reviewContext, "the review control goes once approved")
        XCTAssertTrue(model.librarySyncStatus.canSyncNow)

        let send = try XCTUnwrap(model.syncLibraryNow())
        XCTAssertTrue(model.librarySyncActivity.isSyncing)
        await send.value
        let headline = model.librarySyncStatus.headline
        XCTAssertTrue(headline.hasPrefix("Local changes sent at "), headline)
        XCTAssertTrue(headline.hasSuffix("Devices fetch separately."), headline)
        XCTAssertNotEqual(
            WiltedMacLibrarySyncStatus.timeLabel(model.librarySyncActivity.lastSentAt), "Not yet this launch")

        // The card's identifiers: the legacy actions live only in the legacy card.
        let library = try XCTUnwrap(settings.range(of: "struct WiltedMacLibrarySyncCard"))
        let libraryCard = String(settings[library.lowerBound...])
        for identifier in ["wilted-sync-help", "wilted-sync-now", "wilted-sync-review-account", "wilted-sync-last-send"] {
            XCTAssertTrue(libraryCard.contains(identifier), identifier)
        }
        for identifier in ["wilted-sync-refresh", "wilted-sync-use-current-account", "wilted-sync-producer-identity"] {
            XCTAssertFalse(libraryCard.contains(identifier), "no legacy action \(identifier)")
        }
        XCTAssertFalse(settings.contains("wilted-sync-producer-identity"), "the producer-identity placeholder is gone")

        let failing = await WiltedMacHeadless.model(
            self, ["--wilted-ui-fixture-ready", "--wilted-ui-fixture-library-sync", "failure"], suffix: "sync-failure")
        XCTAssertEqual(failing.librarySyncStatus.headline, "2 library changes waiting to send")
        try await XCTUnwrap(failing.syncLibraryNow()).value
        XCTAssertEqual(failing.librarySyncStatus.headline, "Send failed. 2 library changes kept for retry.")
        XCTAssertTrue(failing.librarySyncStatus.canSyncNow, "a failure is retried by Sync now")
    }

    /// Was `testSettingsAutomationAndSyncRecoveryJourney`.
    func testSettingsAutomationAndSyncRecoveryJourney() async throws {
        let model = await WiltedMacHeadless.model(self, ["--wilted-ui-fixture-ready"])
        XCTAssertEqual(model.libraryRuntimeSelection(environment: [:]).engine, .none,
                       "a fixture runs no sync engine")

        // Nothing is playing, and Now Playing is not a destination.
        XCTAssertFalse(model.hasCurrentPlayback)
        XCTAssertEqual(model.playbackStatusMessage, "Nothing is playing")
        XCTAssertFalse(WiltedMacNavigation.allCases.map(\.rawValue).contains("nowPlaying"))
        model.selectedNavigation = .feeds
        model.selectedNavigation = .settings

        let mounted = WiltedMacHeadless.hosted(WiltedMacRootView(model: model))
        defer { withExtendedLifetime(mounted.window) {} }
        let automationText = try await visibleSettingsText(
            .newEpisodes, model: model, view: mounted.view, window: mounted.window)
        XCTAssertTrue(automationText.contains("Feed checks"), automationText)
        XCTAssertFalse(automationText.contains("Manual waits for Refresh"), automationText)

        let settings = try WiltedMacHeadless.viewSource("WiltedMacSettingsView.swift")
        for identifier in [
            "wilted-automation-controls", "wilted-automation-refresh-policy",
            "wilted-automation-processing-policy",
            "wilted-automation-transcript-policy", "wilted-automation-remove-ads", "wilted-automation-status",
        ] {
            XCTAssertTrue(settings.contains(identifier), identifier)
        }
        XCTAssertFalse(settings.contains("wilted-automation-feeds-admission-policy"), "the one refresh explanation belongs to Feeds")
        XCTAssertFalse(settings.contains("wilted-automation-download-policy"), "downloads belong to Larder, not Settings")

        // Idle: immediate processing, no off-peak controls, nothing to stop.
        XCTAssertEqual(model.automationSettings.processingPolicy, .immediate)
        XCTAssertTrue(model.automationStatus.settingsStatusText.localizedCaseInsensitiveContains("idle"))
        XCTAssertFalse(model.automationStatus.isCancellable, "no Stop action while automation is idle")
        XCTAssertTrue(settings.contains("if model.automationStatus.isCancellable {"))

        // The off-peak controls appear only for Off-peak, and say what the window means.
        setProcessing(model, .manual)
        XCTAssertFalse(isOffPeak(model))
        let window = try XCTUnwrap(WiltedAutomationOffPeakWindow(
            start: try XCTUnwrap(WiltedAutomationLocalTime(hour: 22, minute: 0)),
            end: try XCTUnwrap(WiltedAutomationLocalTime(hour: 6, minute: 0))))
        setProcessing(model, .offPeak(window))
        XCTAssertTrue(isOffPeak(model))
        XCTAssertTrue(settings.contains("if isOffPeakProcessing {"))
        for identifier in [
            "wilted-automation-off-peak-start", "wilted-automation-off-peak-end",
            "wilted-automation-off-peak-explanation",
        ] {
            XCTAssertTrue(settings.contains(identifier), identifier)
        }
        let offPeakExplanation = "This Mac checks once a day at Start for ready episodes. Later downloads wait until the next day. At End, the current episode can finish."
        XCTAssertTrue(settings.contains(offPeakExplanation))
        let offPeakText = try await visibleSettingsText(
            .preparing, model: model, view: mounted.view, window: mounted.window)
        XCTAssertTrue(offPeakText.contains("checks once a day at Start for ready episodes"), offPeakText)
        XCTAssertTrue(offPeakText.contains("Later downloads wait until the next day"), offPeakText)
        XCTAssertTrue(offPeakText.contains("At End, the current episode can finish"), offPeakText)
        XCTAssertTrue(offPeakText.contains("Uses local time"), offPeakText)
        XCTAssertTrue(offPeakText.contains("The window may continue overnight"), offPeakText)
        XCTAssertTrue(offPeakText.contains("Level voices"), offPeakText)

        let backgroundSettings = WiltedBackgroundSettingsView(model: model)
        let backgroundText = try WiltedMacHeadless.recognizedText(
            backgroundSettings, size: CGSize(width: 760, height: 900)).joined(separator: " ")
        XCTAssertTrue(backgroundText.contains("Daily report"), backgroundText)
        XCTAssertTrue(backgroundText.contains("Set the report time in Feeds & Reports"), backgroundText)

        // Collapse the off-peak-only rows before checking the precision text;
        // the default Processing layout is the existing scrolled snapshot.
        setProcessing(model, .immediate)
        let precisionText = try await visibleSettingsText(
            .preparing, model: model, view: mounted.view, window: mounted.window)
        // The scrolled Settings render exposes the whole Processing card,
        // including the precision choices below the first viewport. Headless
        // SwiftUI does not vend an accessibility tree, so assert on its visible
        // pixels just as the Listening scrolled snapshot does.
        for visibleText in ["Transcription precision", "16-bit", "8-bit", "uses less memory",
                            "mishear names", "change words"] {
            XCTAssertTrue(precisionText.localizedCaseInsensitiveContains(visibleText), precisionText)
        }
        XCTAssertEqual(model.automationSettings.transcriptionPrecision, .sixteenBit)

        // When no sync engine runs, Settings shows the not-running text.
        let settingsText = try await visibleSettingsText(
            .devices, model: model, view: mounted.view, window: mounted.window)
        XCTAssertTrue(settingsText.contains("Library sync is not running on this Mac"), settingsText)
        XCTAssertEqual(model.librarySyncStatus.headline, "Library sync is not running on this Mac")
    }

    /// Was `testMenuOverridesAnOffPeakDeferralWithPrepareNow`: pressing Prepare now has to end the
    /// deferral, not just change copy.
    func testOffPeakWinsInEitherOrderAndWhenLoadingOlderSettings() async throws {
        let model = await WiltedMacHeadless.model(self, ["--wilted-ui-fixture-ready"])
        let view = WiltedMacSettingsView(model: model)
        view.prepareEverythingBinding.wrappedValue = true
        XCTAssertTrue(model.automationSettings.prepareEverythingDownloaded)
        view.processingPolicyBinding.wrappedValue = "Off-peak"
        XCTAssertFalse(model.automationSettings.prepareEverythingDownloaded)
        view.prepareEverythingBinding.wrappedValue = true
        XCTAssertFalse(model.automationSettings.prepareEverythingDownloaded)
        let policy = model.automationSettings.processingPolicy
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(model.automationSettings)) as? [String: Any])
        legacy["prepareEverythingDownloaded"] = true
        model.preferences.set(try JSONSerialization.data(withJSONObject: legacy),
                              forKey: WiltedMacModel.automationSettingsPreferenceKey)
        let restored = WiltedMacModel.loadAutomationSettings(from: model.preferences)
        XCTAssertEqual(restored.processingPolicy, policy)
        XCTAssertFalse(restored.prepareEverythingDownloaded)
        let text = try WiltedMacHeadless.recognizedText(view.automationCard, size: CGSize(width: 760, height: 900))
            .joined(separator: " ")
        XCTAssertTrue(text.contains("Preparation follows your Off-peak hours"), text)
    }

    func testLarderOverridesAnOffPeakDeferralWithPrepareNow() async throws {
        let model = await WiltedMacHeadless.model(self, [
            "--wilted-ui-fixture-ready", "--wilted-ui-fixture-podcasts", "--wilted-ui-fixture-deferred",
        ])
        let episode = try XCTUnwrap(model.feedsEpisodes.first)
        model.decideFeedEpisodes(.keep, episodes: [episode])
        await WiltedMacHeadless.drainDecisions(model)
        XCTAssertEqual(model.podcastQueueIDs, [episode.id])

        // The row offers Prepare now exactly while the episode is deferred.
        XCTAssertTrue(model.isDeferredForOffPeak(episode.id),
                      "a deferred episode must offer a way past its off-peak window")
        let rows = try WiltedMacHeadless.viewSource("WiltedMacLarderView+Rows.swift")
        XCTAssertTrue(rows.contains("if model.isDeferredForOffPeak(episode.id) {"))
        XCTAssertTrue(rows.contains("wilted-larder-prepare-now-\\(episode.id)"))
        XCTAssertTrue(rows.contains("model.prepareDeferredEpisodeNow(episode)"))

        let kept = try XCTUnwrap(model.episodes.first { $0.id == episode.id })
        XCTAssertTrue(model.prepareDeferredEpisodeNow(kept))
        XCTAssertFalse(model.isDeferredForOffPeak(episode.id), "pressing Prepare now left the episode deferred")
        XCTAssertNil(model.deferredAutomaticPreparations.first { $0.episodeID == episode.id })
    }

    private func setProcessing(_ model: WiltedMacModel, _ policy: WiltedAutomationProcessingPolicy) {
        model.updateAutomationSettings { settings in
            WiltedAutomationSettings(
                refreshPolicy: settings.refreshPolicy, downloadPolicy: settings.downloadPolicy,
                processingPolicy: policy, transcriptPolicy: settings.transcriptPolicy,
                transcriptionModel: settings.transcriptionModel,
                transcriptionPrecision: settings.transcriptionPrecision,
                removeAds: settings.removeAds, autoAddPreparedToLarder: settings.autoAddPreparedToLarder,
                downloadEverythingOnLarder: settings.downloadEverythingOnLarder,
                prepareEverythingDownloaded: settings.prepareEverythingDownloaded
            )
        }
    }

    private func isOffPeak(_ model: WiltedMacModel) -> Bool {
        if case .offPeak = model.automationSettings.processingPolicy { return true }
        return false
    }

    private func visibleSettingsText(
        _ section: WiltedMacSettingsSection,
        model: WiltedMacModel,
        view: NSHostingView<AnyView>,
        window: NSWindow
    ) async throws -> String {
        let previousSection = model.settingsSection
        let scrollView = try XCTUnwrap(WiltedMacHeadless.destinationScrollView(in: view))
        let previousOrigin = scrollView.contentView.bounds.origin
        model.settingsSection = section
        let reachedSection = await WiltedMacHeadless.eventually("Settings scrolls to \(section.title)") {
            window.displayIfNeeded()
            view.layoutSubtreeIfNeeded()
            let origin = scrollView.contentView.bounds.origin
            return model.settingsSection == section
                && (previousSection == section || origin != previousOrigin)
        }
        XCTAssertTrue(reachedSection, "the hosted Settings page must scroll to \(section.title)")
        return try WiltedMacHeadless.recognizedText(in: view).joined(separator: " ")
    }
}

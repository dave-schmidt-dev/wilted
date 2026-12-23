"""Check each section's rendered view composition against the pre-regroup control inventory."""
import pathlib
import re
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1] / "WiltedMac"


def source(name):
    return next(ROOT.rglob(name + ".swift")).read_text()


def controls(text):
    return re.findall(r'"(wilted-[^"\n]+)', text)


class SettingsInventory(unittest.TestCase):
    def test_every_device_row_offers_a_menu_instead_of_the_stop_link(self):
        card = source("WiltedMacLibrarySyncCard")
        self.assertNotIn("Stop direct downloads for this iPhone", card)
        for collection in ["WiltedMacLibrarySyncStatus.deviceRows(activity.devices)", "unidentifiedRequests", "earlierActivityRows"]:
            self.assertRegex(card, rf"ForEach\({re.escape(collection)}\) \{{ row in\s+deviceDownloadsRow\(row\)\s+\}}")
        rows = card.split("private func deviceDownloadsRow(", 1)[1].split("\n    }", 1)[0]
        self.assertNotIn("librarySyncDiagnostics", card, "request counts stay in the Activity window")
        self.assertIn("WiltedMacDeviceDownloadsRow(row: row, macEnabled: model.isDirectDownloadsEnabled,", rows)
        self.assertIn("onStop: { model.stopDirectDownloads(for: row.id) }", rows)
        self.assertIn("onRename: { try await model.renameDevice(row.id, to: $0) }", rows)
        self.assertIn("onRemove: { try await model.removeDevice(row.id) }", rows)
        self.assertIn(".disabled(!canStop)", card)
        self.assertIn('Button("Rename…", action: onRename)', card)
        self.assertIn('Button("Remove device…", role: .destructive, action: onRemove)', card)

    def test_phone_sections_render_in_declared_order(self):
        view = (ROOT.parent / "WiltediOS/Library/LibrarySettingsView.swift").read_text()
        self.assertIn("ForEach(LibrarySettingsSection.allCases", view)
        for name in ("general", "storage", "devices", "about"):
            self.assertRegex(view, rf"case \.{name}:\s+{name}Card")
            body = view.split(f"private var {name}Card:", 1)[1].split("\n    }", 1)[0]
            self.assertIn(f"WiltedSettingsCard(title: LibrarySettingsSection.{name}.title)", body)
            self.assertIn(f"scopeNote(.{name})", body)
        self.assertRegex(view, r"case \.playback:\s+VStack")
        playback_switch = view.split("case .playback:", 1)[1].split("case .storage:", 1)[0]
        self.assertIn("playbackCard", playback_switch)
        self.assertIn("if !podcastSources.isEmpty { showStartOffsetsCard }", playback_switch)
        playback = view.split("private var playbackCard:", 1)[1].split("private var podcastSources:", 1)[0]
        self.assertIn("WiltedSettingsCard(title: LibrarySettingsSection.playback.title)", playback)
        self.assertIn("scopeNote(.playback)", playback)
        self.assertIn('WiltedSettingsCard(title: "New episode starts")', view)
        self.assertIn('Picker("Start new episodes at for \\(source.title)"', view)
        self.assertEqual(view.count('"wilted-library-show-start-offset-\\(source.id.rawValue)"'), 1)
        self.assertEqual(view.count("WiltedSettingsCard(title:"), 6)
        about = view.split("private var aboutCard:", 1)[1].split("private var", 1)[0]
        for content in ("StatisticsRows(", "aboutRows(", "supportDetails"):
            self.assertIn(content, about)

    def test_ad_help_distinguishes_local_from_optional_cloud_correction(self):
        help_text = source("WiltedMacAdFindingSettingsView").split("private var help: WiltedMacHelpContent", 1)[1]
        for disclosure in ("Exclusions apply to ad finding only", "Local correction stays on this Mac",
                           "If you enable cloud correction", "two requests", "every show",
                           "outside the daily ad-finding limit", "may bill"):
            self.assertIn(disclosure, help_text.split("\n    }", 1)[0])

    def test_sections(self):
        settings = source("WiltedMacSettingsView")
        self.assertIn("settingsContent", settings, "Settings must render one continuous page")
        self.assertIn("ForEach(WiltedMacSettingsTab.allCases.flatMap(\\.sections))", settings)
        self.assertIn('"wilted-settings-section-\\(section.rawValue)"', settings)
        layout = source("WiltedMacSettingsSections").split("func settingsSectionContent(for section:", 1)[1]
        # Expand the view declarations reached by each arm of the section switch.
        parts = dict(re.findall(r'case \.(\w+):\n(.*?)(?=\n        (?:case |\}))', layout, re.S))
        declarations = dict(re.findall(r'var (\w+): some View \{\n(.*?)(?=\n    \})', settings, re.S))
        declarations = {name: body for name, body in declarations.items()
                        if name.endswith("Card") or name in ("cloudTranscriptionStatus", "cloudSetupHint")}
        location = source("WiltedMacSettingsView+TranscriptionLocation")
        declarations["transcriptionLocationControls"] = location.split("var transcriptionLocationControls: some View {", 1)[1]
        declarations["WiltedMacLibrarySyncCard"] = source("WiltedMacLibrarySyncCard").split("struct WiltedMacLibrarySyncCard: View {", 1)[1]
        for name in ("WiltedMacAdFindingSettingsView", "WiltedMacReportsCard", "WiltedMacHeadlineHistoryDisclosure",
                     "WiltedMacHeadlineSourceSheet", "WiltedMacAdFeedbackCard",
                     "WiltedMacLifetimeStatisticsCard", "WiltedBackgroundSettingsView"):
            declarations[name] = source(name)
        # The Reports card is split across extension files; read them as one declaration.
        declarations["WiltedMacReportsCard"] = "".join(
            path.read_text() for path in sorted(ROOT.rglob("WiltedMacReportsCard*.swift")))
        providers_page = source("WiltedMacProvidersSettingsView")
        declarations["WiltedMacProvidersSettingsView"] = providers_page.split("private struct WiltedMacProviderRow")[0]
        declarations["WiltedMacProviderRow"] = providers_page.split("private struct WiltedMacProviderRow")[1]
        self.assertNotIn("WiltedMacTranscriptCorrectionSection", declarations["WiltedMacProviderRow"],
                         "correction controls must not repeat inside provider rows")
        declarations["WiltedMacAdFindingModelSection"] = source("WiltedMacAdFindingModelSection")
        declarations["WiltedMacTranscriptCorrectionSection"] = source("WiltedMacTranscriptCorrectionSection")
        declarations["WiltedMacGlobalFeedDefaultsControls"] = source("WiltedMacGlobalFeedDefaultsControls").split("struct WiltedMacGlobalFeedDefaultsControls")[1]
        declarations["WiltedMacToolsModelsView"] = source("WiltedMacToolsModelsView")

        shared = ROOT.parent / "Shared"
        publication = (shared / "WiltedAccountRecoveryNotice.swift").read_text()
        declarations["WiltedPublicationNotice"] = publication.split("public struct WiltedPublicationNotice")[1]
        statistics = declarations["WiltedMacLifetimeStatisticsCard"]
        for owner, definitions in [
            ("WiltedScreenCopy", (shared / "WiltedRootView.swift").read_text()),
            ("WiltedMacStatisticsCopy", source("WiltedMacStatisticsState")),
        ]:
            for name, identifier in re.findall(r'static let (\w+Identifier) = "(wilted-[^"]+)"', definitions):
                statistics = statistics.replace(owner + "." + name, '"' + identifier + '"')
        declarations["WiltedMacLifetimeStatisticsCard"] = statistics

        def expand(body):
            result = controls(body)
            for name, declaration in declarations.items():
                for _ in re.finditer(r'\b' + name + (r'\(' if name.startswith('Wilted') else r'\b'), body):
                    result.extend(expand(declaration))
            return result

        self.assertEqual(set(parts), set(INVENTORY))
        for section, expected in INVENTORY.items():
            with self.subTest(section=section):
                self.assertCountEqual(expand(parts[section]), expected)

    def test_settings_tabs_cover_each_section_once_in_order(self):
        tabs = source("WiltedMacSettingsSections").split("enum WiltedMacSettingsTab:", 1)[1]
        tabs = tabs.split("enum WiltedMacSettingsSection:", 1)[0]
        sections = {
            tab: [section.strip().removeprefix(".") for section in values.split(",")]
            for tab, values in re.findall(r'case \.(\w+): \[([^\]]+)\]', tabs)
        }
        self.assertEqual(sections, {
            "listening": ["general", "preparing"],
            "feedsAndReports": ["newEpisodes", "reports"],
            "adsAndProviders": ["ads", "providers"],
            "libraryAndSync": ["devices", "about", "toolsAndModels"],
        })
        flattened = [section for group in sections.values() for section in group]
        self.assertEqual(flattened, [
            "general", "preparing", "newEpisodes", "reports", "ads", "providers", "devices", "about",
            "toolsAndModels",
        ])
        self.assertEqual(len(flattened), len(set(flattened)))

        view = source("WiltedMacSettingsView")
        self.assertIn("ScrollViewReader { reader in", view)
        self.assertIn("model.settingsSection = tab.sections[0]", view)
        self.assertIn("reader.scrollTo(section.rawValue, anchor: .top)", view)
        self.assertIn("onPreferenceChange(WiltedMacSettingsSectionPositionKey.self)", view)
        self.assertIn("proxy.frame(", view)
        self.assertIn(".named(WiltedMacSettingsScrollCoordinateSpace.name)).minY", view)
        self.assertNotIn(".id(model.settingsTab)", view, "scrolling must not rebuild the page per tab")
        self.assertIn('.accessibilityIdentifier("wilted-settings-tab-\\(tab.id)")', view)
        self.assertIn('.accessibilityIdentifier("wilted-settings-section-\\(section.rawValue)")', view)
        self.assertIn('.id(section.rawValue)', view)

        destination = source("WiltedMacDestination")
        self.assertIn("if let scrollAnchor {", destination)
        self.assertIn("scrollView.scrollPosition(id: scrollAnchor, anchor: .top)", destination)
        self.assertNotIn("scrollAnchor ?? .constant(nil)", destination)


class ShowSettingsInventory(unittest.TestCase):
    def setUp(self):
        self.page_files = sorted(ROOT.glob("Views/*ShowSettings*.swift"))
        self.page_files.extend(
            path for path in ROOT.glob("Views/*.swift")
            if "struct WiltedMacFeedDetailsSection" in path.read_text() and path not in self.page_files
        )
        self.page_source = "\n".join(path.read_text() for path in self.page_files)
        self.all_view_source = "\n".join(path.read_text() for path in ROOT.glob("Views/*.swift"))

    def assert_page_controls_once(self, identifiers):
        self.assertTrue(self.page_files, "Show settings page source must be present")
        self.assertEqual(self.page_source.count('"wilted-show-settings-page-\\(feedID)"'), 1)
        for identifier in identifiers:
            with self.subTest(identifier=identifier):
                self.assertEqual(self.page_source.count(identifier), 1)

    def test_podcast_settings_page_has_each_applicable_control_once(self):
        self.assert_page_controls_once([
            '"wilted-feed-policy-auto-keep"',
            '"wilted-feed-policy-auto-download"',
            '"wilted-feed-policy-auto-prepare"',
            '"wilted-feed-policy-kept-limit-mode"',
            '"wilted-feed-policy-kept-limit"',
            '"wilted-feed-policy-kept-limit-stepper"',
            '"wilted-feed-policy-ad-free"',
            '"wilted-feed-policy-restore-cuts"',
            '"wilted-feed-policy-remove-self-promotion"',
            '"wilted-feed-policy-send-for-ad-finding"',
            '"wilted-show-settings-start-offset"',
            '"wilted-show-settings-rename"',
            '"wilted-feed-details-source-\\(subscription.id)"',
        ])
        self.assertEqual(self.all_view_source.count('"wilted-podcast-feed-rename-\\(subscription.id)"'), 1,
                         "rename remains a single inline Feeds action")
        self.assertIn("if !isArticle {", self.page_source)
        type_section = self.page_source.split("private var typeSection:", 1)[1].split("private var newsRow:", 1)[0]
        self.assertIn("if isArticle && board.isLoaded(feedID) { newsRow }", type_section)

    def test_article_settings_page_has_article_controls_once(self):
        self.assert_page_controls_once([
            '"wilted-feed-policy-auto-keep"',
            '"wilted-feed-policy-auto-prepare"',
            '"wilted-feed-policy-kept-limit-mode"',
            '"wilted-feed-policy-kept-limit"',
            '"wilted-feed-policy-kept-limit-stepper"',
            '"wilted-feed-policy-news"',
            '"wilted-show-settings-rename"',
            '"wilted-feed-details-source-\\(subscription.id)"',
        ])
        ads = self.page_source.split("private var adsSection:", 1)[1].split("private var typeSection:", 1)[0]
        self.assertIn("if board.isLoaded(feedID), !isArticle {", ads)
        for row in ("removeAdsRow", "restoreCutEpisodesRow", "selfPromotionRow", "sendForAdFindingRow"):
            self.assertIn(row, ads)

    def test_show_row_reset_uses_its_own_setting_and_feed(self):
        self.assertIn("reset: { board.reset(setting, for: feedID) }", self.page_source)
        self.assertIn("private var feedID: String { subscription.id }", self.page_source)

    def test_show_reset_can_only_revoke_consent(self):
        # Only an explicit Undo can restore a previous choice.
        resets = re.sub(r"    func undoResetAllOverrides\(.*?\n    \}", "",
                        source("WiltedMacShowSettingsBoard"), flags=re.S)
        self.assertNotIn("setSendForAdFinding(", resets)
        self.assertNotIn("setConfirmed(", resets)
        board = source("WiltedMacFeedPolicyBoard")
        revoke = board.split("func resetAdFinding(", 1)[1].split("\n    }", 1)[0]
        self.assertEqual(re.findall(r"setConfirmed\(feedID: feedID, (\w+)\)", revoke), ["false"])
        self.assertNotIn("keepBack(", revoke)

INVENTORY = {
    "general": [
        'wilted-text-scale',
        'wilted-contrast',
        'wilted-reading-font',
        'wilted-sidebar-counts',
        'wilted-appearance-controls',
        'wilted-appearance-help',
    ],
    "newEpisodes": [
        'wilted-automation-status',
        'wilted-automation-stop',
        'wilted-automation-refresh-policy',
        'wilted-automation-initial-metadata-count',
        'wilted-automation-initial-metadata-custom',
        'wilted-automation-auto-add-to-larder',
        'wilted-automation-download-everything',
        'wilted-automation-prepare-everything',
        'wilted-automation-controls',
        'wilted-automation-help',
        'wilted-automation-feed-default-auto-keep',
        'wilted-automation-feed-default-kept-limit-mode',
        'wilted-automation-feed-default-kept-limit',
        'wilted-automation-feed-default-kept-limit-stepper',
    ],
    "preparing": [
        'wilted-automation-level-voices',
        'wilted-automation-processing-policy',
        'wilted-automation-off-peak-start',
        'wilted-automation-off-peak-end',
        'wilted-automation-off-peak-explanation',
        'wilted-processing-low-priority',
        'wilted-background-after-quit',
        'wilted-background-status',
        'wilted-background-progress',
        'wilted-background-change-error',
        'wilted-background-login-items',
        'wilted-background-schedules',
        'wilted-background-history-refresh',
        'wilted-background-history-error',
        'wilted-background-history-empty',
        'wilted-background-history-rows',
        'wilted-background-history-\\(event.id.uuidString.lowercased())',
        'wilted-background-history-expand',
        'wilted-background-history',
        'wilted-background-settings',
        'wilted-automation-transcript-policy',
        'wilted-automation-transcript-explanation',
        'wilted-automation-transcription-location',
        'wilted-automation-transcription-location-\\(location.rawValue)',
        'wilted-automation-cloud-transcription-status',
        'wilted-automation-cloud-ai-consent-status',
        'wilted-automation-cloud-ai-consent-review',
        'wilted-google-ai-consent-decline',
        'wilted-google-ai-consent-confirm',
        'wilted-google-ai-consent-sheet',
        'wilted-automation-cloud-transcription-setup',
        'wilted-automation-cloud-transcription-setup-command',
        'wilted-automation-cloud-caps',
        'wilted-automation-cloud-rolling-cap',
        'wilted-automation-transcription-model',
        'wilted-automation-transcription-precision',
        'wilted-automation-transcription-precision-explanation',
        'wilted-automation-manage-transcription-model',
        'wilted-processing-help',
    ],
    "ads": [
        'wilted-automation-remove-ads-explanation',
        'wilted-automation-remove-ads',
        'wilted-automation-ad-marker',
        'wilted-ad-removal-help',
        'wilted-ad-finding-switch',
        'wilted-ad-finding-cloud-services-note',
        'wilted-ad-finding-switch-message',
        'wilted-ad-finding-provider-paused',
        'wilted-ad-finding-provider-retry',
        'wilted-ad-finding-requests',
        'wilted-ad-finding-help',
        'wilted-ad-finding-consent-summary',
        'wilted-ad-finding-scope-note',
        'wilted-ad-finding-controls',
        'wilted-settings-all-show-\\(subscription.id)',
        'wilted-settings-all-shows-page',
        'wilted-settings-all-shows-done',
        'wilted-settings-all-shows-back',
        'wilted-feed-sheet-done',
        'wilted-ad-finding-sheet-cancel',
        'wilted-ad-finding-sheet-confirm',
        'wilted-ad-finding-sheet',
        'wilted-ad-finding-confirm-show-\\(show.feedID)',
        'wilted-ad-feedback-summary',
        'wilted-ad-feedback-failure',
        'wilted-ad-feedback-removed',
        'wilted-ad-feedback-card',
        'wilted-ad-feedback-row-\\(entry.id)',
        'wilted-ad-feedback-label',
        'wilted-ad-feedback-remove',
        'wilted-ad-feedback-handled',
        'wilted-ad-feedback-restore',
    ],
    "providers": [
        'wilted-providers-heading-cli',
        'wilted-providers-check-all',
        # The selected-provider warning sits in the row view, drawn once for tools and once for keys.
        'wilted-provider-selected-warning',
        'wilted-provider-selected-warning',
        'wilted-providers-help',
        'wilted-providers-heading-keys',
        'wilted-providers-page',
        # The page builds each provider row twice (command-line group, key group).
        'wilted-providers-choice-\\(row.provider.rawValue)',
        'wilted-providers-status-\\(row.provider.rawValue)',
        'wilted-providers-last-check-\\(row.provider.rawValue)',
        'wilted-providers-last-episode-result-\\(row.provider.rawValue)',
        'wilted-providers-check-\\(row.provider.rawValue)',
        'wilted-providers-key-saved-\\(row.provider.rawValue)',
        'wilted-providers-key-remove-\\(row.provider.rawValue)',
        'wilted-providers-key-field-\\(row.provider.rawValue)',
        'wilted-providers-key-save-\\(row.provider.rawValue)',
        'wilted-providers-key-message-\\(row.provider.rawValue)',
        'wilted-providers-card-\\(row.provider.rawValue)',
        'wilted-ad-finding-model-controls',
        'wilted-ad-finding-model-field',
        'wilted-ad-finding-model-save',
        'wilted-ad-finding-model-message',
        'wilted-ad-finding-model-picker',
        'wilted-ad-finding-level-picker',
        'wilted-ad-finding-level-message',
        'wilted-providers-choice-\\(row.provider.rawValue)',
        'wilted-providers-status-\\(row.provider.rawValue)',
        'wilted-providers-last-check-\\(row.provider.rawValue)',
        'wilted-providers-last-episode-result-\\(row.provider.rawValue)',
        'wilted-providers-check-\\(row.provider.rawValue)',
        'wilted-providers-key-saved-\\(row.provider.rawValue)',
        'wilted-providers-key-remove-\\(row.provider.rawValue)',
        'wilted-providers-key-field-\\(row.provider.rawValue)',
        'wilted-providers-key-save-\\(row.provider.rawValue)',
        'wilted-providers-key-message-\\(row.provider.rawValue)',
        'wilted-providers-card-\\(row.provider.rawValue)',
        'wilted-ad-finding-model-controls',
        'wilted-ad-finding-model-field',
        'wilted-ad-finding-model-save',
        'wilted-ad-finding-model-message',
        'wilted-ad-finding-model-picker',
        'wilted-ad-finding-level-picker',
        'wilted-ad-finding-level-message',
        'wilted-transcript-correction-toggle',
        'wilted-transcript-correction-switch-message',
        'wilted-transcript-correction-destination-picker',
        'wilted-transcript-correction-unsupported-warning',
        'wilted-transcript-correction-readiness',
        'wilted-transcript-correction-local-recheck',
        'wilted-transcript-correction-off-status',
        'wilted-transcript-correction-model-field',
        'wilted-transcript-correction-model-save',
        'wilted-transcript-correction-model-picker',
        'wilted-transcript-correction-model-message',
        'wilted-transcript-correction-level-picker',
        'wilted-transcript-correction-level-message',
        'wilted-transcript-correction-local-disclosure',
        'wilted-transcript-correction-cloud-disclosure',
        'wilted-transcript-correction-cloud-services-note',
        'wilted-transcript-correction-help',
        'wilted-transcript-correction-controls',
        'wilted-transcript-correction-sheet-cancel',
        'wilted-transcript-correction-sheet-confirm',
        'wilted-transcript-correction-sheet',
    ],
    "reports": [
        'wilted-reports-interruptions-summary',
        'wilted-reports-weather-explanation',
        'wilted-reports-headlines-explanation',
        'wilted-reports-location-explanation',
        'wilted-reports-interruptions',
        'wilted-reports-readiness',
        'wilted-reports-add-news-feed',
        'wilted-reports-readiness-add-news-feed',
        'wilted-reports-headline-sources-loading',
        'wilted-reports-headline-sources-retry',
        'wilted-reports-headline-source-active-\\(subscription.id)',
        'wilted-reports-headline-source-\\(subscription.id)',
        'wilted-reports-headline-feed-address',
        'wilted-reports-headline-feed-add',
        'wilted-reports-headline-feed-progress',
        'wilted-reports-headline-feed-error',
        'wilted-reports-headline-source-sheet',
        'wilted-reports-refresh-news-readiness',
        'wilted-reports-set-location',
        'wilted-reports-retry-sound-check',
        'wilted-reports-test-bulletin',
        'wilted-reports-interruptions-off-note',
        'wilted-reports-alerts',
        'wilted-reports-weather-voice',
        'wilted-reports-headlines',
        'wilted-reports-headline-voice',
        'wilted-reports-headline-history',
        'wilted-reports-reading-voice',
        'wilted-reports-reading-voice-status',
        'wilted-reports-skip-sports',
        'wilted-reports-skip-words',
        'wilted-reports-skipped-count',
        'wilted-reports-headline-ticker',
        'wilted-reports-headline-toast-duration',
        'wilted-reports-bulletin-status',
        'wilted-reports-daily',
        'wilted-reports-time',
        'wilted-reports-morning-report-voice',
        'wilted-reports-nws-contact',
        'wilted-reports-controls',
        'wilted-reports-help',
        'wilted-reports-location-status',
        'wilted-reports-location-detail',
        'wilted-reports-latitude',
        'wilted-reports-longitude',
        'wilted-reports-coordinate-problem',
        'wilted-reports-location-allow',
        'wilted-reports-location-open-settings',
        'wilted-reports-location-refresh',
        'wilted-reports-daily-status',
        'wilted-reports-build-now',
    ],
    "devices": [
        'wilted-sync-earlier-activity-label',
        'wilted-sync-earlier-activity',
        "wilted-author-publication",
        'wilted-sync-status',
        'wilted-sync-throttle',
        'wilted-sync-last-send',
        'wilted-sync-last-check',
        'wilted-sync-direct-downloads-toggle',
        'wilted-sync-device',
        'wilted-sync-device-menu-\\(row.id)',
        'wilted-sync-device-toggle-\\(row.id)',
        'wilted-sync-stop-direct-\\(row.id)',
        'wilted-sync-device-rename-\\(row.id)',
        'wilted-sync-device-remove-\\(row.id)',
        'wilted-sync-device-last-announced-\\(row.id)',
        'wilted-sync-device-name-field',
        'wilted-sync-device-confirm-remove',
        'wilted-sync-now',
        'wilted-sync-review-account',
        'wilted-sync-review-approve',
        'wilted-sync-review-keep-held',
        'wilted-sync-controls',
        'wilted-sync-help',
    ],
    "about": [
        "wilted-lifetime-statistics-scope",
        "wilted-lifetime-audio-processed",
        "wilted-lifetime-speech-generated",
        "wilted-lifetime-ad-time-removed",
        "wilted-lifetime-speed-time-saved",
        "wilted-lifetime-played-time",
        "wilted-lifetime-downloaded",
        "wilted-lifetime-skipped-time",
        "wilted-lifetime-tracking-start",
        "wilted-lifetime-statistics-retry",
        "wilted-lifetime-statistics-status",
        "wilted-lifetime-statistics-status",

        'wilted-lifetime-statistics',
        'wilted-statistics-help',
    ],
    "toolsAndModels": [
        'wilted-managed-assets',
        'wilted-transcription-model-details-content',
        'wilted-transcription-model-details',
        'wilted-transcription-model-selector',
        'wilted-transcription-model-parakeet-precision-note',
        'wilted-transcription-model-preparing-link',
        'wilted-transcription-model-row-\\(option.rawValue)',
        'wilted-transcription-model-choice-\\(option.rawValue)',
        'wilted-transcription-model-active-\\(option.rawValue)',
        'wilted-transcription-model-size-\\(option.rawValue)',
        'wilted-transcription-model-download-\\(option.rawValue)',
        'wilted-transcription-model-cancel-\\(option.rawValue)',
        'wilted-transcription-model-progress-\\(option.rawValue)',
        'wilted-transcription-model-error-\\(option.rawValue)',
        'wilted-transcription-model-retry-\\(option.rawValue)',
        'wilted-transcription-model-state-\\(option.rawValue)',
        'wilted-transcription-model-install-command-\\(option.rawValue)',
        'wilted-transcription-model-copy-command-\\(option.rawValue)',
        'wilted-transcription-model-recheck-\\(option.rawValue)',
        'wilted-managed-assets-purpose',
        'wilted-managed-asset-\\(row.id)',
        'wilted-managed-asset-title-\\(row.id)',
        'wilted-managed-asset-detail-\\(row.id)',
        'wilted-managed-asset-status-\\(row.id)',
        'wilted-managed-asset-size-\\(row.id)',
        'wilted-managed-asset-progress-\\(row.id)',
        'wilted-managed-asset-download-\\(row.id)',
        'wilted-managed-asset-cancel-\\(row.id)',
        'wilted-managed-asset-remove-\\(row.id)',
        'wilted-managed-asset-confirm-remove-\\(row.id)',
        'wilted-managed-asset-cancel-remove-\\(row.id)',
    ],
}

if __name__ == "__main__":
    unittest.main()

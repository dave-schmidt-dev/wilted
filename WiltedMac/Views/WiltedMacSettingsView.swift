import AppKit
import SwiftUI
import WiltedDomain
import WiltedProducer

enum WiltedMacSettingsScrollCoordinateSpace {
    static let name = "wilted-settings-scroll-viewport"
}

private struct WiltedMacSettingsSectionPositionKey: PreferenceKey {
    static let defaultValue: [WiltedMacSettingsSection: CGFloat] = [:]

    static func reduce(value: inout [WiltedMacSettingsSection: CGFloat],
                       nextValue: () -> [WiltedMacSettingsSection: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

// MARK: - Settings

/// Sync used to sit inside Library, above the article composer, which is both
/// the wrong altitude and out of step with the listener, where the same facts
/// live in Settings.
struct WiltedMacSettingsView: View {
    let model: WiltedMacModel
    /// Test seam for the real asset inventory, pointed at temporary fixture paths.
    let managedAssetsOverride: WiltedManagedAssets?
    /// The one provider Settings reads; the model owns it (see `WiltedMacBulletinHub`).
    let location: WiltedLocationProvider
    @Environment(\.colorScheme) private var colorScheme
    @State var choosesCustomMetadataCount = false
    /// Read by the preparation worker at each launch (see `WorkerPriority`).
    @AppStorage(WorkerPriority.userSettingKey) private var processesInBackground = true
    @State var feedPolicyBoard: WiltedMacFeedPolicyBoard
    @State private var scrollTarget: WiltedMacSettingsSection?
    @State private var sectionChangedByScroll: WiltedMacSettingsSection?

    init(
        model: WiltedMacModel,
        location: WiltedLocationProvider? = nil,
        policyBoard: WiltedMacFeedPolicyBoard? = nil,
        managedAssets: WiltedManagedAssets? = nil
    ) {
        self.model = model
        managedAssetsOverride = managedAssets
        self.location = location ?? model.bulletinHub.location
        _feedPolicyBoard = State(initialValue: policyBoard ?? WiltedMacFeedPolicyBoard(model: model))
        let savedAnchor = model.scrollAnchor(for: .settings).wrappedValue
        _scrollTarget = State(initialValue: savedAnchor == nil ? nil : model.settingsSection)
    }

    var body: some View {
        ScrollViewReader { reader in
            VStack(spacing: 0) {
                ViewThatFits(in: .horizontal) {
                    settingsTabs { model.settingsSection = $0.sections[0] }
                        .fixedSize(horizontal: true, vertical: false)
                    Menu {
                        ForEach(WiltedMacSettingsTab.allCases) { tab in
                            Button(tab.title) { model.settingsSection = tab.sections[0] }
                        }
                    } label: { Label(model.settingsTab.title, systemImage: "list.bullet") }
                        .accessibilityLabel("Jump to settings group")
                        .accessibilityValue(model.settingsTab.title)
                        .frame(maxWidth: 360)
                        .padding(.vertical, WiltedTheme.Spacing.small)
                }
                GeometryReader { viewport in
                    WiltedMacDestination(
                        title: WiltedScreenCopy.settings,
                        identifier: "wilted-mac-settings",
                        watermark: true,
                        scrollCoordinateSpaceName: WiltedMacSettingsScrollCoordinateSpace.name
                    ) {
                        settingsContent(viewportHeight: viewport.size.height)
                    }
                    .onAppear {
                        if let scrollTarget {
                            reader.scrollTo(scrollTarget.rawValue, anchor: .top)
                        }
                    }
                    .onChange(of: model.settingsSection) { _, section in
                        if sectionChangedByScroll == section {
                            sectionChangedByScroll = nil
                            return
                        }
                        scrollTarget = section
                        reader.scrollTo(section.rawValue, anchor: .top)
                    }
                    .onPreferenceChange(WiltedMacSettingsSectionPositionKey.self) { positions in
                        let sections = WiltedMacSettingsTab.allCases.flatMap(\.sections)
                        if let scrollTarget {
                            guard (positions[scrollTarget] ?? .greatestFiniteMagnitude) <= 1 else { return }
                            self.scrollTarget = nil
                        }
                        if let current = sections.last(where: {
                            // Match the target-arrival tolerance. A sub-point positive
                            // offset is visually at the top and should not clear the
                            // saved anchor as if the user returned to the page title.
                            (positions[$0] ?? .greatestFiniteMagnitude) <= 1
                        }) {
                            let savedAnchor = model.scrollAnchor(for: .settings).wrappedValue
                            guard savedAnchor != current.rawValue else { return }
                            sectionChangedByScroll = current
                            model.settingsSection = current
                        } else if model.scrollAnchor(for: .settings).wrappedValue != nil {
                            sectionChangedByScroll = .general
                            model.persistSettingsScrollPosition("destination-top")
                        }
                    }
                }
            }
        }
    }

    private func settingsTabs(select: @escaping (WiltedMacSettingsTab) -> Void) -> some View {
        HStack(spacing: WiltedTheme.Spacing.xSmall) {
            ForEach(WiltedMacSettingsTab.allCases) { tab in
                Button {
                    select(tab)
                } label: {
                    Text(tab.title)
                        .wiltedFont(.utility)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, WiltedTheme.Spacing.xSmall)
                        .padding(.vertical, WiltedTheme.Spacing.small)
                        .background {
                            if model.settingsTab == tab {
                                RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.16))
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(model.settingsTab == tab ? .isSelected : [])
                .accessibilityIdentifier("wilted-settings-tab-\(tab.id)")
            }
        }
        .padding(.horizontal, WiltedTheme.Spacing.small)
        .padding(.vertical, WiltedTheme.Spacing.xSmall)
    }

    @ViewBuilder private func settingsContent(viewportHeight: CGFloat) -> some View {
        ForEach(WiltedMacSettingsTab.allCases.flatMap(\.sections)) { section in
            VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
                if section != .reports {
                    Text(section.title)
                        .wiltedFont(.body)
                        .fontWeight(.semibold)
                }
                settingsSectionContent(for: section)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("wilted-settings-section-\(section.rawValue)")
            .padding(.bottom, WiltedTheme.Spacing.xLarge)
            // A short final section still needs enough scroll range to put its heading at the top.
            .frame(minHeight: section == .toolsAndModels ? viewportHeight : nil,
                   alignment: .topLeading)
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: WiltedMacSettingsSectionPositionKey.self,
                        value: [section: proxy.frame(
                            in: .named(WiltedMacSettingsScrollCoordinateSpace.name)).minY]
                    )
                }
            }
            .id(section.rawValue)
        }
    }

    /// The Mac inherits no text size from the system the way iPhone does, so
    /// this is the only place the reader can change it.
    var appearanceCard: some View {
        WiltedSettingsCard(title: "Appearance") {
            VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
                Picker("Text and icon size", selection: Binding(
                    get: { model.textScale },
                    set: { model.setTextScale($0) }
                )) {
                    ForEach(WiltedTheme.TextScale.allCases) { scale in
                        Text(scale.label).tag(scale)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("wilted-text-scale")
                Picker("Contrast", selection: Binding(
                    get: { model.contrast },
                    set: { model.setContrast($0) }
                )) {
                    ForEach(WiltedTheme.Contrast.allCases) { contrast in
                        Text(contrast.label).tag(contrast)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("wilted-contrast")
                Picker("Reading font", selection: Binding(
                    get: { model.readingFont },
                    set: { model.setReadingFont($0) }
                )) {
                    ForEach(WiltedTheme.ReadingFont.allCases) { font in
                        Text(font.label).tag(font)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("wilted-reading-font")
                Toggle("Show counts in navigation", isOn: Binding(
                    get: { model.showsSidebarCounts },
                    set: { model.showsSidebarCounts = $0 }
                ))
                    .accessibilityIdentifier("wilted-sidebar-counts")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-appearance-controls")
        .overlay(alignment: .topTrailing) {
            WiltedMacHelpButton(content: appearanceHelp, identifier: "wilted-appearance-help")
                .padding(WiltedTheme.Spacing.medium)
        }
    }

    var appearanceHelp: WiltedMacHelpContent {
        WiltedMacHelpContent(title: "Appearance", text: "Applies to every screen. Icons and artwork grow with the text. "
            + "System contrast follows your Mac's Increase Contrast setting; Higher uses the stronger palette in light and dark. "
            + "The reading font changes transcript prose, cue text, and Notebook excerpts and notes. "
            + "OpenDyslexic by Abbie Gonzalez is bundled under the SIL Open Font License. "
            + "Show the ready count beside Larder and the number of decisions beside Feeds in the toolbar and destination picker.")
    }

    var automationHelp: WiltedMacHelpContent {
        WiltedMacHelpContent(title: "Feed checks", text:
            "Refresh feeds: Manual waits for Refresh. On launch checks when Wilted opens; while-open schedules repeat only while it stays open. "
            + "Episodes to list when adding a feed fetches titles and notes only; audio follows your download settings. "
            + "Larder: an episode joins Larder when it finishes preparing. Episodes already played, already queued, or now playing are left alone. "
            + "Choosing Off-peak turns off immediate preparation in Larder. Downloads cost disk and bandwidth; preparing spends the machine's speech and detection models. "
            + "Feed defaults: Same as default follows these values. Change a show on its Show settings page.")
    }

    /// Automation follows the path an admitted episode actually takes. The
    /// quiet rules make that sequence scannable without introducing another
    /// settings surface or a decorative treatment competing with the cards.
    var automationCard: some View {
        WiltedSettingsCard(title: "Feed checks") {
            VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
                WiltedSettingsRow(
                    "Status",
                    value: model.automationStatus.settingsStatusText,
                    identifier: "wilted-automation-status"
                )
                if model.automationStatus.isCancellable {
                    Button("Stop") { model.cancelAutomation() }
                        .accessibilityIdentifier("wilted-automation-stop")
                }

                Divider()

                automationSectionTitle("Feeds")
                Picker("Refresh feeds", selection: refreshPolicyBinding) {
                    Text(WiltedAutomationRefreshPolicy.manual.settingsControlLabel)
                        .tag(WiltedAutomationRefreshPolicy.manual.settingsControlLabel)
                    Text(WiltedAutomationRefreshPolicy.onLaunch.settingsControlLabel)
                        .tag(WiltedAutomationRefreshPolicy.onLaunch.settingsControlLabel)
                    ForEach([6, 12, 24], id: \.self) { hours in
                        let policy = WiltedAutomationRefreshPolicy.whileOpen(everyHours: hours)
                        Text(policy.settingsControlLabel).tag(policy.settingsControlLabel)
                    }
                }
                .accessibilityIdentifier("wilted-automation-refresh-policy")

                Picker("Episodes to list when adding a feed", selection: initialMetadataPreset) {
                    Text("5").tag(5)
                    Text("10").tag(10)
                    Text("Custom").tag(0)
                }
                .accessibilityIdentifier("wilted-automation-initial-metadata-count")
                if initialMetadataPreset.wrappedValue == 0 {
                    TextField("Custom episodes (1–100)", value: initialMetadataCountBinding, format: .number)
                        .frame(width: 120)
                        .accessibilityIdentifier("wilted-automation-initial-metadata-custom")
                }

                Divider()

                automationSectionTitle("Larder")
                Toggle("Add prepared episodes to Larder", isOn: autoAddPreparedToLarderBinding)
                    .accessibilityIdentifier("wilted-automation-auto-add-to-larder")
                Toggle("Download everything in Larder", isOn: downloadEverythingBinding)
                    .accessibilityIdentifier("wilted-automation-download-everything")
                Toggle("Prepare everything downloaded", isOn: prepareEverythingBinding)
                    .disabled(isOffPeakProcessing)
                    .accessibilityIdentifier("wilted-automation-prepare-everything")
                if isOffPeakProcessing {
                    Text("Preparation follows your Off-peak hours in Listening → Preparing.")
                        .wiltedFont(.utility)
                }
                Divider()

                automationSectionTitle("Feed defaults")
                WiltedMacGlobalFeedDefaultsControls(model: model)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-automation-controls")
        .overlay(alignment: .topTrailing) {
            WiltedMacHelpButton(content: automationHelp, identifier: "wilted-automation-help")
                .padding(WiltedTheme.Spacing.medium)
        }
    }

    var processingHelp: WiltedMacHelpContent {
        WiltedMacHelpContent(title: "Processing", text:
            "Immediately starts downloaded episodes as they arrive. Manual waits until you choose Prepare. Off-peak checks once a day at Start for ready episodes. Later downloads wait until the next day. "
            + "Low-priority processing gives other apps more CPU time starting with the next preparation. It leaves playback unchanged. "
            + "Run after quitting Wilted lets downloaded episodes and Daily reports follow their saved schedules while you’re logged in and this Mac is awake. Approve Wilted in Login Items if prompted. Recent activity stays here even when you turn the switch off. "
            + "Recent windows lists the last seven Off-peak openings; open one to see each episode's outcome, time, and failure reason. "
            + "Wilted checks readiness 30 minutes before each Off-peak opening. Alerts are optional and reset after readiness recovers. "
            + "Level voices brings quiet and loud voices closer together, adds preparation time for new episodes, and lets you choose a different setting for each show. "
            + "Transcript source: Best available prefers a feed transcript and uses local speech-to-text if needed or for ad checks. "
            + "Always transcribe makes a local transcript timed to each episode's audio. "
            + "No local speech-to-text uses feed transcripts only; episodes needing an ad check cannot finish without local speech-to-text.")
    }

    var preparingCard: some View {
        WiltedSettingsCard(title: "Processing") {
            Picker("Prepare episodes", selection: processingPolicyBinding) {
                Text(WiltedAutomationProcessingPolicy.immediate.settingsControlLabel)
                    .tag(WiltedAutomationProcessingPolicy.immediate.settingsControlLabel)
                Text(WiltedAutomationProcessingPolicy.manual.settingsControlLabel)
                    .tag(WiltedAutomationProcessingPolicy.manual.settingsControlLabel)
                Text(WiltedAutomationProcessingPolicy.offPeak(defaultOffPeakWindow).settingsControlLabel)
                    .tag(WiltedAutomationProcessingPolicy.offPeak(defaultOffPeakWindow).settingsControlLabel)
            }
            .accessibilityIdentifier("wilted-automation-processing-policy")

            if isOffPeakProcessing {
                DatePicker("Start", selection: offPeakStartBinding, displayedComponents: .hourAndMinute)
                    .accessibilityIdentifier("wilted-automation-off-peak-start")
                DatePicker("End", selection: offPeakEndBinding, displayedComponents: .hourAndMinute)
                    .accessibilityIdentifier("wilted-automation-off-peak-end")
                Text(model.automationSettings.downloadEverythingOnLarder
                     ? "Kept episodes download right away."
                     : "For automatic downloads, turn on Download everything in Larder in Feeds & Reports, or enable downloads for individual shows.")
                    .wiltedFont(.utility)
                    .fixedSize(horizontal: false, vertical: true)
                Text("This Mac checks once a day at Start for ready episodes. Later downloads wait until the next day. At End, the current episode can finish.")
                    .wiltedFont(.utility)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
                Text("Uses local time. The window may continue overnight.")
                    .wiltedFont(.utility)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("wilted-automation-off-peak-explanation")
                WiltedWindowReadinessView(model: model)
                WiltedRecentWindowsView(model: model)
            }

            Toggle("Use low-priority processing", isOn: $processesInBackground)
                .help("Give automatic preparation a lower priority so it has less effect on other work.")
                .accessibilityIdentifier("wilted-processing-low-priority")

            Toggle("Level voices", isOn: levelVoicesBinding)
                .accessibilityIdentifier("wilted-automation-level-voices")

            Divider()

            automationSectionTitle("Transcript")
            Picker("Transcript source", selection: transcriptPolicyBinding) {
                ForEach([
                    WiltedAutomationTranscriptPolicy.bestAvailable,
                    .alwaysTranscribe,
                    .noLocalSTT
                ], id: \.rawValue) { policy in
                    Text(policy.settingsControlLabel).tag(policy.settingsControlLabel)
                }
            }
            .accessibilityIdentifier("wilted-automation-transcript-policy")
            if model.automationSettings.transcriptPolicy == .noLocalSTT && model.automationSettings.removeAds {
                Text(model.automationSettings.transcriptPolicyExplanation)
                    .wiltedFont(.utility)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("wilted-automation-transcript-explanation")
            }

            transcriptionLocationControls
            if isCloudTranscriptionSelected {
                cloudTranscriptionStatus
            } else {
                Picker("Transcription model", selection: localTranscriptionModelBinding) {
                    ForEach(WiltedAutomationTranscriptionModel.localCases) { option in
                        Text(option.settingsControlLabel).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("wilted-automation-transcription-model")
                Picker("Transcription precision", selection: transcriptionPrecisionBinding) {
                    ForEach(WiltedAutomationTranscriptionPrecision.allCases, id: \.self) { precision in
                        Text(precision.settingsControlLabel).tag(precision)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("wilted-automation-transcription-precision")
                Text(WiltedAutomationTranscriptionPrecision.listenerNote)
                    .wiltedFont(.utility)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("wilted-automation-transcription-precision-explanation")
                Button("Manage transcription model…") {
                    model.settingsSection = .toolsAndModels
                }
                .help("Open Tools & Models to download or remove Wilted's transcription model.")
                .accessibilityHint("Opens Tools & Models in Library & Sync")
                .accessibilityIdentifier("wilted-automation-manage-transcription-model")
            }
            if !model.isCloudTranscriptionAvailable {
                cloudSetupHint
            }

            WiltedBackgroundSettingsView(model: model)
        }
        .overlay(alignment: .topTrailing) {
            WiltedMacHelpButton(content: processingHelp, identifier: "wilted-processing-help")
                .padding(WiltedTheme.Spacing.medium)
        }
    }

    var adRemovalHelp: WiltedMacHelpContent {
        WiltedMacHelpContent(title: "Ad removal", text:
            "Remove ads applies to newly prepared episodes for shows selected for ad finding. "
            + "Chime where an ad was removed plays a short, quiet tone at each spot an advertisement was cut. "
            + "It takes effect immediately; nothing is re-prepared.")
    }

    var adRemovalCard: some View {
        WiltedSettingsCard(title: "Ad removal") {
            Toggle("Remove ads", isOn: removeAdsBinding)
                .accessibilityIdentifier("wilted-automation-remove-ads")
            Text("Applies to shows selected for ad finding.")
                .wiltedFont(.utility)
                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("wilted-automation-remove-ads-explanation")
            Toggle("Chime where an ad was removed", isOn: Binding(
                get: { model.marksRemovedAds }, set: { model.marksRemovedAds = $0 }
            ))
                .accessibilityIdentifier("wilted-automation-ad-marker")
                .help("Plays a short, quiet tone at each spot an advertisement was cut. Takes effect immediately; nothing is re-prepared.")
        }
        .overlay(alignment: .topTrailing) {
            WiltedMacHelpButton(content: adRemovalHelp, identifier: "wilted-ad-removal-help")
                .padding(WiltedTheme.Spacing.medium)
        }
    }

    func automationSectionTitle(_ title: String) -> some View {
        Text(title)
            .wiltedFont(.utility)
            .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
    }

    @ViewBuilder var cloudTranscriptionStatus: some View {
        if model.isCloudTranscriptionAvailable {
            Text(cloudTranscriptionStatusText)
                .wiltedFont(.utility)
                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("wilted-automation-cloud-transcription-status")
            if !model.hasGoogleAIConsent {
                HStack(alignment: .firstTextBaseline, spacing: WiltedTheme.Spacing.small) {
                    Text("Google's Gemini is off, so episodes Google downloads keep their ads.")
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("wilted-automation-cloud-ai-consent-status")
                    Spacer(minLength: WiltedTheme.Spacing.small)
                    Button("Review\u{2026}") { model.reviewGoogleAIConsent() }
                        .controlSize(.small)
                        .accessibilityIdentifier("wilted-automation-cloud-ai-consent-review")
                }
            }
            cloudSpendLimitControls
        }
    }

    var cloudSetupHint: some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.xSmall) {
            Text("Google Cloud transcription is not set up. Run:")
            Text(PodcastCloudTranscriptionConfig.setupCommand)
                .textSelection(.enabled)
                .accessibilityIdentifier("wilted-automation-cloud-transcription-setup-command")
        }
        .wiltedFont(.utility)
        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("wilted-automation-cloud-transcription-setup")
    }

    /// The library publisher's card, or its not-running state when no engine is selected.
    @ViewBuilder var syncCard: some View {
        WiltedMacLibrarySyncCard(model: model)
    }
}

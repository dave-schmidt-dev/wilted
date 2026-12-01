import SwiftUI
import WiltedDomain
#if canImport(WiltedProducer)
import WiltedProducer
#endif

extension WiltedMacReportsCard {
    @ViewBuilder var headlinesCard: some View {
        WiltedSettingsCard(title: "Headlines") {
            VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
                HStack {
                    Toggle("Read headlines aloud", isOn: reportsBinding(\.headlinesEnabled))
                        .accessibilityIdentifier("wilted-reports-headlines")
                    Spacer(minLength: WiltedTheme.Spacing.small)
                    Button("Add headline feed") { showsHeadlineSources = true }
                        .accessibilityIdentifier("wilted-reports-add-news-feed")
                }
                note("Reads eligible posts from your headline feeds at an ad break.",
                     id: "wilted-reports-headlines-explanation")
                #if canImport(WiltedProducer)
                roleVoicePicker(
                    title: "Headline voice",
                    selection: Binding(get: { model.headlineVoiceID }, set: { model.selectHeadlineVoice($0) }),
                    identifier: "wilted-reports-headline-voice")
                readingVoiceSection
                #endif
                topicsSection
                    .padding(.leading, WiltedTheme.Spacing.large)
                Toggle("Scrolling news ticker", isOn: Binding(get: { model.headlineTickerEnabled },
                    set: { model.headlineTickerEnabled = $0 }))
                    .accessibilityIdentifier("wilted-reports-headline-ticker")
                Stepper(
                    value: Binding(
                        get: { model.headlineToastDurationSeconds },
                        set: { model.headlineToastDurationSeconds = $0 }),
                    in: WiltedMacHeadlineToastPreference.durationRange,
                    step: WiltedMacHeadlineToastPreference.durationStep
                ) {
                    labeledValue("Headline alert", "\(model.headlineToastDurationSeconds) seconds")
                }
                .accessibilityIdentifier("wilted-reports-headline-toast-duration")
                WiltedMacHeadlineHistoryDisclosure(
                    model: model, isExpanded: $showsHeadlineHistory,
                    chooseReadingVoice: { model.openReadingVoiceSettings() })
            }
        }
    }

    @ViewBuilder var morningReportCard: some View {
        WiltedSettingsCard(title: "Morning report") {
            VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
                Toggle("Build one each day", isOn: reportsBinding(\.reportEnabled))
                    .accessibilityIdentifier("wilted-reports-daily")
                DatePicker("Report time", selection: reportTimeBinding, displayedComponents: .hourAndMinute)
                    .disabled(!settings.reportEnabled)
                    .accessibilityIdentifier("wilted-reports-time")
                #if canImport(WiltedProducer)
                roleVoicePicker(
                    title: "Voice",
                    selection: Binding(get: { model.morningReportVoiceID }, set: { model.selectMorningReportVoice($0) }),
                    identifier: "wilted-reports-morning-report-voice")
                reportStatusRow
                #endif
            }
        }
    }

    #if canImport(WiltedProducer)
    @ViewBuilder private var readingVoiceSection: some View {
        Picker("Story voice", selection: Binding(
            get: { model.selectedReadingVoiceID ?? "" },
            set: { model.selectReadingVoice($0.isEmpty ? nil : $0) })) {
                Text("Choose a voice").tag("")
                ForEach(ApprovedReadingVoiceID.allCases, id: \.rawValue) { voice in
                    Text("\(voice.displayName) — \(model.readingVoiceAvailabilityText(for: voice))")
                        .tag(voice.rawValue)
                        .disabled(!model.readingVoiceIsAvailable(voice))
                }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("wilted-reports-reading-voice")
        Text(model.readingVoiceSelection.selectedStatus)
            .wiltedFont(.utility)
            .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("wilted-reports-reading-voice-status")
    }

    /// The last report's outcome in one caption line, and a text button to build one now.
    @ViewBuilder private var reportStatusRow: some View {
        let controller = model.morningReport
        HStack(alignment: .firstTextBaseline) {
            if let line = controller.state.caption() {
                note(line, id: "wilted-reports-daily-status")
            }
            Spacer(minLength: WiltedTheme.Spacing.large)
            Button("Build now") { Task { await controller.buildNow() } }
                .disabled(WiltedMorningReportState.buildNowDisabled(
                    state: controller.state, reportEnabled: settings.reportEnabled))
                .help(WiltedMorningReportState.buildNowHelp(
                    state: controller.state, reportEnabled: settings.reportEnabled))
                .accessibilityIdentifier("wilted-reports-build-now")
        }
    }
    #endif

    /// Skip sports, the listener's own words, and how many of the current headlines they skip.
    @ViewBuilder private var topicsSection: some View {
        Toggle("Skip sports headlines", isOn: reportsBinding(\.skipSportsHeadlines))
            .accessibilityIdentifier("wilted-reports-skip-sports")
        LabeledContent("Also skip") {
            TextField("Also skip", text: $skipWordsText, prompt: Text("Words, separated by commas"))
                .labelsHidden()
                .frame(maxWidth: 280)
                .onSubmit(commitSkipWords)
                .accessibilityIdentifier("wilted-reports-skip-words")
        }
        if let line = Self.skippedNote(model.bulletinHub.status.skippedHeadlineCount) {
            note(line, id: "wilted-reports-skipped-count")
        }
    }

    private func commitSkipWords() {
        let words = skipWordsText.split(separator: ",").map(String.init)
        model.updateAutomationSettings { current in current.updatingReports { $0.skippedHeadlineWords = words } }
        skipWordsText = Self.wordsText(model.automationSettings.skippedHeadlineWords)
    }

    private var reportTimeBinding: Binding<Date> {
        Binding(
            get: {
                let time = settings.reportTime
                return Calendar.current.date(from: DateComponents(hour: time.hour, minute: time.minute)) ?? .now
            },
            set: { date in
                let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
                guard let hour = parts.hour, let minute = parts.minute,
                      let time = WiltedAutomationLocalTime(hour: hour, minute: minute) else { return }
                model.updateAutomationSettings { current in current.updatingReports { $0.reportTime = time } }
            })
    }

    static func wordsText(_ words: [String]) -> String { words.joined(separator: ", ") }

    /// How many of the headlines the news feeds list now are skipped; nil when none is.
    static func skippedNote(_ count: Int) -> String? {
        switch count {
        case ..<1: nil
        case 1: "1 current headline is skipped by these topics."
        default: "\(count) current headlines are skipped by these topics."
        }
    }
}

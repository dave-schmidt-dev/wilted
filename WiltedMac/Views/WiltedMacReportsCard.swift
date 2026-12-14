import AppKit
import SwiftUI
import WiltedDomain
#if canImport(WiltedProducer)
import WiltedProducer
#endif

// MARK: - Reports

/// Settings > Reports: spoken bulletins, weather alerts and location, headlines, and the morning report.
/// Interruptions are off until the listener turns them on.
struct WiltedMacReportsCard: View {
    let model: WiltedMacModel
    let location: WiltedLocationProvider
    @State var feedPolicyBoard: WiltedMacFeedPolicyBoard
    @Environment(\.colorScheme) var colorScheme
    @State var latitudeText = ""
    @State var longitudeText = ""
    @State var contactText = ""
    @State var skipWordsText = ""
    @State var coordinateProblem = false
    @State var showsHeadlineSources = false
    @State var showsHeadlineHistory = false
    @FocusState var focusedLocationField: LocationField?
    let readinessOverride: BulletinReadiness?

    enum LocationField { case latitude, longitude }

    init(model: WiltedMacModel, location: WiltedLocationProvider, policyBoard: WiltedMacFeedPolicyBoard? = nil,
         readinessOverride: BulletinReadiness? = nil) {
        self.model = model
        self.location = location
        _feedPolicyBoard = State(initialValue: policyBoard ?? WiltedMacFeedPolicyBoard(model: model))
        self.readinessOverride = readinessOverride
    }

    var settings: WiltedAutomationSettings { model.automationSettings }

    var body: some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.large) {
            bulletinsCard
            weatherCard
            headlinesCard
            morningReportCard
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-reports-controls")
#if canImport(WiltedProducer)
        .sheet(isPresented: $showsHeadlineSources) {
            WiltedMacHeadlineSourceSheet(model: model, policyBoard: feedPolicyBoard)
        }
#endif
        .task {
            latitudeText = settings.typedLatitude.map(Self.decimal) ?? ""
            longitudeText = settings.typedLongitude.map(Self.decimal) ?? ""
            contactText = settings.nwsContact
            skipWordsText = Self.wordsText(settings.skippedHeadlineWords)
            location.typedCoordinates = settings.typedCoordinates
        }
#if canImport(WiltedProducer)
        .task {
            await model.refreshReadingVoiceAvailability()
        }
#endif
    }

    @ViewBuilder private var bulletinsCard: some View {
        WiltedSettingsCard(title: "Bulletins") {
            VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
                Toggle("Read bulletins while playing", isOn: reportsBinding(\.interruptionsEnabled))
                    .accessibilityIdentifier("wilted-reports-interruptions")
                note(Self.interruptionsSummary, id: "wilted-reports-interruptions-summary")
                #if canImport(WiltedProducer)
                if settings.interruptionsEnabled {
                    readinessSection
                }
                #endif
                if let line = WiltedMacBulletinHub.statusLine(model.bulletinHub.status) {
                    note(line, id: "wilted-reports-bulletin-status")
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            WiltedMacHelpButton(content: Self.help, identifier: "wilted-reports-help")
                .padding(WiltedTheme.Spacing.medium)
        }
    }

    #if canImport(WiltedProducer)
    @ViewBuilder func roleVoicePicker(
        title: String,
        selection: Binding<ApprovedReadingVoiceID>,
        identifier: String
    ) -> some View {
        Picker(title, selection: selection) {
            voiceOptions { $0 }
        }
        .pickerStyle(.menu)
        .accessibilityIdentifier(identifier)
    }

    /// Voice menu entries grouped under their accent, so 13 voices stay scannable.
    /// `tag` maps a voice to the picker's selection value type.
    @ViewBuilder func voiceOptions<Value: Hashable>(
        tag: @escaping (ApprovedReadingVoiceID) -> Value
    ) -> some View {
        ForEach(ApprovedReadingVoiceID.Accent.allCases) { accent in
            Section(accent.title) {
                ForEach(ApprovedReadingVoiceID.voices(in: accent)) { voice in
                    Text("\(voice.displayName) — \(model.readingVoiceAvailabilityText(for: voice))")
                        .tag(tag(voice))
                        .disabled(!model.readingVoiceIsAvailable(voice))
                }
            }
        }
    }

    @ViewBuilder private var readinessSection: some View {
        let hub = model.bulletinHub
        let readiness = readinessOverride ?? hub.readiness
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
            ForEach(readiness.lines, id: \.self) { line in readinessRow(line) }
            Button("Play a test bulletin") { _ = model.bulletinHub.playTestBulletin() }
                .accessibilityIdentifier("wilted-reports-test-bulletin")
        }
        .padding(.leading, WiltedTheme.Spacing.small)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-reports-readiness")
        .task(id: model.store.map(ObjectIdentifier.init)) {
            await hub.refreshNewsSourceReadiness()
        }
        .onChange(of: model.isPresentingAddSheet) { _, presented in
            if !presented { refreshNewsSourceReadiness() }
        }
        .onChange(of: model.subscriptions) { _, _ in refreshNewsSourceReadiness() }
    }

    @ViewBuilder private func readinessRow(_ line: BulletinReadiness.Line) -> some View {
        HStack(alignment: .top, spacing: WiltedTheme.Spacing.small) {
            Text(line.text)
                .wiltedFont(.utility)
                .foregroundStyle(WiltedTheme.color(readinessColor(line), scheme: colorScheme))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            switch line {
            case .news:
                Button("Add headline feed") { showsHeadlineSources = true }
                    .accessibilityIdentifier("wilted-reports-readiness-add-news-feed")
            case .ready, .checkingNews, .chooseSources:
                EmptyView()
            case .weather, .locationDenied:
                Button("Set location") { focusLocationFields() }
                    .accessibilityIdentifier("wilted-reports-set-location")
            case .sound:
                Button("Try again") { model.bulletinHub.retryBulletinOutputCheck() }
                    .accessibilityIdentifier("wilted-reports-retry-sound-check")
            case .unknownNews:
                Button("Check headline feeds") { refreshNewsSourceReadiness() }
                    .accessibilityIdentifier("wilted-reports-refresh-news-readiness")
            }
        }
    }

    private func readinessColor(_ line: BulletinReadiness.Line) -> WiltedTheme.ColorToken {
        switch line {
        case .ready: .success
        case .checkingNews: .secondaryText
        default: .degraded
        }
    }

    private func refreshNewsSourceReadiness() {
        Task { await model.bulletinHub.refreshNewsSourceReadiness() }
    }
    #endif

    // MARK: Bindings and text

    func reportsBinding<Value>(_ keyPath: WritableKeyPath<WiltedAutomationSettings.ReportsFields, Value>)
        -> Binding<Value> {
        Binding(
            get: { WiltedAutomationSettings.ReportsFields(model.automationSettings)[keyPath: keyPath] },
            set: { value in
                model.updateAutomationSettings { current in current.updatingReports { $0[keyPath: keyPath] = value } }
            })
    }

    func note(_ text: String, id: String) -> some View {
        Text(text)
            .wiltedFont(.utility)
            .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier(id)
    }

    func labeledValue(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
            Spacer(minLength: WiltedTheme.Spacing.large)
            Text(value).foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
        }
    }

    static let interruptionsSummary = "Reads weather alerts and headlines at an ad break, then resumes playback."

    static let help = WiltedMacHelpContent(title: "Reports", text:
        "Bulletins: at an ad break, playback pauses, reads ready weather alerts and headlines, then resumes. Off until you turn it on. "
        + "Story voice reads stories you choose with Listen next; the other voices are set per card. "
        + "Voices are Kokoro voices generated on this Mac; pick American or British voices for each. "
        + "Headlines about sports or matching Also skip are hidden from spoken bulletins, Recent stories and the ticker. "
        + "The ticker runs even when spoken bulletins are off; hover to pause, click for story actions, or right-click to add to Larder or Notebook. "
        + "Headline alerts fade after the set time; point to one to keep it open. "
        + "Typed coordinates override Mac location; press Return to save, or clear both to use Mac location. "
        + "The weather contact is optional and sent to the National Weather Service; blank does not disable weather alerts. "
        + "Morning report: today's local National Weather Service forecast and up to five stories from the last 12 hours, ranked by how many followed feeds carry each, that pass your headline filters. "
        + "It is saved in Larder > All and runs at the chosen time while Wilted is open, or after quitting when enabled in Listening > Processing (up to two hours' catch-up). It needs a forecast or a working headline feed. Build now runs it immediately.")

    /// Why weather alerts and speech controls are inactive while interruptions are off.
    static func interruptionsOffNote(interruptionsEnabled: Bool) -> String? {
        interruptionsEnabled ? nil : "Turn on Read bulletins while playing to use weather alerts and spoken headlines."
    }
}

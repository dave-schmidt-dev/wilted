import SwiftUI
import WiltedLibrary

struct WiltedMacCloudSettingsView: View {
    /// Card title; names the per-feed handoff so it is not confused with Preparing → Transcription.
    static let cardTitle = "Per-feed Cloud handoff"
    /// One-line caption under the title.
    static let cardCaption = "Moves one feed's preparation to a Cloud host."
    let model: WiltedMacModel
    let refreshOnAppear: Bool
    @Environment(\.colorScheme) private var colorScheme
    @State private var showsConsent = false
    @State private var showsReturnConfirmation = false
    @State private var consentInjection: WiltedMacCloudSettingsInjection?
    @State private var returnInjection: WiltedMacCloudSettingsInjection?

    private var injection: WiltedMacCloudSettingsInjection? { model.cloudPreparationSettingsInjection }
    private var summary: CloudPreparationSettingsSummary { model.cloudPreparationSettingsSummary }

    init(model: WiltedMacModel, refreshOnAppear: Bool = true) {
        self.model = model
        self.refreshOnAppear = refreshOnAppear
    }

    var body: some View {
        settingsCard
        .task {
            if refreshOnAppear { await model.refreshCloudPreparationSettings() }
        }
        .sheet(isPresented: $showsConsent) {
            if let injection = consentInjection {
                CloudPreparationConsentSheet(
                    feedName: injection.feedName,
                    includesFixtureLabels: injection.consent.syntheticFixtureLabelsApproved
                ) { publicFeedConfirmed, baselineConfirmed, fixtureLabelsConfirmed in
                    showsConsent = false
                    Task {
                        await model.beginCloudPreparationFromSettings(
                            consentingTo: injection,
                            confirmedPublicFeed: publicFeedConfirmed,
                            confirmedBaselineMetadata: baselineConfirmed,
                            confirmedSyntheticFixtureLabels: fixtureLabelsConfirmed
                        )
                    }
                } cancel: {
                    showsConsent = false
                    consentInjection = nil
                }
                .frame(minWidth: 380, minHeight: 330)
            }
        }
        .confirmationDialog(
            "Return preparation to this Mac?", isPresented: $showsReturnConfirmation,
            titleVisibility: .visible
        ) {
            Button("Return to this Mac", role: .destructive) {
                if let selected = returnInjection {
                    Task { await model.returnCloudPreparationToLocalFromSettings(for: selected) }
                }
            }
            Button("Cancel", role: .cancel) { returnInjection = nil }
        } message: {
            Text("The Mac will take back preparation for this feed after the return is acknowledged.")
        }
    }

    private var settingsCard: some View {
        WiltedSettingsCard(title: Self.cardTitle) {
            VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
                Text(Self.cardCaption)
                    .wiltedFont(.utility)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("wilted-cloud-preparation-caption")
                HStack(spacing: WiltedTheme.Spacing.small) {
                    if model.cloudPreparationSettingsIsChecking { WiltedLoadingMotif(size: .compact) }
                    Text(summary.statusLine)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.primaryText, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("wilted-cloud-preparation-status")
                }
                if let feedLine = summary.feedLine {
                    Text(feedLine)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("wilted-cloud-preparation-feed")
                }
                if let reason = summary.reason {
                    Text(reason)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("wilted-cloud-preparation-reason")
                }
                if let hint = model.cloudHandbackInstruction {
                    Text(hint)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("wilted-cloud-preparation-handback-hint")
                }
                actions
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-cloud-preparation-settings")
    }

    @ViewBuilder private var actions: some View {
        if !model.cloudPreparationSettingsIsChecking {
            if let injection {
                switch summary.phase {
                case .local where model.canStartCloudPreparationFromSettings:
                    Button {
                        consentInjection = injection
                        showsConsent = true
                    } label: {
                        Label("Start synthetic handoff for \(injection.feedName)", systemImage: "arrow.up.arrow.down")
                            .frame(maxWidth: .infinity, minHeight: WiltedTheme.Spacing.minimumTouchTarget, alignment: .leading)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("wilted-cloud-preparation-opt-in")
                case .local:
                    EmptyView()
                case .cloudConnected where model.canRetryCloudPreparationTransfer:
                    Button {
                        returnInjection = injection
                        showsReturnConfirmation = true
                    } label: {
                        Label("Return preparation to this Mac", systemImage: "arrow.uturn.backward")
                            .frame(maxWidth: .infinity, minHeight: WiltedTheme.Spacing.minimumTouchTarget, alignment: .leading)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("wilted-cloud-preparation-return")
                case .activationPending where model.canRetryCloudPreparationTransfer,
                     .returnPending where model.canRetryCloudPreparationTransfer,
                     .applyingLocal where model.canRetryCloudPreparationTransfer:
                    Button("Retry cloud handoff") { Task { await model.retryCloudPreparationFromSettings() } }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("wilted-cloud-preparation-retry")
                case .cloudUnverified where model.canVerifyCloudPreparationAuthority:
                    Button("Verify cloud ownership") {
                        Task { await model.verifyCloudPreparationAuthorityFromSettings() }
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("wilted-cloud-preparation-verify-owner")
                case .cloudUnverified where model.canRetryCloudPreparationConnection:
                    Button("Check connection") { Task { await model.retryCloudPreparationFromSettings() } }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("wilted-cloud-preparation-retry")
                default:
                    EmptyView()
                }
            } else if summary.phase == .cloudUnverified, model.canRetryCloudPreparationConnection {
                Button("Check connection") { Task { await model.retryCloudPreparationFromSettings() } }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("wilted-cloud-preparation-retry")
            }
        }
    }
}

struct CloudPreparationConsentSheet: View {
    let feedName: String
    let includesFixtureLabels: Bool
    let confirm: (Bool, Bool, Bool) -> Void
    let cancel: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var confirmsPublicFeed = false
    @State private var confirmsBaselineMetadata = false
    @State private var confirmsFixtureLabels = false

    var body: some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.medium) {
            Text("Confirm synthetic handoff")
                .wiltedFont(.title)
                .foregroundStyle(WiltedTheme.color(.primaryText, scheme: colorScheme))
            Text("Only \(feedName) will be selected. The Mac controls this handoff.")
                .wiltedFont(.utility)
                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                .fixedSize(horizontal: false, vertical: true)
            Text("\(includesFixtureLabels ? "Fixed sponsor labels from the deterministic fixture are included." : "No sponsor labels are included.") Only this public feed's episode metadata and fingerprints are shared. No listening history or private media is shared. No live labelling service or provider charge is used.")
                .wiltedFont(.utility)
                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                .fixedSize(horizontal: false, vertical: true)
            Toggle("I confirm this is a public podcast feed", isOn: $confirmsPublicFeed)
                .wiltedFont(.utility)
                .accessibilityIdentifier("wilted-cloud-preparation-consent-public-feed")
            Toggle("I consent to the baseline episode metadata and fingerprints", isOn: $confirmsBaselineMetadata)
                .wiltedFont(.utility)
                .accessibilityIdentifier("wilted-cloud-preparation-consent-baseline")
            if includesFixtureLabels {
                Toggle("I approve the fixed synthetic sponsor labels", isOn: $confirmsFixtureLabels)
                    .wiltedFont(.utility)
                    .accessibilityIdentifier("wilted-cloud-preparation-consent-fixture-labels")
            }
            HStack {
                Button("Cancel", action: cancel).buttonStyle(.bordered)
                Spacer()
                Button("Continue") {
                    confirm(confirmsPublicFeed, confirmsBaselineMetadata, confirmsFixtureLabels)
                }
                    .buttonStyle(.borderedProminent)
                    .disabled(!confirmsPublicFeed || !confirmsBaselineMetadata
                              || (includesFixtureLabels && !confirmsFixtureLabels))
                    .accessibilityIdentifier("wilted-cloud-preparation-consent-confirm")
            }
        }
        .padding(WiltedTheme.Spacing.large)
        .onAppear { confirmsFixtureLabels = false }
    }
}

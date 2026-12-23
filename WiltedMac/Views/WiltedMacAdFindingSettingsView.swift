import SwiftUI
import WiltedDomain
import WiltedProducer

// MARK: - Settings card

/// The Ad finding card in Settings: the provider key, global switch, consent summary,
/// and today's request count. Per-show consent lives on each Show settings page.
struct WiltedMacAdFindingSettingsView: View {
    private let appModel: WiltedMacModel
    private let board: WiltedMacFeedPolicyBoard
    @Environment(\.colorScheme) private var colorScheme
    @State private var presentedDestination: Destination?

    private enum Destination: Identifiable {
        case allShows
        case showSettings(String)

        var id: String {
            switch self {
            case .allShows: "all-shows"
            case let .showSettings(feedID): "show-settings-\(feedID)"
            }
        }
    }

    init(model appModel: WiltedMacModel, board: WiltedMacFeedPolicyBoard) {
        self.appModel = appModel
        self.board = board
    }

    private var model: WiltedMacAdFindingSettings { appModel.adFinding }
    private var subscriptions: [WiltedMacSubscription] { appModel.subscriptions }

    private var podcastSubscriptions: [WiltedMacSubscription] {
        subscriptions.filter { !WiltedMacFeedKind.isArticleSubscription($0) }
    }

    private var allowedPodcastShowCount: Int {
        let allowed = board.confirmedAdFeedIDs
        return podcastSubscriptions.filter { allowed.contains($0.id) }.count
    }

    var body: some View {
        WiltedSettingsCard(title: "Ad finding") {
            VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
                Toggle("Find ads with the online labeller", isOn: Binding(
                    get: { model.isOnlineFindingOn }, set: { model.setOnlineFinding($0) }
                ))
                .accessibilityIdentifier("wilted-ad-finding-switch")
                if let cloudNote = WiltedMacAdFindingSettings.cloudServicesNote(
                    isCloudTranscription: appModel.automationSettings.transcriptionModel.isCloud,
                    macProviderName: appModel.providers.provider.displayName,
                    hasGoogleAIConsent: appModel.hasGoogleAIConsent
                ) {
                    Text(cloudNote)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("wilted-ad-finding-cloud-services-note")
                }
                if let message = model.switchMessage {
                    Text(message)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.degraded, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("wilted-ad-finding-switch-message")
                }
                if model.isOnlineFindingOn {
                    Divider()
                    Button {
                        presentedDestination = .allShows
                    } label: {
                        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.xSmall) {
                            Text("\(allowedPodcastShowCount) of \(podcastSubscriptions.count) podcasts selected for ad finding")
                                .wiltedFont(.utility)
                                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                                .lineLimit(nil)
                                .fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: WiltedTheme.Spacing.xSmall) {
                                Text("All shows")
                                    .wiltedFont(.utility)
                                    .foregroundStyle(WiltedTheme.color(.wiltedLeaf, scheme: colorScheme))
                                Image(systemName: "chevron.right")
                                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                                    .accessibilityHidden(true)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(allowedPodcastShowCount) of \(podcastSubscriptions.count) podcasts selected for ad finding. All shows")
                    .accessibilityIdentifier("wilted-ad-finding-consent-summary")
                    Text("Show exclusions apply to ad finding only. Transcript correction follows its own setting in Providers.")
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("wilted-ad-finding-scope-note")
                    if let paused = model.providerPausedSentence {
                        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.xSmall) {
                            HStack(alignment: .firstTextBaseline) {
                                Text("Provider")
                                    .wiltedFont(.body)
                                    .foregroundStyle(WiltedTheme.color(.primaryText, scheme: colorScheme))
                                Spacer(minLength: WiltedTheme.Spacing.small)
                                Button("Retry") {
                                    let selectedProvider = appModel.providers.provider
                                    Task {
                                        await model.retryProviderPause {
                                            let succeeded = await appModel.providers.check(selectedProvider)
                                            return succeeded && appModel.providers.provider == selectedProvider
                                        }
                                    }
                                }
                                .disabled(appModel.providers.isChecking(appModel.providers.provider))
                                .accessibilityIdentifier("wilted-ad-finding-provider-retry")
                            }
                            Text(paused)
                                .wiltedFont(.utility)
                                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("wilted-ad-finding-provider-paused")
                        }
                    }
                    Divider()
                    WiltedSettingsRow(
                        "Requests today",
                        value: "\(model.requestsToday) of \(model.dailyCap)",
                        identifier: "wilted-ad-finding-requests"
                    )
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            WiltedMacHelpButton(content: help, identifier: "wilted-ad-finding-help")
                .padding(WiltedTheme.Spacing.medium)
        }
        .sheet(item: $presentedDestination) { destination in
            switch destination {
            case .allShows:
                allShowsPage
            case let .showSettings(feedID):
                showSettingsPage(feedID: feedID)
            }
        }
        .sheet(isPresented: Binding(
            get: { model.isConfirming }, set: { if !$0 { model.cancel() } }
        )) {
            WiltedMacAdFindingConfirmSheet(model: model, board: board) {
                board.refreshAdPreferences()
            }
        }
        .task {
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                model.refreshRequestCount()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-ad-finding-controls")
    }

    var allShowsPage: some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.medium) {
            HStack {
                Text("All shows")
                    .wiltedFont(.title)
                    .foregroundStyle(WiltedTheme.color(.primaryText, scheme: colorScheme))
                Spacer()
                Button("Done") { presentedDestination = nil }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("wilted-settings-all-shows-done")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(podcastSubscriptions.enumerated()), id: \.element.id) { index, subscription in
                        if index > 0 { Divider() }
                        Button {
                            presentedDestination = .showSettings(subscription.id)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: WiltedTheme.Spacing.xSmall) {
                                    Text(subscription.title)
                                        .wiltedFont(.body)
                                        .foregroundStyle(WiltedTheme.color(.primaryText, scheme: colorScheme))
                                    Text(WiltedMacFeedKind.isArticleSubscription(subscription) ? "Article feed" : "Podcast")
                                        .wiltedFont(.utility)
                                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                                    .accessibilityHidden(true)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("wilted-settings-all-show-\(subscription.id)")
                        .padding(.vertical, WiltedTheme.Spacing.small)
                    }
                }
            }
        }
        .padding(WiltedTheme.Spacing.large)
        .frame(width: 560, height: 620)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-settings-all-shows-page")
    }

    @ViewBuilder private func showSettingsPage(feedID: String) -> some View {
        if let subscription = appModel.subscriptions.first(where: { $0.id == feedID }) {
            VStack(spacing: 0) {
                HStack {
                    Button("All shows") { presentedDestination = .allShows }
                        .accessibilityIdentifier("wilted-settings-all-shows-back")
                    Spacer()
                    Button("Done") { presentedDestination = nil }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("wilted-feed-sheet-done")
                }
                .padding(.horizontal, WiltedTheme.Spacing.large)
                .padding(.top, WiltedTheme.Spacing.small)

                WiltedMacShowSettingsView(model: appModel, board: board, subscription: subscription)
            }
        }
    }

    private var help: WiltedMacHelpContent {
        WiltedMacHelpContent(title: "Ad finding", text:
            "The selected online service checks transcripts for ad breaks during preparation. Shows confirmed in Show settings are sent for ad finding. Exclusions apply to ad finding only. Transcript correction has its own setting in Providers. Local correction stays on this Mac. If you enable cloud correction, Wilted sends two requests for each eligible preparation or Prepare Again across every show. These requests are outside the daily ad-finding limit. Your provider may bill for them.")
    }
}

// MARK: - Confirm sheet

/// The confirm sheet's content, on its own so a headless test can render it
/// without presenting it.
struct WiltedMacAdFindingConfirmSheet: View {
    let model: WiltedMacAdFindingSettings
    private let board: WiltedMacFeedPolicyBoard?
    private let onConfirm: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    init(
        model: WiltedMacAdFindingSettings,
        board: WiltedMacFeedPolicyBoard? = nil,
        onConfirm: @escaping () -> Void = {}
    ) {
        self.model = model
        self.board = board
        self.onConfirm = onConfirm
    }

    var body: some View {
        let _ = board?.confirmedAdFeedIDs
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.medium) {
            Text("Turn on online ad finding?")
                .wiltedFont(.title)
                .foregroundStyle(WiltedTheme.color(.primaryText, scheme: colorScheme))
            ScrollView {
                VStack(alignment: .leading, spacing: WiltedTheme.Spacing.medium) {
                    group("Selected for ad finding", shows: model.sheetSentShows)
                    Divider()
                    group("Other shows", shows: model.sheetNotSentShows, detail: model.confirmationNotSentMessage)
                    Text("Show exclusions apply to ad finding only. Transcript correction follows its own setting in Providers.")
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                    Text("For shows you add later, turn on ad finding in Show settings.")
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Button("Cancel") { model.cancel() }
                    .accessibilityIdentifier("wilted-ad-finding-sheet-cancel")
                Spacer()
                Button("Confirm") {
                    model.confirm()
                    onConfirm()
                }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("wilted-ad-finding-sheet-confirm")
            }
        }
        .padding(WiltedTheme.Spacing.large)
        .frame(width: 460, height: 520)
        .background(WiltedTheme.color(.card, scheme: colorScheme))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-ad-finding-sheet")
    }

    /// A read-only preview of the show's route and owner choices.
    private func group(
        _ title: String, shows: [WiltedMacAdFindingSettings.Show],
        detail: ((WiltedMacAdFindingSettings.Show) -> String)? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
            Text(title)
                .wiltedFont(.utility)
                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
            ForEach(shows) { show in
                HStack(alignment: .top, spacing: WiltedTheme.Spacing.small) {
                    VStack(alignment: .leading, spacing: WiltedTheme.Spacing.xSmall) {
                        Text(show.title)
                            .wiltedFont(.body)
                            .foregroundStyle(WiltedTheme.color(.primaryText, scheme: colorScheme))
                        if let detail {
                            Text(detail(show))
                                .wiltedFont(.utility)
                                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: WiltedTheme.Spacing.large)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("wilted-ad-finding-confirm-show-\(show.feedID)")
            }
        }
    }
}

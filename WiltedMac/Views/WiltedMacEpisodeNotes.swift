import SwiftUI

/// Both library surfaces open the exact row's notes without changing the queue.
struct WiltedMacEpisodeNotesTitle<Content: View>: View {
    let id: String
    let title: String
    let prefix: String
    let font: WiltedTheme.TypographyRole
    @Binding var isPresented: Bool
    var titleLineLimit = 1
    /// A title already carrying its own runs, such as a rule match highlight.
    /// Nil -- every caller that predates the rules preview -- draws `title`.
    let attributedTitle: AttributedString?
    @Environment(\.wiltedTextScale) private var textScale
    @Environment(\.colorScheme) private var colorScheme
    @ViewBuilder let content: () -> Content

    /// A surface that knows only the identity and title a row carries, such as
    /// a History record or a playlist entry, without a whole `WiltedMacEpisode`.
    init(
        id: String,
        title: String,
        prefix: String,
        font: WiltedTheme.TypographyRole = .body,
        isPresented: Binding<Bool>,
        titleLineLimit: Int = 1,
        attributedTitle: AttributedString? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.id = id
        self.title = title
        self.prefix = prefix
        self.font = font
        self._isPresented = isPresented
        self.titleLineLimit = titleLineLimit
        self.attributedTitle = attributedTitle
        self.content = content
    }

    /// The row's episode, when the surface has the whole row in hand.
    init(
        episode: WiltedMacEpisode,
        prefix: String,
        font: WiltedTheme.TypographyRole = .body,
        isPresented: Binding<Bool>,
        titleLineLimit: Int = 1,
        attributedTitle: AttributedString? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.init(
            id: episode.id, title: episode.title, prefix: prefix, font: font,
            isPresented: isPresented, titleLineLimit: titleLineLimit, attributedTitle: attributedTitle,
            content: content)
    }

    var body: some View {
        Button { isPresented = true } label: {
            titleText
                .wiltedFont(font)
                .foregroundStyle(WiltedTheme.color(.primaryText, scheme: colorScheme))
                // A reader who enlarged the app's text keeps the whole title:
                // the row grows downward instead of clipping the words that
                // decide whether to keep or skip the episode. System size
                // remains the established one-, two-, or three-line geometry.
                .lineLimit(textScale == .standard ? titleLineLimit : nil)
                .fixedSize(horizontal: false, vertical: true)
        }
        .wiltedTextLink(.symbol("info.circle"))
        .help("Show notes for \(title)")
        .accessibilityLabel("Show notes for \(title)")
        .accessibilityIdentifier("\(prefix)-show-notes-\(id)")
        .popover(isPresented: $isPresented, arrowEdge: .bottom, content: content)
    }

    @ViewBuilder private var titleText: some View {
        if let attributedTitle {
            Text(attributedTitle)
        } else {
            Text(title)
        }
    }
}

struct WiltedMacEpisodeNotes<Actions: View>: View {
    let info: WiltedMacEpisodeInfo
    let prefix: String
    /// The transcript source, when this popover offers the Transcript tab.
    /// Without one the popover is exactly the notes it always was.
    let source: WiltedMacEpisodeInfoSource?
    @ViewBuilder let actions: () -> Actions
    @Environment(\.colorScheme) private var colorScheme
    @State private var section: WiltedMacEpisodeNotesSection
    /// The transcript read is owned here, so it survives tab switches.
    @State private var transcriptLoad: WiltedMacEpisodeTranscriptLoad?
    @State private var transcriptAttempt = 0

    static func linkedNotes(for episode: WiltedMacEpisode) -> AttributedString? {
        linkedNotes(in: episode.notes)
    }

    private static func linkedNotes(in notes: String?) -> AttributedString? {
        guard let notes, !notes.isEmpty else { return nil }
        return WiltedShowNotes.linked(notes)
    }

    init(
        info: WiltedMacEpisodeInfo,
        prefix: String,
        source: WiltedMacEpisodeInfoSource? = nil,
        initialSection: WiltedMacEpisodeNotesSection = .notes,
        @ViewBuilder actions: @escaping () -> Actions
    ) {
        self.info = info
        self.prefix = prefix
        self.source = source
        self.actions = actions
        _section = State(initialValue: initialSection)
    }

    init(
        episode: WiltedMacEpisode,
        prefix: String,
        source: WiltedMacEpisodeInfoSource? = nil,
        initialSection: WiltedMacEpisodeNotesSection = .notes,
        @ViewBuilder actions: @escaping () -> Actions
    ) {
        self.init(
            info: WiltedMacEpisodeInfo(episode: episode), prefix: prefix, source: source,
            initialSection: initialSection, actions: actions)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.medium) {
            Text(info.title)
                .wiltedFont(.title)
                .foregroundStyle(WiltedTheme.color(.primaryText, scheme: colorScheme))
                .fixedSize(horizontal: false, vertical: true)
            WiltedMacEpisodeMetadata(
                presentation: info.presentation, identifier: "\(prefix)-notes-metadata-\(info.id)")
            if source != nil {
                Picker("Show notes or transcript", selection: $section) {
                    ForEach(WiltedMacEpisodeNotesSection.allCases) { section in
                        Text(section.rawValue).tag(section)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel("Show notes or transcript")
                .accessibilityIdentifier("\(prefix)-notes-tabs-\(info.id)")
            }
            Divider()
            ScrollView {
                if section == .transcript, let source {
                    WiltedMacEpisodeTranscriptSection(
                        id: info.id, prefix: prefix, load: transcriptLoad, retry: retryTranscript
                    )
                    .task(id: transcriptAttempt) {
                        guard transcriptLoad == nil else { return }
                        transcriptLoad = await source.loadTranscript()
                    }
                } else if let notes = Self.linkedNotes(in: info.notes) {
                    Text(notes)
                        .wiltedFont(.body)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("\(prefix)-notes-text-\(info.id)")
                } else {
                    Text("This episode's feed did not include show notes.")
                        .wiltedFont(.body)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .accessibilityIdentifier("\(prefix)-notes-unavailable-\(info.id)")
                }
                if let passages = info.preparationStamp?.passagesLeftIn, !passages.isEmpty {
                    VStack(alignment: .leading, spacing: WiltedTheme.Spacing.xSmall) {
                        Text("Passages left in (original audio)")
                            .wiltedFont(.utility)
                        Text(verbatim: passages.joined(separator: "\n"))
                            .wiltedFont(.caption)
                            .textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, WiltedTheme.Spacing.small)
                    .accessibilityIdentifier("\(prefix)-passages-left-in-\(info.id)")
                }
            }
            .frame(maxHeight: .infinity)
            if let stampText = info.preparationStamp?.displayText {
                Text(stampText)
                    .wiltedFont(.caption)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("\(prefix)-notes-stamp-\(info.id)")
            }
            actions()
        }
        .padding(WiltedTheme.Spacing.large)
        .frame(width: 420, height: 360)
        .background(WiltedTheme.color(.card, scheme: colorScheme))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("\(prefix)-notes-popover-\(info.id)")
    }

    private func retryTranscript() {
        transcriptLoad = nil
        transcriptAttempt += 1
    }
}

struct WiltedMacLarderEpisodeNotesTitle: View {
    let episode: WiltedMacEpisode
    @State private var isPresented = false

    var body: some View {
        WiltedMacEpisodeNotesTitle(episode: episode, prefix: "wilted-larder", isPresented: $isPresented, titleLineLimit: 2) {
            WiltedMacEpisodeNotes(episode: episode, prefix: "wilted-larder") { EmptyView() }
        }
    }
}

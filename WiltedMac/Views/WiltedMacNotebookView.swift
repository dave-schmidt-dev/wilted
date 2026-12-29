import AppKit
import SwiftUI
import WiltedLibrary

struct WiltedMacNotebookView: View {
    @Bindable private var model: WiltedMacModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var entries: [LibraryNotebookEntry] = []
    private let owner: Int
    private let focusedClip: LibraryNotebookEntry?
    @State private var audioAvailable: [String: Bool] = [:]
    @State private var deletedEntry: LibraryNotebookEntry?
    @State private var status: String?
    @State private var isBusy = false

    init(model: WiltedMacModel, focusedClip: LibraryNotebookEntry? = nil) {
        _model = Bindable(model)
        self.focusedClip = focusedClip
        owner = model.queueUI.ownerGeneration
    }

    private var canCapture: Bool {
        model.offersQueueClip
    }

    private var savedStories: [LibraryHeadlineStory] {
        focusedClip == nil ? model.headlineCatalogState.projection?.saved ?? [] : []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.medium) {
            if focusedClip != nil {
                Text(focusedClip?.isDeleted == true ? "Deleted clip" : "Saved clip").wiltedFont(.title)
            } else {
                HStack(alignment: .firstTextBaseline) {
                Text("Notebook")
                    .font(.system(size: WiltedTheme.scaled(NSFont.preferredFont(forTextStyle: .title1).pointSize, scale: model.textScale), weight: .semibold))
                Spacer()
                Button {
                    Task { await capture() }
                } label: {
                    Label("Clip last 30 seconds", systemImage: "bookmark")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canCapture || isBusy)
                .accessibilityIdentifier("wilted-notebook-capture-clip")
                }
            }

            if let status {
                Text(status)
                    .wiltedFont(.caption)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                    .accessibilityIdentifier("wilted-notebook-status")
            }
            if focusedClip == nil, model.headlineCatalogState.projectionMessage != nil {
                Text("Saved stories could not be loaded. Try again later.")
                    .wiltedFont(.caption)
                    .foregroundStyle(WiltedTheme.color(.degraded, scheme: colorScheme))
                    .accessibilityIdentifier("wilted-notebook-headline-availability")
            }
            if model.playbackError == "Original audio unavailable." {
                Text("Original audio unavailable.")
                    .wiltedFont(.caption)
                    .foregroundStyle(WiltedTheme.color(.degraded, scheme: colorScheme))
                    .accessibilityIdentifier("wilted-notebook-audio-unavailable")
            }
            if let deletedEntry = focusedClip.flatMap({ $0.isDeleted ? $0 : nil }) ?? deletedEntry {
                HStack(spacing: WiltedTheme.Spacing.small) {
                    Text("Clip deleted.")
                    Button("Undo") { Task { await undoDelete(deletedEntry) } }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("wilted-notebook-undo-delete")
                }
                .wiltedFont(.caption)
            }

            if focusedClip == nil && entries.isEmpty && savedStories.isEmpty && model.headlineCatalogState.projectionMessage == nil {
                ContentUnavailableView {
                    Label("Notebook is empty", systemImage: "book.closed")
                } description: {
                    Text(canCapture ? "Save a moment from the episode you’re listening to, or save a headline." : "Save a podcast moment or headline to keep it here.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: WiltedTheme.Spacing.medium) {
                        if !savedStories.isEmpty {
                            sectionTitle("Saved stories")
                            ForEach(savedStories) { story in
                                WiltedMacPlayerHeadlineCard(
                                    model: model, story: story, isSpeakingHeadline: false,
                                    stopReading: {})
                            }
                        }
                        let savedEntries = (focusedClip.map { [$0] } ?? entries).filter { !$0.isDeleted }
                        if focusedClip == nil && !savedEntries.isEmpty {
                            sectionTitle("Saved moments")
                        }
                        ForEach(savedEntries) { entry in
                            clipCard(entry)
                        }
                    }
                    .padding(.vertical, WiltedTheme.Spacing.small)
                }
                .accessibilityIdentifier("wilted-notebook-entries")
            }
        }
        .padding(focusedClip == nil ? WiltedTheme.Spacing.large : 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(WiltedTheme.color(.page, scheme: colorScheme))
        // The destination stays mounted behind the reader. On return it
        // needs the reader’s committed values, including a replacement Undo ID.
        .task(id: model.navigationState.reader?.clipID) {
            guard focusedClip == nil, model.navigationState.reader?.clipID == nil else { return }
            model.headlineCatalogState.refresh()
            await reload()
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .wiltedFont(.body)
            .fontWeight(.semibold)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Internal rather than private so the reading-font rendering regressions
    /// can draw one real saved-moment card without opening the owner's store.
    func clipCard(_ entry: LibraryNotebookEntry) -> some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.sourceTitle)
                        .wiltedFont(.body)
                        .fontWeight(.semibold)
                    Text([entry.sourceName, timeRange(entry)].compactMap { $0 }.joined(separator: " · "))
                        .wiltedFont(.caption)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                }
                Spacer()
                Link(destination: entry.sourceURL) {
                    Image(systemName: "arrow.up.right.square")
                }
                .help("Open source")
                .accessibilityLabel("Open source for \(entry.sourceTitle)")
            }

            if let excerpt = entry.textExcerpt, !excerpt.isEmpty {
                Text(excerpt)
                    .wiltedReadingFont()
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("wilted-notebook-excerpt-\(entry.id.rawValue)")
            } else {
                Text("Transcript excerpt unavailable for this revision.")
                    .wiltedFont(.caption)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
            }

            let key = entry.id.rawValue
            let newer = model.queueUI.noteDrafts[key].flatMap { $0.base == entry ? nil : entry }
            if let newer {
                Text("Newer note").wiltedFont(.utility)
                Text(newer.note ?? "No note").wiltedReadingFont().textSelection(.enabled)
                Text("Your draft").wiltedFont(.utility)
            }
            TextField("Add a note", text: draft(for: entry), axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .wiltedReadingFont()
                .lineLimit(2...5)
                .accessibilityIdentifier("wilted-notebook-note-\(entry.id.rawValue)")

            if audioAvailable[key] == false {
                Text("Original audio unavailable.").wiltedFont(.utility)
            }
            WiltedMacFlowLayout {
                Button {
                    model.playNotebookClip(entry)
                } label: {
                    Label("Play clip", systemImage: "play.fill")
                }
                .buttonStyle(.bordered)
                .disabled(audioAvailable[key] != true)
                .accessibilityIdentifier("wilted-notebook-play-\(entry.id.rawValue)")
                Button(newer == nil ? "Save note" : "Reapply") { Task { await saveNote(for: newer ?? entry) } }
                    .buttonStyle(.borderless)
                    .disabled(isBusy)
                    .accessibilityIdentifier("wilted-notebook-save-note-\(entry.id.rawValue)")
                Button(role: .destructive) {
                    Task { await delete(entry) }
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                .buttonStyle(.borderless)
                .disabled(isBusy)
                .accessibilityIdentifier("wilted-notebook-delete-\(entry.id.rawValue)")
            }
        }
        .task(id: entry.id) {
            let available = await model.clipAudioAvailable(entry)
            if !Task.isCancelled { audioAvailable[entry.id.rawValue] = available }
        }
        .padding(WiltedTheme.Spacing.medium)
        .background(WiltedTheme.color(.card, scheme: colorScheme), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .stroke(WiltedTheme.color(.steel, scheme: colorScheme), lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private func draft(for entry: LibraryNotebookEntry) -> Binding<String> {
        Binding(
            get: { model.queueUI.noteDrafts[entry.id.rawValue]?.text ?? entry.note ?? "" },
            set: { value in
                guard owner == model.queueUI.ownerGeneration else { return }
                let id = entry.id.rawValue
                let base = model.queueUI.noteDrafts[id]?.base ?? entry
                model.queueUI.noteDrafts[id] = .init(base: base, text: value)
            }
        )
    }

    private func timeRange(_ entry: LibraryNotebookEntry) -> String? {
        guard let start = entry.startSeconds, let end = entry.endSeconds else { return nil }
        return "\(Self.time(start))–\(Self.time(end))"
    }

    private static func time(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    @MainActor
    private func reload() async {
        do {
            entries = []
            let loaded = try await model.loadNotebookEntries()
            guard !Task.isCancelled, owner == model.queueUI.ownerGeneration else { return }
            entries = loaded
            if status == "Notebook is unavailable right now." { status = nil }
        } catch {
            status = "Notebook is unavailable right now."
        }
    }

    @MainActor
    private func capture() async {
        guard !isBusy, owner == model.queueUI.ownerGeneration else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            let entry = try await model.captureNotebookClip()
            entries.insert(entry, at: 0)
            status = "Clip saved."
        } catch let error as WiltedMacNotebookError {
            status = error.message
        } catch {
            status = "Clip could not be saved. Your episode is unchanged."
        }
    }

    @MainActor
    private func saveNote(for entry: LibraryNotebookEntry) async {
        guard !isBusy, owner == model.queueUI.ownerGeneration else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            let updated = try await model.saveNotebookDraft(entry)
            guard owner == model.queueUI.ownerGeneration,
                  focusedClip == nil || model.queueUI.readerClip == updated else { return }
            if let index = entries.firstIndex(of: entry) { entries[index] = updated }
            status = "Note saved."
        } catch let changed as WiltedChangedNote {
            guard owner == model.queueUI.ownerGeneration, changed.current.id == entry.id,
                  changed.current.sourceItemID == entry.sourceItemID,
                  changed.current.sourceRevision == entry.sourceRevision else { return }
            if focusedClip != nil {
                guard model.queueUI.readerClip == changed.current else { return }
            } else {
                guard let index = entries.firstIndex(of: entry) else { return }
                entries[index] = changed.current
            }
            if model.queueUI.noteDrafts[entry.id.rawValue] == nil {
                model.queueUI.noteDrafts[entry.id.rawValue] = .init(base: entry, text: entry.note ?? "")
            }
            status = "This note changed. Compare it before reapplying."
        } catch {
            status = "Note could not be saved. Your text is still here."
        }
    }

    @MainActor
    private func delete(_ entry: LibraryNotebookEntry) async {
        guard !isBusy, owner == model.queueUI.ownerGeneration else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            guard let tombstone = try await model.deleteNotebookEntry(entry), owner == model.queueUI.ownerGeneration else { return }
            model.queueUI.noteDrafts[entry.id.rawValue] = nil
            if focusedClip == nil { deletedEntry = tombstone }
            entries.removeAll { $0.id == entry.id }
            status = nil
        } catch {
            status = "Clip could not be deleted."
        }
    }

    @MainActor
    private func undoDelete(_ entry: LibraryNotebookEntry) async {
        guard !isBusy, owner == model.queueUI.ownerGeneration else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            if let restored = try await model.undoNotebookDelete(entry) {
                entries.insert(restored, at: 0)
                deletedEntry = nil
                status = "Clip restored."
            }
        } catch {
            status = "Clip could not be restored."
        }
    }
}

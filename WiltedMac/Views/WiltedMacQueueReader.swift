import SwiftUI
import WiltedLibrary

/// Only the task below the transport changes. A clip editor is bound to its
/// own notebook ID so an audio revision change never retargets a draft.
struct WiltedMacQueueReader: View {
    @Bindable var model: WiltedMacModel
    let section: WiltedMacPlayerSection
    let close: () -> Void
    @State private var readError = false
    @Environment(\.colorScheme) private var scheme

    private var follows: Binding<Bool> {
        Binding(get: { model.navigationState.reader?.follows ?? true },
                set: { model.navigationState.reader?.follows = $0 })
    }

    private var clipID: String? { model.navigationState.reader?.clipID }

    func toggleClipVisibility() {
        guard clipID != nil else { return }
        model.queueUI.expandedClip.toggle()
    }

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width >= WiltedMacShellLayout.sidePaneMinimumWidth(scale: model.textScale)
            VStack(spacing: WiltedTheme.Spacing.small) {
                HStack {
                    Button(action: close) {
                        Label("Return to \(model.selectedNavigation.title)", systemImage: "chevron.left")
                    }
                    .accessibilityIdentifier("wilted-player-collapse")
                    Spacer()
                    if section == .transcript, model.currentTranscript?.isSynchronized == true {
                        Button(follows.wrappedValue ? "Pause follow" : "Follow playback") {
                            follows.wrappedValue.toggle()
                        }
                    }
                    if !wide && clipID != nil {
                        Button(model.queueUI.expandedClip ? "Hide clip" : "Edit clip", action: toggleClipVisibility)
                            .accessibilityIdentifier("wilted-reader-toggle-clip")
                    }
                }
                HStack(alignment: .top, spacing: WiltedTheme.Spacing.large) {
                    VStack {
                        if section == .transcript {
                            WiltedMacTranscriptPanel(model: model, viewportHeight: nil, following: follows)
                        } else {
                            WiltedMacNotesPanel(model: model)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .accessibilityIdentifier(section.expandedAccessibilityIdentifier)
                    if wide && clipID != nil {
                        Divider()
                        editor.frame(width: WiltedMacLarderLayout.workWidth(proxy.size.width, scale: model.textScale))
                    }
                }
                if !wide && model.queueUI.expandedClip && clipID != nil {
                    Divider()
                    editor.frame(maxHeight: proxy.size.height * 0.42)
                }
            }
            .padding(WiltedTheme.Spacing.large)
        }
        .background(WiltedTheme.color(.page, scheme: scheme))
        .task(id: clipID) { await loadClip() }
        .onExitCommand(perform: close)
    }

    @ViewBuilder private var editor: some View {
        if let clip = model.queueUI.readerClip, clip.id.rawValue == clipID,
           clip.sourceItemID.rawValue == model.playerSubjectID {
            WiltedMacNotebookView(model: model, focusedClip: clip).id(clip.id)
        } else if readError {
            VStack {
                Text("Couldn’t open the saved clip.")
                Button("Try again") { Task { await loadClip() } }
            }
        } else { WiltedLoadingMotif(size: .compact, label: "Opening saved clip") }
    }

    private func loadClip() async {
        readError = false
        model.queueUI.expandedClip = true
        guard let id = clipID else { return }
        if let current = model.queueUI.readerClip, current.id.rawValue == id,
           current.sourceItemID.rawValue == model.playerSubjectID { return }
        let owner = model.queueUI.ownerGeneration
        let values = try? await model.loadNotebookEntries()
        guard !Task.isCancelled, owner == model.queueUI.ownerGeneration, id == clipID,
              model.queueUI.readerClip?.id.rawValue != id else { return }
        model.queueUI.readerClip = values?.first { $0.id.rawValue == id && $0.sourceItemID.rawValue == model.playerSubjectID }
        readError = model.queueUI.readerClip == nil
    }
}

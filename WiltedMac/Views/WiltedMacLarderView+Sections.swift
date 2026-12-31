import WiltedLibrary
import AppKit
import SwiftUI
import WiltedDomain

extension WiltedMacLarderView {
    func filterBar(_ snapshot: WiltedMacQueuePresentation, colorScheme: ColorScheme) -> some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.xSmall) {
            WiltedMacFlowLayout {
                ForEach(WiltedMacLarderGroup.allCases) { group in
                    filterChip(group, label: group.displayName, count: snapshot.count(for: group), colorScheme: colorScheme)
                }
            }
            // A bulk action that covered rows the reader cannot see would be
            // the same defect as Skip deleting media: the control says what it
            // will do, and while a search is on it says it will not run.
            if model.isSearchingLarder {
                Text("Search active — bulk actions are off until you clear it.")
                    .wiltedFont(.utility)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                    .accessibilityIdentifier("wilted-larder-search-suppresses-bulk")
            }
        }
        .controlSize(.small)
    }

    func workBatchActions(colorScheme: ColorScheme) -> some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
            bulkAction(
                "Download all new (\(model.larderDownloadableEpisodes.count))",
                identifier: "wilted-larder-download-all",
                actionable: model.larderDownloadableEpisodes,
                inFlight: model.larderDownloadsInFlight,
                batch: model.queueUI.downloadBatch, colorScheme: colorScheme
            ) {
                model.queueUI.downloadBatch.formUnion(model.larderDownloadableEpisodes.map(\.id))
                model.downloadAllAvailableLarderEpisodes()
            }
            bulkAction(
                "Prepare all now (\(model.larderPreparableEpisodes.count))",
                identifier: "wilted-larder-prepare-all",
                actionable: model.larderPreparableEpisodes,
                inFlight: model.larderPreparationsInFlight,
                batch: model.queueUI.prepareBatch, colorScheme: colorScheme
            ) {
                model.queueUI.prepareBatch.formUnion(model.larderPreparableEpisodes.map(\.id))
                model.prepareAllDownloadedLarderEpisodes()
            }
        }
        .buttonStyle(.bordered)
        .onChange(of: model.larderDownloadsInFlight.map(\.id), initial: true) { _, ids in
            model.queueUI.downloadBatch.formIntersection(ids)
        }
        .onChange(of: model.larderPreparationsInFlight.map(\.id), initial: true) { _, ids in
            model.queueUI.prepareBatch.formIntersection(ids)
        }
    }

    // W-INV-001: a bulk press moves the rows it counted into the in-flight set, so the
    // control shows progress until the last of them settles. While rows remain that
    // nothing has started (new arrivals, failed downloads), the button stays beside the
    // progress so they can still be started.
    @ViewBuilder private func bulkAction(
        _ title: String, identifier: String,
        actionable: [WiltedMacEpisode], inFlight: [WiltedMacEpisode],
        batch: Set<String>, colorScheme: ColorScheme, action: @escaping () -> Void
    ) -> some View {
        let remaining = batch.intersection(inFlight.map(\.id)).count
        if remaining > 0 {
            HStack(spacing: WiltedTheme.Spacing.xSmall) {
                WiltedLoadingMotif(size: .compact)
                Text("\(title.hasPrefix("Download") ? "Download" : "Preparation") batch · \(remaining) left")
                    .wiltedFont(.utility)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                    .fixedSize()
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("\(identifier)-progress")
        }
        if !actionable.isEmpty {
            Button(title, action: action)
                .disabled(model.isSearchingLarder)
                .accessibilityIdentifier(identifier)
        } else if inFlight.isEmpty {
            Button(title, action: action)
                .disabled(true)
                .accessibilityIdentifier(identifier)
        }
    }

    private func filterChip(_ group: WiltedMacLarderGroup, label: String, count: Int, colorScheme: ColorScheme) -> some View {
        let selected = (model.larderFilter ?? .playable) == group
        return Button {
            model.larderFilter = group == .playable ? nil : group
            model.navigationState.sideList = nil
            showingFilters = false
        } label: {
            HStack(spacing: WiltedTheme.Spacing.xSmall) {
                Text(label)
                Text("\(count)")
                    .accessibilityIdentifier("wilted-larder-\(group.rawValue.lowercased())-count")
            }
                .wiltedFont(.utility)
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(
                    selected
                        ? WiltedTheme.color(.primaryText, scheme: colorScheme)
                        : WiltedTheme.color(.secondaryText, scheme: colorScheme)
                )
                .padding(.horizontal, WiltedTheme.Spacing.small)
                .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .background(
            selected ? WiltedTheme.color(.wiltedLeaf, scheme: colorScheme).opacity(0.24) : Color.clear,
            in: Capsule()
        )
        .accessibilityIdentifier("wilted-larder-filter-\(group.rawValue.lowercased())")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    /// Actions belong to the displayed section, including its exact removal targets.
    @ViewBuilder func groupActions(_ group: WiltedMacLarderGroup, section: WiltedMacLarderSection) -> some View {
        switch group {
        case .playable:
            Button("Play the first") {
                if let first = model.larderEpisodes(in: .playable).first(where: { !model.isEpisodeFinished($0) }) {
                    model.playLarderEpisode(first)
                }
            }
            .disabled(model.larderEpisodes(in: .playable).allSatisfy { model.isEpisodeFinished($0) }
                      || model.isSearchingLarder)
            .accessibilityIdentifier("wilted-larder-play-first")
        case .downloaded, .available:
            EmptyView()
        }
        Button(section.clearLabel) {
            if section.requiresClearConfirmation {
                pendingGroupClear = section
            } else {
                model.clearLarderGroup(section)
            }
        }
        .disabled(model.isSearchingLarder || model.isClearingLarderGroup)
        .help(section.clearDetails)
        .accessibilityLabel("\(section.clearLabel) in \(group.displayName)")
        .accessibilityIdentifier(groupClearIdentifier(group))
    }

    /// Literal identifiers, not an interpolation: the release gate greps the
    /// view source for each one.
    private func groupClearIdentifier(_ group: WiltedMacLarderGroup) -> String {
        switch group {
        case .playable: "wilted-larder-clear-ready"
        case .downloaded: "wilted-larder-clear-downloaded"
        case .available: "wilted-larder-clear-available"
        }
    }

    func sectionHelp(_ section: WiltedMacLarderSection, detail: String) -> WiltedMacHelpContent {
        WiltedMacHelpContent(title: section.title, text: detail)
    }

    func queueRows(_ snapshot: WiltedMacQueuePresentation, scrollAnchor: Binding<String?>) -> some View {
        let sections = snapshot.primarySections(filter: model.larderFilter)
        let numbering = WiltedMacEpisodePresentationSections.visibleNumbering(sections)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if sections.isEmpty {
                    Text(model.isSearchingLarder
                         ? (model.isSearchingTranscripts ? "Still reading transcripts…" : "Nothing matches this search.")
                         : emptyLarderCopy)
                        .wiltedFont(.body)
                        .padding(WiltedTheme.Spacing.medium)
                        .accessibilityIdentifier("wilted-larder-empty")
                    if snapshot.workCount > 0, model.showsReady, paneMode == .bottom {
                        Text("Open Work to download or prepare an item.").wiltedFont(.utility)
                    }
                    if !model.showsReady { Button("Show Ready") { model.larderFilter = nil } }
                }
                ForEach(sections) { section in
                    if section.statusGroup == nil {
                        groupHeader(section, colorScheme: colorScheme)
                            .padding(.vertical, WiltedTheme.Spacing.small)
                    }
                    ForEach(Array(section.items.enumerated()), id: \.element.id) { index, item in
                        itemRow(item, index: index, section: section, numbering: numbering,
                                total: numbering.count, nextID: snapshot.nextID)
                            .padding(.horizontal, WiltedTheme.Spacing.medium)
                            .background(WiltedTheme.color(.card, scheme: colorScheme))
                            .overlay(alignment: .bottom) { Divider() }
                            .id("queue-row-\(item.id)")
                    }
                }
                if numbering.count > 0 { tailDropTarget }
            }
            .scrollTargetLayout()
            .wiltedMarksRowsTop()
        }
        .scrollPosition(id: scrollAnchor, anchor: .top)
        .overlay { LibraryWatermark(fitting: true, topInset: 0) }
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .onAppear {
            if let id = model.navigationState.queueFocus, numbering.positions[id] != nil { focusedRow = id }
        }
        .onChange(of: snapshot.readyIDs) { old, new in
            guard let id = focusedRow, let index = old.firstIndex(of: id), !new.contains(id) else { return }
            focusedRow = new.isEmpty ? nil : new[min(index, new.count - 1)]
        }
    }

    private var emptyWorkCopy: String {
        if model.isSearchingLarder { return "No work matches this search." }
        if model.larderKind != .all { return "No work matches this filter." }
        return "No jobs are running or waiting."
    }

    func workList(_ snapshot: WiltedMacQueuePresentation) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: WiltedTheme.Spacing.medium) {
                if !model.showsReady {
                    Button("Show Ready") { model.larderFilter = nil; model.navigationState.sideList = nil }
                }
                if snapshot.workCount == 0 {
                    Text(emptyWorkCopy)
                        .wiltedFont(.body)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("wilted-work-empty")
                }
                if !snapshot.failures.isEmpty {
                    Text("Needs attention · \(snapshot.failures.count)").wiltedFont(.title)
                    ForEach(snapshot.failures) { workItem($0) }
                }
                if !snapshot.active.isEmpty {
                    Text("Active work · \(snapshot.active.count)").wiltedFont(.title)
                    ForEach(snapshot.active) { workItem($0) }
                }
                // The compact Work popover is also a shortcut to each waiting group.
                if snapshot.workCount > 0 || paneMode == .bottom {
                    if snapshot.workCount > 0 { Text("Waiting").wiltedFont(.title) }
                    ForEach(snapshot.waiting) { section in
                        let group = section.statusGroup
                        Button {
                            model.larderFilter = group
                            model.navigationState.sideList = nil
                        } label: {
                            HStack {
                                Text(group == .downloaded ? "Needs preparation" : section.title)
                                Spacer()
                                Text("\(section.items.count)").monospacedDigit()
                                Image(systemName: "chevron.right")
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("wilted-work-\(section.id)")
                        Divider()
                    }
                }
                if snapshot.workCount > 0 {
                    workBatchActions(colorScheme: colorScheme)
                    if model.isSearchingLarder {
                        Text("Clear search for bulk actions.").wiltedFont(.utility)
                    }
                }
            }
            .padding(.vertical, WiltedTheme.Spacing.small)
        }
        .accessibilityIdentifier("wilted-work-list")
    }

    @ViewBuilder private func workItem(_ item: WiltedMacLibraryItem) -> some View {
        switch item {
        case .article(let article): WiltedMacArticleRow(model: model, article: article)
        case .episode(let episode), .audiobook(let episode):
            WiltedMacWorkRow(model: model, episode: episode, parent: self)
        }
    }

    /// One row of the grouped list: an article, or an episode or book with its queue position.
    @ViewBuilder private func itemRow(
        _ item: WiltedMacLibraryItem, index: Int, section: WiltedMacLarderSection,
        numbering: WiltedMacEpisodePresentationSections.VisibleNumbering, total: Int, nextID: String?
    ) -> some View {
        switch item {
        case .article(let article):
            WiltedMacArticleRow(model: model, article: article)
                .contextMenu {
                    WiltedMacAddToPlaylistMenu(model: model, entryID: article.id)
                    showSettingsAction(feedID: article.feedID)
                }
        case .episode(let episode), .audiobook(let episode):
            larderRow(
                episode,
                position: numbering.positions[episode.id, default: index + 1],
                count: total,
                showsGroupName: section.statusGroup == nil,
                nextLabel: nextID == episode.id ? (model.queueUI.readyStories.isEmpty ? "Plays next" : "Next podcast") : nil
            )
            .focusable()
            .focused($focusedRow, equals: episode.id)
            .onKeyPress(keys: [.upArrow, .downArrow]) { key in
                guard key.modifiers.contains(.option) else { return .ignored }
                model.moveVisibleQueueRow(episode.id, by: key.key == .upArrow ? -1 : 1)
                return .handled
            }
        }
    }

    private var emptyLarderPolicyCopy: String {
        switch model.automationSettings.downloadPolicy {
        case .manual:
            "Nothing is in Larder. Keep an episode from Feeds, then download it."
        case .newestOnePerEnabledFeed, .newestThreePerEnabledFeed, .allNewlyAdmittedUpToTwenty:
            "Nothing is in Larder. Kept episodes download according to the automatic download setting."
        }
    }

    private var emptyLarderCopy: String {
        if model.larderKind != .all && model.showsReady { return "Nothing of this kind is in Larder." }
        if model.larderFilter == .downloaded { return emptyDownloadedCopy }
        return model.larderWaitingEpisodes.isEmpty ? emptyLarderPolicyCopy : Self.emptyGroupCopy
    }

    /// The line a group with no rows shows, in the whole-list empty state and under an empty
    /// Status section heading alike.
    private static let emptyGroupCopy = "No episode is in this group right now."

    private var emptyDownloadedCopy: String {
        model.automationSettings.downloadEverythingOnLarder
            ? "Downloaded audio is empty. Kept episodes download automatically in Larder."
            : "Downloaded audio is empty. Keep an episode, then download it here."
    }

    /// Status keeps its established automation identifiers; the two new
    /// presentation modes use section identities that cannot collide with it.
    private func larderSectionIdentifier(_ section: WiltedMacLarderSection) -> String {
        if let group = section.statusGroup {
            return "wilted-larder-group-\(group.rawValue.lowercased())"
        }
        return "wilted-larder-section-\(section.id)"
    }

    /// The shipping group header, also rendered directly to prove complete labels at real widths.
    /// A section with no rows keeps its heading and help but offers no group actions.
    func groupHeader(_ section: WiltedMacLarderSection, colorScheme: ColorScheme) -> some View {
        let actionGroup = section.items.isEmpty ? nil : section.statusGroup
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) {
                sectionHeading(section, colorScheme: colorScheme)
                if let group = actionGroup {
                    groupActions(group, section: section).buttonStyle(.bordered).controlSize(.small)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
                sectionHeading(section, colorScheme: colorScheme)
                if let group = actionGroup {
                    WiltedMacFlowLayout { groupActions(group, section: section) }
                        .buttonStyle(.bordered).controlSize(.small)
                }
            }
        }
    }

    private func sectionHeading(_ section: WiltedMacLarderSection, colorScheme: ColorScheme) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(section.title)
                .wiltedFont(.title)
                .foregroundStyle(WiltedTheme.color(.primaryText, scheme: colorScheme))
            // Status counts belong to the filter chips; active totals are the progress facts above.
            if section.statusGroup == nil && section.id != "active-work" {
                Text("\(section.items.count)")
                    .wiltedFont(.utility)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                    .accessibilityIdentifier(larderSectionCountIdentifier(section))
            }
            Spacer()
            if let detail = section.detail {
                WiltedMacHelpButton(content: sectionHelp(section, detail: detail),
                    identifier: "wilted-larder-section-help-\(section.id)")
            }
        }
    }

    private func larderSectionCountIdentifier(_ section: WiltedMacLarderSection) -> String {
        if let group = section.statusGroup {
            return "wilted-larder-\(group.rawValue.lowercased())-count"
        }
        return "wilted-larder-section-\(section.id)-count"
    }

    /// The strip below the last row is a real destination: a drop here appends
    /// the dragged entry. A payload that is not one of the Larder's episodes is
    /// refused and the order left alone.
    private var tailDropTarget: some View {
        VStack(spacing: 2) {
            Rectangle()
                .fill(WiltedTheme.color(.wiltedLeaf, scheme: colorScheme))
                .frame(height: 2)
                .opacity(dropTargetID == Self.tailDropTargetID ? 1 : 0)
                .accessibilityHidden(true)
            HStack(spacing: WiltedTheme.Spacing.small) {
                Image(systemName: "arrow.down.to.line")
                    .accessibilityHidden(true)
                Text("Drop here to move to the end")
            }
        }
        .wiltedFont(.utility)
        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
        .frame(maxWidth: .infinity, minHeight: 28)
        .contentShape(Rectangle())
        .dropDestination(for: String.self) { draggedIDs, _ in
            model.dropVisibleQueueRows(draggedIDs, before: nil)
        } isTargeted: { targeted in
            dropTargetID = targeted ? Self.tailDropTargetID : nil
        }
        .accessibilityIdentifier("wilted-larder-drop-tail")
    }

    private static let tailDropTargetID = "__larder_tail__"
}

/// Presentation-only row grouping for the Larder. It never changes the
/// durable queue, the model's sort fallback, or lifecycle eligibility.
///
/// Rows are podcast episodes, audiobooks and articles. The fixed status order is Ready, Active
/// work, Downloaded, Not downloaded; the sort applies within each group. The section rules live
/// in `WiltedMacLarderSectionPresentation.swift`.
enum WiltedMacEpisodePresentationSections {
    struct VisibleNumbering {
        let positions: [String: Int]
        let count: Int
    }
}

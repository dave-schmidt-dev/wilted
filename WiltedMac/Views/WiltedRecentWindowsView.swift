import Foundation
import Observation
import SwiftUI

/// One episode inside a recent Off-peak window, as the Preparing disclosure
/// shows it: the outcome, the time it ran, and the typed failure reason the
/// window ledger kept.
struct WiltedRecentWindowEpisodeRow: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let outcomeLabel: String
    let timeLabel: String?
    /// Where the episode transcribed ("Local" or "Cloud"), nil if it never started.
    let locationLabel: String?
    let failureReason: String?
    let isFailure: Bool
}

/// One recent Off-peak opening as Preparing shows it. The ledger record is
/// durable but terse; this is the reader-facing shape the list draws.
struct WiltedRecentWindowRow: Identifiable, Equatable, Sendable {
    let id: String
    let opening: Date
    let dateLabel: String
    let modeLabel: String
    let outcomeSummary: String
    let durationTitle: String?
    let isInProgress: Bool
    let costTitle: String?
    let episodes: [WiltedRecentWindowEpisodeRow]

    /// What the row says while the window is still open. A closed record
    /// always carries a close time, so this is never empty.
    var statusTitle: String { isInProgress ? "In progress" : (durationTitle ?? "") }

    /// The row's second line: the counts, then the duration (or In progress),
    /// then the cloud cost when any episode recorded one.
    var detailTitle: String {
        [outcomeSummary, statusTitle, costTitle]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    /// One sentence for VoiceOver, without the visual line breaks.
    var spokenSummary: String {
        [dateLabel, modeLabel, detailTitle]
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }
}

/// Reads the durable window records into the rows the Preparing page shows.
enum WiltedRecentWindowsPresentation {
    /// The list shows the last seven openings, newest first.
    static let maximumRows = 7

    static func rows(from records: [WiltedWindowRecord]) -> [WiltedRecentWindowRow] {
        var newest: [WiltedWindowRecord] = []
        for record in records.sorted(by: { $0.opening > $1.opening }) {
            // One opening is one row, whatever the caller handed over; the
            // ledger already keeps one record per opening.
            guard !newest.contains(where: { sameOpening($0.opening, record.opening) }) else { continue }
            newest.append(record)
            if newest.count == maximumRows { break }
        }
        return newest.map(row)
    }

    /// The reader-facing shape of one stored opening.
    static func row(_ record: WiltedWindowRecord) -> WiltedRecentWindowRow {
        let id = String(record.opening.timeIntervalSinceReferenceDate)
        return WiltedRecentWindowRow(
            id: id,
            opening: record.opening,
            dateLabel: record.opening.formatted(date: .abbreviated, time: .shortened),
            modeLabel: modeLabel(record.displayMode),
            outcomeSummary: outcomeSummary(for: record.episodes),
            durationTitle: record.closedAt.map { durationTitle(from: record.opening, to: $0) },
            isInProgress: record.closedAt == nil,
            costTitle: costTitle(for: record.episodes),
            episodes: record.episodes.map { episode($0, inWindow: id) }
        )
    }

    /// The window's display mode in plain words. Mixed is display-only (W-INV-054).
    static func modeLabel(_ mode: WiltedWindowRecord.DisplayMode) -> String {
        switch mode {
        case .local: "Local"
        case .cloud: "Cloud"
        case .mixed: "Mixed"
        }
    }

    /// "4 prepared · 1 failed", plus the quieter outcomes when they happened.
    static func outcomeSummary(for episodes: [WiltedWindowRecord.Episode]) -> String {
        guard !episodes.isEmpty else { return "No episodes" }
        var parts = [
            "\(episodes.filter { $0.outcome == .prepared }.count) prepared",
            "\(episodes.filter { $0.outcome == .failed }.count) failed"
        ]
        let skipped = episodes.filter { $0.outcome == .skipped }.count
        if skipped > 0 { parts.append("\(skipped) skipped") }
        let abandoned = episodes.filter { $0.outcome == .abandoned }.count
        if abandoned > 0 { parts.append("\(abandoned) abandoned") }
        return parts.joined(separator: " · ")
    }

    /// The settled cloud cost of the window, when any episode recorded one.
    static func costTitle(for episodes: [WiltedWindowRecord.Episode]) -> String? {
        let amounts = episodes.compactMap { $0.estimatedUSD }
        guard !amounts.isEmpty else { return nil }
        return String(format: "$%.2f", amounts.reduce(0, +))
    }

    private static func episode(
        _ episode: WiltedWindowRecord.Episode, inWindow windowID: String
    ) -> WiltedRecentWindowEpisodeRow {
        WiltedRecentWindowEpisodeRow(
            id: "\(windowID)-\(episode.itemID)",
            title: episode.title.isEmpty ? "Untitled episode" : episode.title,
            outcomeLabel: outcomeLabel(episode.outcome),
            timeLabel: (episode.startedAt ?? episode.finishedAt)?
                .formatted(date: .omitted, time: .shortened),
            locationLabel: episode.location.map { $0 == .cloud ? "Cloud" : "Local" },
            failureReason: episode.failureReason.map(reasonLabel),
            isFailure: episode.outcome == .failed
        )
    }

    /// Plain words for the typed reason codes the window record keeps.
    /// An unknown code is shown as recorded so nothing is hidden.
    static func reasonLabel(_ code: String) -> String {
        switch code {
        case "cancelled": "Stopped before it finished"
        case "changed-owner": "Taken over by another Wilted process"
        case "closing": "Wilted was quitting"
        case "deferred": "Waiting for the next window"
        case "held": "Held in the queue"
        case "not-admitted": "Not accepted for this window"
        case "not-current": "Episode changed before it ran"
        case "not-dispatched": "Never started"
        case "not-started": "Window ended before it started"
        case "outside-window": "Window had already closed"
        case "released": "Released to run later"
        case "request-not-saved": "Could not save the preparation request"
        case "startup-waiting": "Waiting for Wilted to finish starting"
        case "superseded": "Replaced by a newer request"
        case "ticket-unavailable": "Preparation request was missing"
        case "waiting-for-retry": "Will retry later"
        case "workerTimedOut": "Worker timed out"
        case "withdrawn": "Removed from the queue"
        case "yielded": "Paused while Wilted was open"
        default: code
        }
    }

    static func outcomeLabel(_ outcome: WiltedWindowRecord.Outcome) -> String {
        switch outcome {
        case .prepared: "Prepared"
        case .failed: "Failed"
        case .skipped: "Skipped"
        case .abandoned: "Abandoned"
        }
    }

    /// The same plain duration words the Recent activity history uses, so the
    /// two lists on one page read alike.
    static func durationTitle(from start: Date, to end: Date) -> String {
        let seconds = max(0, Int(end.timeIntervalSince(start).rounded()))
        if seconds < 60 { return "under a minute" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes) min" }
        let hours = minutes / 60
        let remainder = minutes % 60
        return remainder == 0 ? "\(hours) hr" : "\(hours) hr \(remainder) min"
    }

    private static func sameOpening(_ first: Date, _ second: Date) -> Bool {
        abs(first.timeIntervalSince(second)) < 0.001
    }
}

/// Loads the window ledger for the Preparing page without blocking the main
/// thread, mapping every read failure to plain recovery copy. The saved
/// records are never changed by this reader.
@MainActor
@Observable
final class WiltedRecentWindowsController {
    private let ledger: WiltedWindowLedger?
    private(set) var rows: [WiltedRecentWindowRow] = []
    private(set) var isUnavailable = false
    private(set) var unavailableMessage: String?
    private(set) var isLoading = false

    init(directory: URL) {
        ledger = WiltedWindowLedger(directory: directory)
    }

    /// Preview and test seam: present the supplied records without reading
    /// storage.
    init(records: [WiltedWindowRecord]) {
        ledger = nil
        rows = WiltedRecentWindowsPresentation.rows(from: records)
    }

    func refresh() async {
        guard let ledger, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let records = try await ledger.perform { try $0.load() }
            rows = WiltedRecentWindowsPresentation.rows(from: records)
            isUnavailable = false
            unavailableMessage = nil
        } catch WiltedLockedFileError.lockUnavailable {
            rows = []
            isUnavailable = true
            unavailableMessage = "Another Wilted task is updating recent windows. Try again in a moment."
        } catch is CancellationError {
            return
        } catch {
            rows = []
            isUnavailable = true
            unavailableMessage = "Recent windows could not be read. Your saved records were left untouched."
        }
    }
}

/// The Recent windows list in Settings → Listening → Preparing: the last
/// seven Off-peak openings, newest first, with each episode behind a
/// disclosure.
@MainActor
struct WiltedRecentWindowsView: View {
    @State private var controller: WiltedRecentWindowsController
    /// Expansion state for the window disclosures. Production keeps it here;
    /// a caller that supplies a binding (the pixel evidence capture) drives it.
    private let suppliedExpandedWindowIDs: Binding<Set<String>>?
    @State private var expandedWindowIDs: Set<String> = []
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme

    init(model: WiltedMacModel, expandedWindowIDs: Binding<Set<String>>? = nil) {
        self.init(
            controller: WiltedRecentWindowsController(
                directory: model.libraryURL.deletingLastPathComponent()
            ),
            expandedWindowIDs: expandedWindowIDs
        )
    }

    init(
        controller: WiltedRecentWindowsController,
        expandedWindowIDs: Binding<Set<String>>? = nil
    ) {
        _controller = State(initialValue: controller)
        suppliedExpandedWindowIDs = expandedWindowIDs
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
            HStack {
                Text("Recent windows")
                    .wiltedFont(.utility)
                    .fontWeight(.semibold)
                Spacer()
                Button("Refresh") {
                    Task { await controller.refresh() }
                }
                .buttonStyle(.link)
                .accessibilityLabel("Refresh recent windows")
                .accessibilityIdentifier("wilted-recent-windows-refresh")
            }

            if controller.isLoading && controller.rows.isEmpty {
                HStack(spacing: WiltedTheme.Spacing.xSmall) {
                    WiltedLoadingMotif(size: .compact)
                    Text("Reading recent windows…")
                        .wiltedFont(.utility)
                }
                .accessibilityIdentifier("wilted-recent-windows-loading")
            } else if controller.isUnavailable {
                Text(controller.unavailableMessage ?? "Recent windows could not be read.")
                    .wiltedFont(.utility)
                    .foregroundStyle(WiltedTheme.color(.error, scheme: colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("wilted-recent-windows-error")
            } else if controller.rows.isEmpty {
                Text("No Off-peak windows yet.")
                    .wiltedFont(.utility)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("wilted-recent-windows-empty")
            } else {
                VStack(alignment: .leading, spacing: WiltedTheme.Spacing.xSmall) {
                    ForEach(controller.rows) { row in
                        WiltedRecentWindowRowView(row: row, isExpanded: expansion(of: row))
                    }
                }
                .accessibilityIdentifier("wilted-recent-windows-rows")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-recent-windows")
        .task { await controller.refresh() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await controller.refresh() } }
        }
    }

    private func expansion(of row: WiltedRecentWindowRow) -> Binding<Bool> {
        if let suppliedExpandedWindowIDs {
            return Binding(
                get: { suppliedExpandedWindowIDs.wrappedValue.contains(row.id) },
                set: { isExpanded in
                    var ids = suppliedExpandedWindowIDs.wrappedValue
                    if isExpanded { ids.insert(row.id) } else { ids.remove(row.id) }
                    suppliedExpandedWindowIDs.wrappedValue = ids
                }
            )
        }
        return Binding(
            get: { expandedWindowIDs.contains(row.id) },
            set: { isExpanded in
                if isExpanded { expandedWindowIDs.insert(row.id) } else { expandedWindowIDs.remove(row.id) }
            }
        )
    }
}

/// One window row: the summary line, and each episode behind its disclosure.
private struct WiltedRecentWindowRowView: View {
    let row: WiltedRecentWindowRow
    @Binding var isExpanded: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: WiltedTheme.Spacing.xSmall) {
                if row.episodes.isEmpty {
                    Text("No episodes")
                        .wiltedFont(.caption)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(row.episodes) { episode in
                        episodeRow(episode)
                    }
                }
            }
            .padding(.top, WiltedTheme.Spacing.xSmall)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: WiltedTheme.Spacing.xSmall) {
                    Text(row.dateLabel)
                        .wiltedFont(.utility)
                        .fontWeight(.medium)
                        .lineLimit(1)
                    Spacer(minLength: WiltedTheme.Spacing.small)
                    Text(row.modeLabel)
                        .wiltedFont(.caption)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                }
                Text(row.detailTitle)
                    .wiltedFont(.caption)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(row.spokenSummary)
        .accessibilityIdentifier("wilted-recent-window-\(row.id)")
    }

    private func episodeRow(_ episode: WiltedRecentWindowEpisodeRow) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: WiltedTheme.Spacing.xSmall) {
                Text(episode.title)
                    .wiltedFont(.utility)
                    .lineLimit(1)
                Spacer(minLength: WiltedTheme.Spacing.small)
                if let timeLabel = episode.timeLabel {
                    Text(timeLabel)
                        .wiltedFont(.caption)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                }
            }
            HStack(spacing: 0) {
                Text(episode.outcomeLabel)
                    .wiltedFont(.caption)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                if let locationLabel = episode.locationLabel {
                    Text(" · \(locationLabel)")
                        .wiltedFont(.caption)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                }
                if let reason = episode.failureReason {
                    Text(" · \(reason)")
                        .wiltedFont(.caption)
                        .foregroundStyle(WiltedTheme.color(
                            episode.isFailure ? .error : .secondaryText, scheme: colorScheme
                        ))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(spokenEpisodeLabel(episode))
        .accessibilityIdentifier("wilted-recent-window-episode-\(episode.id)")
    }

    /// The reason names what went wrong, so the spoken form carries the
    /// outcome and the reason rather than only their shared line.
    private func spokenEpisodeLabel(_ episode: WiltedRecentWindowEpisodeRow) -> String {
        var parts = [episode.title, episode.outcomeLabel]
        if let timeLabel = episode.timeLabel { parts.append(timeLabel) }
        if let locationLabel = episode.locationLabel { parts.append(locationLabel) }
        if let reason = episode.failureReason { parts.append(reason) }
        return parts.joined(separator: ", ")
    }
}

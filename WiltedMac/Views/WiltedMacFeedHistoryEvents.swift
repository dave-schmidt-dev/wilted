import Foundation
import SwiftUI
import WiltedDomain
import WiltedLibrary
import WiltedProducer

/// One entry in a History row's event timeline: a store fact or a line read
/// back from the Mac's private playback journal, in chronological order.
/// Device, source and position are populated only by a fact that recorded them.
struct WiltedMacFeedHistoryEvent: Equatable, Identifiable {
    let id: String
    let date: Date
    let title: String
    let device: String?
    let source: PlaybackJournalSource?
    let positionSeconds: Double?

    /// The recorded qualifiers, omitting every field the source did not record.
    var detailLabel: String? {
        var parts: [String] = []
        if let device, !device.isEmpty { parts.append(device) }
        if let source { parts.append(source == .mac ? "Mac" : "Phone") }
        if let positionSeconds, positionSeconds.isFinite, positionSeconds >= 0 {
            parts.append("At \(WiltedMacEpisodePresentation.durationLabel(positionSeconds))")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

extension WiltedMacFeedHistoryRecord {
    /// A row whose ready-revision position has not reached the end, whether
    /// its History status reads Skipped or Played.
    var isUnfinished: Bool {
        guard let position = resumePositionSeconds, let duration = playableDurationSeconds,
              position.isFinite, duration.isFinite, duration > 0 else { return false }
        return position < duration
    }

    /// The exact position Play resumes from on the ready revision, paired
    /// with that revision's playable duration.
    var progressLabel: String? {
        guard let position = resumePositionSeconds, let duration = playableDurationSeconds,
              position.isFinite, position >= 0, duration.isFinite, duration > 0 else { return nil }
        let clamped = min(position, duration)
        return "Resume at \(WiltedMacEpisodePresentation.durationLabel(clamped)) of "
            + WiltedMacEpisodePresentation.durationLabel(duration)
    }
}

/// Builds one History row's timeline from store facts and private journal lines.
enum WiltedMacFeedHistoryEvents {
    @MainActor
    static func load(
        for record: WiltedMacFeedHistoryRecord, model: WiltedMacModel
    ) async -> [WiltedMacFeedHistoryEvent] {
        guard let id = try? ItemID(rawValue: record.id), let store = model.store else { return [] }
        guard let factsByID = try? await store.historyTimelineFacts(for: [id]),
              let facts = factsByID[id] else { return [] }
        let entries = model.playbackJournal?.entries(for: id, atOrAfter: facts.generationDate.date) ?? []
        return events(for: facts, journal: entries)
    }

    /// Merges store facts with journal entries, dropping everything before the
    /// episode's current generation date so a recreated row never inherits an
    /// earlier episode's history.
    static func events(
        for facts: LocalLibraryStore.HistoryTimelineFacts,
        journal: [WiltedMacPlaybackJournalEntry]
    ) -> [WiltedMacFeedHistoryEvent] {
        let generation = facts.generationDate.date
        var pending: [PendingEvent] = []
        func add(
            _ date: Date, _ title: String, device: String? = nil,
            source: PlaybackJournalSource? = nil, position: Double? = nil
        ) {
            guard date >= generation else { return }
            pending.append(PendingEvent(
                date: date, title: title, device: device, source: source,
                position: position, order: pending.count
            ))
        }
        if let retiredAt = facts.retiredAt {
            add(retiredAt.date, facts.removalKind == .dismissed ? "Dismissed from library" : "Removed from feed")
        }
        if let completedAt = facts.completedAt {
            add(completedAt.date, "Listening completed")
        }
        for receipt in facts.manualCompletionReceipts {
            add(receipt.date, "Manual finish recorded")
        }
        if let playback = facts.savedPlayback {
            add(
                playback.updatedAt.date, playback.completed ? "Playback completed" : "Playback saved",
                device: playback.deviceID, position: playback.positionSeconds
            )
        }
        for entry in journal {
            add(
                entry.timestamp, title(for: entry.record.event, cause: entry.record.cause),
                source: entry.record.source, position: entry.record.positionSeconds
            )
        }
        return pending.sorted {
            $0.date == $1.date ? $0.order < $1.order : $0.date < $1.date
        }.enumerated().map { index, item in
            WiltedMacFeedHistoryEvent(
                id: "\(index)-\(Int(item.date.timeIntervalSinceReferenceDate * 1_000))",
                date: item.date, title: item.title, device: item.device,
                source: item.source, positionSeconds: item.position
            )
        }
    }

    private static func title(for event: PlaybackJournalEvent, cause: PlaybackJournalCause?) -> String {
        switch event {
        case .start: return "Playback started"
        case .pause: return "Playback paused"
        case .finish:
            switch cause {
            case .explicit: return "Finished manually"
            case .naturalEnd: return "Reached the end"
            default: return "Finished"
            }
        case .remove: return "Removed"
        case .restore: return "Restored"
        case .routeLost: return "Audio route lost"
        case .interruptionBegan: return "Playback interrupted"
        case .interruptionEnded: return "Interruption ended"
        case .bulletinResume: return "Resumed after bulletin"
        case .pausePublished: return "Pause shared"
        case .pauseQueued: return "Pause queued"
        case .takeover: return "Continued on Mac"
        case .relinquish: return "Handed off"
        case .peerCheckpoint: return "Other device progress"
        }
    }

    private struct PendingEvent {
        let date: Date
        let title: String
        let device: String?
        let source: PlaybackJournalSource?
        let position: Double?
        let order: Int
    }
}

/// Draws the "Unfinished" label for a started row removed before it finished.
struct WiltedMacFeedHistoryUnfinishedLabel: View {
    let record: WiltedMacFeedHistoryRecord
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if record.isUnfinished {
            Text("Unfinished")
                .wiltedFont(.utility)
                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                .accessibilityIdentifier("wilted-feed-history-unfinished-\(record.id)")
        }
    }
}

/// Draws the exact resume position and ready revision duration for a row.
struct WiltedMacFeedHistoryProgressLabel: View {
    let record: WiltedMacFeedHistoryRecord
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let label = record.progressLabel {
            Text(label)
                .wiltedFont(.utility)
                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                .accessibilityIdentifier("wilted-feed-history-progress-\(record.id)")
        }
    }
}

/// Renders already-resolved timeline entries without inventing missing fields.
struct WiltedMacFeedHistoryEventsView: View {
    let record: WiltedMacFeedHistoryRecord
    let events: [WiltedMacFeedHistoryEvent]
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.xSmall) {
            if events.isEmpty {
                Text("No recorded events.")
                    .wiltedFont(.utility)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                    .accessibilityIdentifier("wilted-feed-history-events-empty-\(record.id)")
            } else {
                ForEach(Array(events.enumerated()), id: \.element.id) { index, event in
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(event.date.formatted(date: .abbreviated, time: .shortened)) · \(event.title)")
                            .wiltedFont(.utility)
                            .accessibilityIdentifier("wilted-feed-history-event-\(record.id)-\(index)")
                        if let detail = event.detailLabel {
                            Text(detail)
                                .wiltedFont(.utility)
                                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                                .accessibilityIdentifier("wilted-feed-history-event-detail-\(record.id)-\(index)")
                        }
                    }
                }
            }
        }
    }
}

/// Expands to show a row's merged store and journal timeline.
struct WiltedMacFeedHistoryEventsDisclosure: View {
    let record: WiltedMacFeedHistoryRecord
    let model: WiltedMacModel
    @State private var isExpanded = false
    @State private var events: [WiltedMacFeedHistoryEvent] = []
    @State private var hasLoaded = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            if hasLoaded {
                WiltedMacFeedHistoryEventsView(record: record, events: events)
            } else {
                Text("Loading events…")
                    .wiltedFont(.utility)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
            }
        } label: {
            Text("Events")
                .wiltedFont(.utility)
                .accessibilityIdentifier("wilted-feed-history-events-toggle-\(record.id)")
        }
        .task(id: isExpanded) {
            guard isExpanded, !hasLoaded else { return }
            events = await WiltedMacFeedHistoryEvents.load(for: record, model: model)
            hasLoaded = true
        }
    }
}

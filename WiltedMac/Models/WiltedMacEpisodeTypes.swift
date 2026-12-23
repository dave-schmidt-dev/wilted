import Foundation
import Observation
import AppKit
import os

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedProducer
#endif

#if WILTED_CLOUDKIT_LIVE
import CloudKit
#endif

enum WiltedMacEpisodeDownloadState: Equatable, Sendable {
    case notDownloaded
    case queued
    case downloading(received: Int64, expected: Int64?)
    case completed
    case failed
    case cancelled

    /// Whether the download has been admitted and has not yet settled.
    var isInFlight: Bool {
        switch self {
        case .notDownloaded, .completed, .failed, .cancelled:
            false
        case .queued, .downloading:
            true
        }
    }
}

/// What preparation has done to a downloaded episode, and what it is doing now.
///
/// Preparation is the difference between Wilted and a plain podcast client:
/// the advertisements come out and the transcript is synchronised with what is
/// left. It takes minutes, so the row says which stage it is in rather than
/// going quiet.
enum WiltedMacEpisodePreparationState: Equatable, Sendable {
    case notPrepared
    case preparing(stage: String)
    case prepared(summary: String)
    case failed(String)

    var isRunning: Bool { if case .preparing = self { true } else { false } }

    /// Whether preparation finished successfully. `.notPrepared`, `.preparing`,
    /// and `.failed` all mean the audio behind the row is not the finished
    /// cut, so none of them are safe to hand to continuous playback.
    var isPrepared: Bool { if case .prepared = self { true } else { false } }

    /// The full preparation status, including durable completion summaries.
    /// Surfaces that intentionally suppress completed details use a scoped
    /// presentation such as `larderLabel` instead.
    var label: String? {
        switch self {
        case .notPrepared: nil
        case .preparing(let stage): stage
        case .prepared(let summary): summary
        case .failed(let message): message
        }
    }

    /// The line the Larder row shows under the title.
    ///
    /// A completed summary appears only after the model has matched a successful
    /// terminal journal entry to the audio revision currently ready to play.
    var larderLabel: String? {
        switch self {
        case .notPrepared: nil
        case .preparing(let stage): stage
        case .prepared(let summary): summary
        case .failed(let message): message
        }
    }
}

/// The one primary lifecycle line shown by every episode row.
///
/// Download state owns the line until audio is safely present. This prevents a
/// stale preparation journal from making a queued, failed, or cancelled
/// download look ready to use.
struct WiltedMacEpisodeLifecyclePresentation: Equatable, Sendable {
    let label: String
    let isFailure: Bool

    /// The lifecycle is stable across screens; outcomes are supporting facts,
    /// not a different status for otherwise identical prepared episodes.
    var primaryLabel: String {
        label.components(separatedBy: " · ").first ?? label
    }

    var detailLabel: String? {
        let parts = label.components(separatedBy: " · ")
        guard parts.count > 1 else { return nil }
        return parts.dropFirst().joined(separator: " · ")
    }

    init(
        downloadState: WiltedMacEpisodeDownloadState,
        preparationState: WiltedMacEpisodePreparationState,
        isReadyMediaAvailable: Bool = true
    ) {
        if !downloadState.isInFlight, case let .preparing(stage) = preparationState,
           WiltedCloudPrepareStageText.allRowStages.contains(stage) {
            label = stage
            isFailure = false
            return
        }
        if !downloadState.isInFlight, downloadState != .completed,
           case let .failed(message) = preparationState {
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            label = trimmed.isEmpty ? "Preparation failed" : trimmed
            isFailure = true
            return
        }
        switch downloadState {
        case .notDownloaded:
            label = "Not downloaded"
            isFailure = false
        case .queued:
            label = "Download queued"
            isFailure = false
        case let .downloading(received, expected):
            if let expected, expected > 0 {
                let percent = min(100, max(0, Int((Double(received) / Double(expected)) * 100)))
                label = "Downloading \(percent)%"
            } else if received > 0 {
                label = "Downloading \(received) byte\(received == 1 ? "" : "s")"
            } else {
                label = "Downloading"
            }
            isFailure = false
        case .failed:
            label = "Download failed"
            isFailure = true
        case .cancelled:
            label = "Download cancelled"
            isFailure = false
        case .completed:
            switch preparationState {
            case .notPrepared:
                label = "Downloaded \u{00B7} Ready to prepare"
                isFailure = false
            case let .preparing(stage):
                if stage == WiltedMacModel.cloudLimitTakeoverStage {
                    label = stage
                } else {
                    label = Self.label(primary: "Preparing", detail: stage, removing: "Preparing")
                }
                isFailure = false
            case let .prepared(summary):
                if !isReadyMediaAvailable {
                    label = "Prepared \u{00B7} Local audio missing — Download again"
                    isFailure = true
                } else if summary == "Audio ready · Transcript unavailable" {
                    label = summary
                    isFailure = false
                } else {
                    label = Self.label(primary: "Prepared", detail: summary, removing: "Ready")
                    isFailure = false
                }
            case let .failed(message):
                label = Self.label(primary: "Preparation failed", detail: message, removing: "Preparation failed")
                isFailure = true
            }
        }
    }

    private static func label(primary: String, detail: String, removing prefix: String) -> String {
        var detail = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        if detail.hasPrefix(prefix) {
            detail.removeFirst(prefix.count)
            detail = String(detail.drop(while: { " .:\u{00B7}\u{2026}\t\n".contains($0) }))
        }
        return detail.isEmpty ? primary : "\(primary) \u{00B7} \(detail)"
    }
}

/// One row of the Feeds card: a podcast Wilted follows, and what following it
/// currently yields.
struct WiltedMacSubscription: Identifiable, Hashable, Sendable {
    /// The feed's `ItemID`, which is what the store keys a subscription on.
    let id: String
    let title: String
    let feedURL: URL
    let episodeCount: Int
    let subscribedAt: Date
    var enabled: Bool
    var publisherTitle: String? = nil
    var displayName: String? = nil
}

/// The inline editor's keyboard and save transitions, shared by the shipping row and tests.
struct WiltedMacFeedRenameDraft {
    private(set) var feedID: String?
    var text = ""
    private(set) var isSaving = false
    private(set) var error: String?

    mutating func begin(_ subscription: WiltedMacSubscription) {
        guard !isSaving else { return }
        feedID = subscription.id
        text = subscription.title
        error = nil
    }

    mutating func cancel() {
        guard !isSaving else { return }
        self = Self()
    }

    mutating func beginSaving() -> Bool {
        guard feedID != nil, !isSaving else { return false }
        isSaving = true
        error = nil
        return true
    }

    mutating func finish(error: String? = nil) {
        if let error {
            isSaving = false
            self.error = error
        } else { self = Self() }
    }
}

/// One durable removal shown on Podcast feeds until fresh feed evidence restores it.
struct WiltedMacDismissedEpisode: Identifiable, Hashable, Sendable {
    let id: String
    let feedID: String?
    let title: String
    let feedTitle: String?
    /// The feed's publication time, if the dismissed record is a real
    /// episode. A dismissal timestamp is not publication evidence.
    var publishedAt: Date? = nil
    /// The source enclosure duration. It remains available after dismissal
    /// because the source record survives even though its ready revision does
    /// not.
    var sourceDurationSeconds: TimeInterval? = nil
    let dismissedAt: Date
    let hasPreparationHistory: Bool

    var presentation: WiltedMacEpisodePresentation {
        WiltedMacEpisodePresentation(
            title: title,
            showTitle: feedTitle,
            publishedAt: publishedAt,
            sourceDurationSeconds: sourceDurationSeconds,
            playableDurationSeconds: nil
        )
    }
}

/// One chapter of an audiobook volume, positioned within that volume's single file.
struct WiltedMacChapter: Hashable, Sendable {
    let title: String
    let startSeconds: TimeInterval
}

/// What makes a Larder row an audiobook rather than a podcast episode: the author, the chapter
/// marks inside the one joined file, and which volume of the book this is.
struct WiltedMacAudiobookDetails: Hashable, Sendable {
    var author: String?
    var chapters: [WiltedMacChapter]
    var sourceFormat: String
    var volumeIndex: Int
    var volumeCount: Int

    /// The chapter playing at `position`: the last one that has started. Nil without chapter marks.
    func chapterIndex(at position: TimeInterval) -> Int? {
        guard !chapters.isEmpty else { return nil }
        return chapters.lastIndex { $0.startSeconds <= position + 0.001 } ?? 0
    }

    /// The second to seek to for the previous chapter. Past the first seconds of a chapter it
    /// restarts that chapter, as every player does; inside them it goes to the chapter before.
    func previousChapterStart(from position: TimeInterval) -> TimeInterval? {
        guard let index = chapterIndex(at: position) else { return nil }
        let start = chapters[index].startSeconds
        if position - start > Self.restartGrace { return start }
        if index > 0 { return chapters[index - 1].startSeconds }
        return position > start ? start : nil
    }

    func nextChapterStart(from position: TimeInterval) -> TimeInterval? {
        guard let index = chapterIndex(at: position), index + 1 < chapters.count else { return nil }
        return chapters[index + 1].startSeconds
    }

    static let restartGrace: TimeInterval = 3
}

struct WiltedMacEpisode: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    var feedTitle: String
    /// One line for the row: the notes' opening paragraph when the feed
    /// publishes notes, otherwise the author or the show.
    let summary: String
    /// The feed's show notes in full, for the Now Playing pane.
    var notes: String? = nil
    let artworkURL: URL?
    /// Existing sort and caller fallback. `publishedAt` is the factual
    /// display value and deliberately stays nil when a feed did not publish
    /// one; this date remains for stable ordering of older callers.
    let releasedAt: Date
    var publishedAt: Date? = nil
    /// The duration the feed published for its enclosure. It is independent
    /// of a prepared revision and remains stable through lifecycle changes.
    var sourceDurationSeconds: TimeInterval? = nil
    /// The ready revision duration, when a finished local cut is actually
    /// available. The presentation gate below prevents an unprepared or
    /// missing revision from being represented as playable.
    var playableDurationSeconds: TimeInterval? = nil
    let durationSeconds: TimeInterval?
    var playbackSeconds: TimeInterval
    /// Whether the durable record says this episode is finished.
    ///
    /// Separate from `playbackSeconds` reaching the duration, because the two
    /// answer different questions: audio can stop a few seconds short of the
    /// end and still be finished, and an episode marked finished by hand never
    /// reached the end at all.
    var isPlayed: Bool = false
    /// Transient UI handle to the durable batch receipt; never inferred from listening shape.
    var manualCompletionOperationID: UUID? = nil
    /// When the store says this episode left the Larder -- by retirement or
    /// by dismissal, `removalKind` says which. `nil` for an episode still on
    /// the shelf, or for one restored after either removal cleared it.
    var retiredAt: Date? = nil
    /// Which of the two removals took the episode off the shelf, or `nil` if
    /// it is still there. Retirement and dismissal both set `retiredAt`; this
    /// is what distinguishes "finished on its own" rows from "the user
    /// dismissed it" rows now that they share one timestamp.
    var removalKind: PodcastEpisodeRemovalKind? = nil
    var downloadState: WiltedMacEpisodeDownloadState
    var preparationState: WiltedMacEpisodePreparationState = .notPrepared
    /// The Wilted build and ad engine behind this row's audio, when the store
    /// snapshot proves them. Diagnostic only; nil when nothing was recorded.
    var preparationStamp: WiltedMacPreparationStamp? = nil
    /// Whether the ready revision's media file was found on disk the last
    /// time the library loaded. Filesystem-authoritative and deliberately
    /// undurable: no store column backs it, a snapshot just caches a `stat`.
    /// `false` for an episode with no ready revision at all, though that case
    /// never reaches the checks that gate on this flag since those already
    /// require `preparationState.isPrepared`.
    var isReadyMediaAvailable: Bool = true
    /// The feed this episode belongs to, as the store keys it. Optional
    /// because hand-built rows in tests and previews predate the field; the
    /// loaded library always sets it, which is what lets the Feeds card count
    /// the rows the Larder actually draws for one feed.
    var feedID: String? = nil
    /// The feed's canonical subscription URL, when the source record carries
    /// it. Hand-built rows may leave it absent.
    var feedURL: URL? = nil
    /// The episode's own web page from the feed's `<link>`, when it published one. Never the feed.
    var episodeLink: URL? = nil
    /// The feed's audio address, retained so the player can reject it as a page link.
    var enclosureURL: URL? = nil
    /// Title of the earlier episode this one looks like, when the feed refresh flagged it as a
    /// possible duplicate and the owner has not answered. Nil otherwise. It only keeps the
    /// episode out of automatic download and preparation; manual actions ignore it.
    var possibleDuplicateOf: String? = nil
    /// Set for an imported audiobook volume, which the Larder queue and the player carry as an
    /// episode-shaped row with no feed. Nil for every podcast episode.
    var audiobook: WiltedMacAudiobookDetails? = nil
    /// Prepared-clock chapters for a podcast episode. Audiobooks keep using
    /// their existing `audiobook` details and controls.
    var podcastChapters: [WiltedMacChapter] = []
    /// Transient cursor used when distinct publisher chapters collapse to
    /// one prepared time after an ad cut.
    var selectedPodcastChapterIndex: Int? = nil

    var isAudiobook: Bool { audiobook != nil }

    /// A morning report: carried as a one-volume audiobook row, so the queue, player and
    /// eligibility treat it like one; only labels and the published kind differ.
    var isReport: Bool { audiobook?.sourceFormat == "report" }

    /// Compatibility constructor for existing fixtures and previews. Their
    /// long-standing `releasedAt` and `durationSeconds` arguments were the
    /// only facts they carried, so preserve them as known fixture metadata.
    /// Store-backed loading must use the explicit-facts initializer below.
    init(
        id: String,
        title: String,
        feedTitle: String,
        summary: String,
        notes: String? = nil,
        artworkURL: URL?,
        releasedAt: Date,
        durationSeconds: TimeInterval?,
        playbackSeconds: TimeInterval,
        isPlayed: Bool = false,
        retiredAt: Date? = nil,
        removalKind: PodcastEpisodeRemovalKind? = nil,
        downloadState: WiltedMacEpisodeDownloadState,
        preparationState: WiltedMacEpisodePreparationState = .notPrepared,
        isReadyMediaAvailable: Bool = true,
        preparationStamp: WiltedMacPreparationStamp? = nil,
        feedID: String? = nil,
        feedURL: URL? = nil,
        episodeLink: URL? = nil,
        enclosureURL: URL? = nil
    ) {
        self.init(
            id: id, title: title, feedTitle: feedTitle, summary: summary, notes: notes,
            artworkURL: artworkURL, releasedAt: releasedAt, publishedAt: releasedAt,
            sourceDurationSeconds: durationSeconds, playableDurationSeconds: nil,
            durationSeconds: durationSeconds, playbackSeconds: playbackSeconds, isPlayed: isPlayed,
            retiredAt: retiredAt, removalKind: removalKind, downloadState: downloadState,
            preparationState: preparationState, isReadyMediaAvailable: isReadyMediaAvailable,
            preparationStamp: preparationStamp,
            feedID: feedID, feedURL: feedURL, episodeLink: episodeLink, enclosureURL: enclosureURL
        )
    }

    /// Store-backed constructor. `publishedAt` and `sourceDurationSeconds`
    /// deliberately have no fallback: nil is a fact the metadata view names
    /// as unknown, rather than an intake or download timestamp in disguise.
    init(
        id: String,
        title: String,
        feedTitle: String,
        summary: String,
        notes: String? = nil,
        artworkURL: URL?,
        releasedAt: Date,
        publishedAt: Date?,
        sourceDurationSeconds: TimeInterval?,
        playableDurationSeconds: TimeInterval? = nil,
        durationSeconds: TimeInterval?,
        playbackSeconds: TimeInterval,
        isPlayed: Bool = false,
        retiredAt: Date? = nil,
        removalKind: PodcastEpisodeRemovalKind? = nil,
        downloadState: WiltedMacEpisodeDownloadState,
        preparationState: WiltedMacEpisodePreparationState = .notPrepared,
        isReadyMediaAvailable: Bool = true,
        preparationStamp: WiltedMacPreparationStamp? = nil,
        feedID: String? = nil,
        feedURL: URL? = nil,
        episodeLink: URL? = nil,
        enclosureURL: URL? = nil,
        possibleDuplicateOf: String? = nil,
        audiobook: WiltedMacAudiobookDetails? = nil,
        podcastChapters: [WiltedMacChapter] = []
    ) {
        self.id = id
        self.title = title
        self.feedTitle = feedTitle
        self.summary = summary
        self.notes = notes
        self.artworkURL = artworkURL
        self.releasedAt = releasedAt
        self.publishedAt = publishedAt
        self.sourceDurationSeconds = sourceDurationSeconds
        self.playableDurationSeconds = playableDurationSeconds
        self.durationSeconds = durationSeconds
        self.playbackSeconds = playbackSeconds
        self.isPlayed = isPlayed
        self.retiredAt = retiredAt
        self.removalKind = removalKind
        self.downloadState = downloadState
        self.preparationState = preparationState
        self.isReadyMediaAvailable = isReadyMediaAvailable
        self.preparationStamp = preparationStamp
        self.feedID = feedID
        self.feedURL = feedURL
        self.episodeLink = episodeLink
        self.enclosureURL = enclosureURL
        self.possibleDuplicateOf = possibleDuplicateOf
        self.audiobook = audiobook
        self.podcastChapters = podcastChapters
    }

    var lifecyclePresentation: WiltedMacEpisodeLifecyclePresentation {
        WiltedMacEpisodeLifecyclePresentation(
            downloadState: downloadState,
            preparationState: preparationState,
            isReadyMediaAvailable: isReadyMediaAvailable
        )
    }

    var presentation: WiltedMacEpisodePresentation {
        WiltedMacEpisodePresentation(
            title: title,
            showTitle: feedTitle,
            publishedAt: publishedAt,
            sourceDurationSeconds: sourceDurationSeconds,
            playableDurationSeconds: preparationState.isPrepared && isReadyMediaAvailable
                ? playableDurationSeconds : nil
        )
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.title == rhs.title && lhs.feedTitle == rhs.feedTitle &&
            lhs.summary == rhs.summary && lhs.notes == rhs.notes && lhs.artworkURL == rhs.artworkURL && lhs.releasedAt == rhs.releasedAt &&
            lhs.publishedAt == rhs.publishedAt && lhs.sourceDurationSeconds == rhs.sourceDurationSeconds &&
            lhs.playableDurationSeconds == rhs.playableDurationSeconds && lhs.durationSeconds == rhs.durationSeconds && lhs.playbackSeconds == rhs.playbackSeconds &&
            lhs.isPlayed == rhs.isPlayed && lhs.retiredAt == rhs.retiredAt && lhs.removalKind == rhs.removalKind &&
            lhs.downloadState == rhs.downloadState && lhs.preparationState == rhs.preparationState &&
            lhs.preparationStamp == rhs.preparationStamp &&
            lhs.isReadyMediaAvailable == rhs.isReadyMediaAvailable && lhs.feedID == rhs.feedID &&
            lhs.feedURL == rhs.feedURL && lhs.episodeLink == rhs.episodeLink && lhs.enclosureURL == rhs.enclosureURL &&
            lhs.audiobook == rhs.audiobook &&
            lhs.possibleDuplicateOf == rhs.possibleDuplicateOf && lhs.podcastChapters == rhs.podcastChapters &&
            lhs.selectedPodcastChapterIndex == rhs.selectedPodcastChapterIndex
    }

    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

enum WiltedMacLibraryItem: Identifiable, Hashable, Sendable {
    case article(WiltedMacArticle)
    case episode(WiltedMacEpisode)
    /// An imported book volume, carried as an episode-shaped row so the queue and the player
    /// treat it like any other playable item.
    case audiobook(WiltedMacEpisode)

    /// The case that fits the row: a book volume is an audiobook, every other episode a podcast.
    init(episode: WiltedMacEpisode) {
        self = episode.isAudiobook ? .audiobook(episode) : .episode(episode)
    }

    var id: String {
        switch self {
        case .article(let value): value.id
        case .episode(let value), .audiobook(let value): value.id
        }
    }
    var title: String {
        switch self {
        case .article(let value): value.title
        case .episode(let value), .audiobook(let value): value.title
        }
    }
    var source: String {
        switch self {
        case .article(let value): value.source
        case .episode(let value): value.feedTitle
        case .audiobook(let value): value.audiobook?.author ?? value.feedTitle
        }
    }
    var date: Date {
        switch self {
        case .article(let value): value.createdAt
        case .episode(let value), .audiobook(let value): value.releasedAt
        }
    }
    /// What a search reads besides the title and the source.
    ///
    /// An episode's show notes are already carried on every row -- the row
    /// leads with their opening paragraph and Now Playing shows the whole of
    /// them -- so they are text the reader has seen and can reasonably expect
    /// to search. An article's body is not carried on the row, so there is
    /// nothing here to match; it is reached instead through the stored
    /// transcript, which is where an article's extracted text lives.
    var searchableDetail: String {
        switch self {
        case .article: ""
        case .episode(let value): value.notes ?? value.summary
        case .audiobook(let value): value.audiobook?.chapters.map(\.title).joined(separator: " ") ?? ""
        }
    }
    var progress: (position: TimeInterval, duration: TimeInterval?, isPlayed: Bool) {
        switch self {
        case .article(let value): (value.playbackSeconds, value.durationSeconds, value.isPlayed)
        case .episode(let value), .audiobook(let value): (value.playbackSeconds, value.durationSeconds, value.isPlayed)
        }
    }
}

/// Presentation view of one recorded preparation attempt.
///
/// The producer runs one preparation at a time and keeps a journal of every
/// status each attempt emitted. Nothing surfaced that journal, so a run that
/// failed overnight left no trace a reader could find. This is the row shape
/// the Processor destination lists.

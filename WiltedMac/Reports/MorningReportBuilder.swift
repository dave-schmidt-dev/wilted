import AVFoundation
import CryptoKit
import Foundation
import os
import WiltedDomain
import WiltedLibrary
import WiltedProducer

/// One forecast period as the script reads it.
struct MorningReportForecastPeriod: Equatable, Sendable {
    let name: String
    let text: String
}

/// One story carried by one or more headline feeds.
struct MorningReportStory: Equatable, Sendable {
    let title: String
    let sourceTitles: [String]
}

/// Recent stories from headline feeds, ranked by source count and recency.
struct MorningReportHeadlines: Equatable, Sendable {
    var hasNewsFeeds: Bool
    var titles: [MorningReportStory]
}

/// What one build did.
enum MorningReportOutcome: Equatable, Sendable {
    case published(itemID: ItemID, title: String, durationSeconds: Double, headlineCount: Int, retired: [ItemID])
    /// No report was published; the previous one stays. `reason` is shown in Settings.
    case skipped(reason: String)
}

/// Where a build is, for the Mac activity area.
struct MorningReportProgress: Equatable, Sendable {
    let fraction: Double
    let detail: String
}

/// Builds the spoken morning report: today's forecast, then recent headlines from headline feeds,
/// synthesized through the speech daemon and saved as a queued `report` item.
///
/// Length rule (300 s): headlines are trimmed until the estimate is under the limit; the real
/// duration (sample count over sample rate) is then checked, and an overlong result drops the last
/// headline and synthesizes again, at most three attempts. After that the forecast shrinks to its
/// first period for one more attempt. If it is still too long nothing is published and the previous
/// report stays.
struct MorningReportBuilder: Sendable {
    typealias Forecast = @Sendable (_ latitude: Double, _ longitude: Double) async throws -> [MorningReportForecastPeriod]
    typealias Coordinates = @Sendable () async -> (latitude: Double, longitude: Double)?
    typealias HeadlineSource = @Sendable (_ publishedSince: Date, _ publishedThrough: Date) async throws -> MorningReportHeadlines
    typealias VoiceRenderer = @Sendable (
        _ text: String, _ voiceID: ApprovedReadingVoiceID, _ outputURL: URL
    ) async throws -> ArticleNarrationAudio
    /// Result of requesting a media deletion lease before saving a new morning report.
    struct MediaLeaseGrant: Sendable {
        let leased: Set<ItemID>
        let release: @Sendable () async -> Void
    }

    /// Reserves candidate earlier reports for retirement and audio deletion before saving a new
    /// report. Returns the subset actually leased (empty when refused) and a release closure.
    typealias MediaLeaseAcquirer = @Sendable (_ candidates: Set<ItemID>) async -> MediaLeaseGrant

    private static let log = Logger(subsystem: "com.zerodelta.wilted.mac", category: "MorningReport")

    static let maximumSeconds = 300.0
    static let maximumHeadlines = 5
    static let maximumAttempts = 3
    /// Headlines older than this before the build are left out.
    static let headlineWindow: TimeInterval = 12 * 3600
    /// Spoken pace used only to estimate length before synthesizing (about 156 words a minute).
    static let wordsPerSecond = 2.6
    /// Conservative speech rate in characters, so text with few or no spaces still estimates long.
    static let charactersPerSecond = 20.0
    /// Bounds on untrusted text before it reaches the script: a headline title, a forecast period's
    /// name and text, the number of forecast periods, and the assembled script.
    static let maximumTitleCharacters = 1000
    static let maximumPeriodNameCharacters = 100
    static let maximumPeriodTextCharacters = 1500
    static let maximumPeriods = 14
    static let maximumScriptCharacters = 6000
    static let maximumScriptUTF8Bytes = ArticleNarrationCoordinator.maximumShortTextUTF8Bytes

    let store: LocalLibraryStore
    let voiceID: ApprovedReadingVoiceID
    let renderVoice: VoiceRenderer
    let coordinates: Coordinates
    let forecast: Forecast
    let headlines: HeadlineSource
    let calendar: Calendar
    /// Runs after the duplicate check and before the library save, so a test can
    /// make two builds both pass the pre-check.
    let afterPrecheck: @Sendable () async -> Void
    let leaseMedia: MediaLeaseAcquirer?

    init(
        store: LocalLibraryStore,
        voiceID: ApprovedReadingVoiceID,
        renderVoice: @escaping VoiceRenderer = { text, voiceID, outputURL in
            try await ArticleNarrationCoordinator().synthesizeShortText(text, voiceID: voiceID, outputURL: outputURL)
        },
        coordinates: @escaping Coordinates,
        forecast: @escaping Forecast,
        headlines: HeadlineSource? = nil,
        feedClient: PodcastFeedClient = PodcastFeedClient(),
        topics: HeadlineTopicFilter = HeadlineTopicFilter(),
        calendar: Calendar = .current,
        afterPrecheck: @escaping @Sendable () async -> Void = {},
        leaseMedia: MediaLeaseAcquirer? = nil
    ) {
        self.store = store
        self.voiceID = voiceID
        self.renderVoice = renderVoice
        self.coordinates = coordinates
        self.forecast = forecast
        self.headlines = headlines ?? { since, through in
            try await Self.freshHeadlines(store, using: feedClient, since: since, through: through, topics: topics)
        }
        self.calendar = calendar
        self.afterPrecheck = afterPrecheck
        self.leaseMedia = leaseMedia
    }

    // MARK: Script

    /// The text to speak, also saved as the report's transcript. Pure, so length rules are testable
    /// without audio. Sections are separated by a blank line and each forecast period and story
    /// gets its own line, so the transcript reads as paragraphs; the voice treats line breaks as spaces.
    static func script(
        date: Date, calendar: Calendar, forecast: [MorningReportForecastPeriod]?, headlines: [MorningReportStory],
        hasNewsFeeds: Bool, weatherMissing: String = "the forecast is not available"
    ) -> String {
        let forecast = forecast.map { periods in
            periods.prefix(maximumPeriods).map {
                MorningReportForecastPeriod(
                    name: String($0.name.prefix(maximumPeriodNameCharacters)), text: String($0.text.prefix(maximumPeriodTextCharacters)))
            }
        }
        let headlines = headlines.map {
            MorningReportStory(
                title: String($0.title.prefix(maximumTitleCharacters)),
                sourceTitles: $0.sourceTitles.prefix(2).map { String($0.prefix(maximumTitleCharacters)) })
        }
        var parts = ["Good morning. Here is your report for \(dayText(date, calendar: calendar))."]
        if let forecast, !forecast.isEmpty {
            parts.append("The weather.\n" + forecast.map { "\($0.name): \($0.text)" }.joined(separator: "\n"))
        } else {
            parts.append("The weather is not included, because \(weatherMissing).")
        }
        if !hasNewsFeeds {
            parts.append("No headline feeds are set up, so there are no headlines.")
        } else if headlines.isEmpty {
            parts.append("There are no new headlines.")
        } else {
            let stories = headlines.enumerated().map { index, story -> String in
                let title = story.title.hasSuffix(".") ? story.title : story.title + "."
                guard headlines.count > 1 else { return title }
                let lead = if index == 0 { "First" } else if index == headlines.count - 1 { "Finally" } else { "Next" }
                let sources = story.sourceTitles
                let sourceSentence = sources.isEmpty ? "" : " From \(sources.joined(separator: " and "))."
                return "\(lead), \(title)\(sourceSentence)"
            }
            parts.append("The top stories.\n" + stories.joined(separator: "\n"))
        }
        return String(parts.joined(separator: "\n\n").prefix(maximumScriptCharacters))
    }

    /// Estimated speaking time of `text` in seconds.
    static func estimatedSeconds(_ text: String) -> Double {
        max(Double(text.split(whereSeparator: \.isWhitespace).count) / wordsPerSecond, Double(text.count) / charactersPerSecond)
    }

    static func title(for date: Date, calendar: Calendar) -> String { "Morning report, \(dayText(date, calendar: calendar, weekday: false))" }

    private static func dayText(_ date: Date, calendar: Calendar, weekday: Bool = true) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = weekday ? "EEEE, MMMM d" : "MMMM d"
        return formatter.string(from: date)
    }

    // MARK: Build

    /// Builds and publishes one report. Never throws: every failure becomes `.skipped(reason:)`.
    func build(
        now: Date = Date(), progress: @escaping @Sendable (MorningReportProgress) -> Void = { _ in }
    ) async -> MorningReportOutcome {
        func report(_ fraction: Double, _ detail: String) { progress(MorningReportProgress(fraction: fraction, detail: detail)) }
        var activeRenderedAudioURL: URL?
        defer {
            if let activeRenderedAudioURL {
                store.inFlightMedia.end(activeRenderedAudioURL)
                try? FileManager.default.removeItem(at: activeRenderedAudioURL)
            }
        }
        do {
            report(0.02, "Gathering the forecast")
            var forecastPeriods: [MorningReportForecastPeriod]?
            var missing: [String] = []
            if let place = await coordinates() {
                do { forecastPeriods = try await forecast(place.latitude, place.longitude) } catch is CancellationError {
                    throw CancellationError()
                } catch { missing.append("the forecast could not be fetched") }
            } else {
                missing.append("no location is set")
            }
            try Task.checkCancellation()
            report(0.1, "Gathering headlines")
            let news = try await headlines(now.addingTimeInterval(-Self.headlineWindow), now)
            if forecastPeriods == nil, !news.hasNewsFeeds {
                return .skipped(reason: "No report built: \(missing.first ?? "no forecast"), and no headline feeds are set up.")
            }
            var titles = Array(news.titles.prefix(Self.maximumHeadlines))
            let full = forecastPeriods
            func script(_ forecast: [MorningReportForecastPeriod]?) -> String {
                Self.script(date: now, calendar: calendar, forecast: forecast, headlines: titles, hasNewsFeeds: news.hasNewsFeeds,
                    weatherMissing: missing.first ?? "the forecast is not available")
            }
            while !titles.isEmpty, Self.estimatedSeconds(script(full)) >= Self.maximumSeconds { titles.removeLast() }

            var text = script(full)
            var attempt = 0
            var lastSeconds = 0.0
            var shortened = false
            while true {
                try Task.checkCancellation()
                guard text.utf8.count <= Self.maximumScriptUTF8Bytes else {
                    return .skipped(reason: "No report built: the report text exceeds the local voice limit.")
                }
                attempt += 1
                report(0.15 + 0.6 * Double(min(attempt, 4)) / 4, "Speaking the report (attempt \(attempt))")
                let media = store.mediaDirectory
                try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
                let outputURL = media.appendingPathComponent("report-synthesis-\(UUID().uuidString).m4a")
                store.inFlightMedia.begin(outputURL)
                activeRenderedAudioURL = outputURL
                let renderedVoice = try await renderVoice(text, voiceID, outputURL)
                let attributes = try? FileManager.default.attributesOfItem(atPath: outputURL.path)
                let byteCount = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
                let mediaDuration = try? await AVURLAsset(url: outputURL).load(.duration).seconds
                try Task.checkCancellation()
                guard renderedVoice.audioURL.standardizedFileURL == outputURL.standardizedFileURL,
                      renderedVoice.voiceRevision == ArticleNarrationCoordinator.shortTextVoiceRevision(for: voiceID),
                      renderedVoice.duration.isFinite, renderedVoice.duration > 0, byteCount > 44,
                      let mediaDuration, mediaDuration.isFinite, mediaDuration > 0,
                      abs(mediaDuration - renderedVoice.duration) <= max(0.2, renderedVoice.duration * 0.02),
                      FileManager.default.fileExists(atPath: outputURL.path) else {
                    return .skipped(reason: "No report built: the speech engine returned invalid audio.")
                }
                let validatedVoice = ArticleNarrationAudio(
                    audioURL: outputURL, duration: mediaDuration, voiceRevision: renderedVoice.voiceRevision)
                lastSeconds = mediaDuration
                if lastSeconds <= Self.maximumSeconds {
                    let outcome = try await publish(
                        validatedVoice, text: text, now: now, headlineCount: titles.count, report: report)
                    if case .published = outcome, let activeURL = activeRenderedAudioURL {
                        store.inFlightMedia.end(activeURL)
                        activeRenderedAudioURL = nil
                    }
                    return outcome
                }
                if let activeURL = activeRenderedAudioURL {
                    store.inFlightMedia.end(activeURL)
                    try? FileManager.default.removeItem(at: activeURL)
                    activeRenderedAudioURL = nil
                }
                if !shortened {
                    if attempt < Self.maximumAttempts, !titles.isEmpty {
                        titles.removeLast()
                    } else if let full, full.count > 1 {
                        shortened = true
                    } else {
                        break
                    }
                } else {
                    break
                }
                text = script(shortened ? full.map { Array($0.prefix(1)) } : full)
            }
            return .skipped(reason: "No report published: the audio ran \(Int(lastSeconds.rounded())) s, over the "
                + "\(Int(Self.maximumSeconds)) s limit. The previous report stays.")
        } catch is CancellationError {
            return .skipped(reason: "The report was cancelled.")
        } catch {
            Self.log.error("morning report build failed: \(LogSafeError.describe(error), privacy: .public)")
            let reason = switch ReportFailureCause.of(error) {
            case .offline: "No report published: this Mac is offline."
            case .timedOut: "No report published: the connection timed out."
            case .speechUnavailable: "No report published: the speech engine is not available."
            case .other: "No report published: something went wrong while building it. Try Build now."
            }
            return .skipped(reason: reason)
        }
    }

    private func publish(
        _ renderedVoice: ArticleNarrationAudio, text: String, now: Date, headlineCount: Int,
        report: (Double, String) -> Void
    ) async throws -> MorningReportOutcome {
        report(0.8, "Saving the audio")
        let day = Self.dayText(now, calendar: calendar)
        let voiceIdentity = renderedVoice.voiceRevision
        let itemScript = "\(voiceIdentity)\n\(text)"
        let itemID = try LocalLibraryStore.reportItemID(script: itemScript, day: day)
        // A report already saved for this ID stays; writing media for it would leave an unreferenced file.
        if try await store.hasMorningReport(itemID) {
            return .skipped(reason: "Today's report was already built; it stays.")
        }
        await afterPrecheck()
        try Task.checkCancellation()
        let destination = renderedVoice.audioURL
        var saved = false
        defer { if !saved { try? FileManager.default.removeItem(at: destination) } }
        let duration = renderedVoice.duration
        let size = (try FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
        let hash = try MediaHash.sha256Hex(fileAt: destination)
        let textHash = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        let createdAt = now
        let revision = try AudioRevision(
            itemID: itemID,
            revisionID: RevisionID.derive(
                extractedTextSHA256: textHash, voiceID: voiceIdentity, synthesisSettingsCanonicalJSON: "{}",
                audioFormatCanonicalJSON: "{\"container\":\"m4a\",\"source\":\"morning-report\"}"),
            durationSeconds: duration, byteCount: size, contentHash: "sha256:\(hash)",
            mediaType: AudioAssembler.mediaType, createdAt: Timestamp(createdAt), schemaVersion: 1)
        let title = Self.title(for: now, calendar: calendar)
        report(0.92, "Adding to the library")
        let candidates = try await store.morningReportRetireCandidates(excluding: itemID)
        let outcome = try await withMediaLease(for: candidates) { leasedIDs in
            let result = try await store.saveMorningReport(
                MorningReportSave(
                    itemID: itemID, revision: revision, mediaURL: destination, title: title,
                    createdAt: createdAt, transcriptText: text),
                retiringLeased: leasedIDs)
            if case .saved = result.outcome, !result.retiredMediaURLs.isEmpty {
                await store.deleteMediaIfUnreferenced(result.retiredMediaURLs)
            }
            return result.outcome
        }
        // A concurrent build saved this ID first: the deferred cleanup deletes the file just written.
        guard case .saved(let retired) = outcome else {
            return .skipped(reason: "Today's report was already built; it stays.")
        }
        saved = true
        report(1, "Report ready")
        return .published(itemID: itemID, title: title, durationSeconds: duration, headlineCount: headlineCount, retired: retired)
    }

    private func withMediaLease<T: Sendable>(
        for candidates: Set<ItemID>,
        _ body: (Set<ItemID>) async throws -> T
    ) async throws -> T {
        guard !candidates.isEmpty, let leaseMedia else {
            return try await body(candidates)
        }
        let grant = await leaseMedia(candidates)
        do {
            let value = try await body(grant.leased)
            await grant.release()
            return value
        } catch {
            await grant.release()
            throw error
        }
    }

    // MARK: Headlines

    /// Reads each headline feed directly, because those posts are not saved as articles.
    /// A failed feed is skipped unless every headline feed fails.
    static func freshHeadlines(
        _ store: LocalLibraryStore, using client: PodcastFeedClient, since cutoff: Date, through now: Date,
        topics: HeadlineTopicFilter
    ) async throws -> MorningReportHeadlines {
        let supply = try await NewsHeadlineCandidateReader.read(in: store, using: client, topics: topics)
        let stories = selectStories(from: supply.candidates, since: cutoff, through: now, topics: topics)
        return MorningReportHeadlines(hasNewsFeeds: !supply.feeds.isEmpty, titles: stories)
    }

    static func selectStories(
        from candidates: [NewsHeadlineCandidate], since cutoff: Date, through now: Date,
        topics: HeadlineTopicFilter
    ) -> [MorningReportStory] {
        let fresh = candidates.compactMap { candidate -> (candidate: NewsHeadlineCandidate, publishedAt: Date)? in
            guard let publishedAt = candidate.publishedAt,
                  publishedAt >= cutoff, publishedAt <= now,
                  !topics.skips(title: candidate.title, link: candidate.link, categories: candidate.categories) else {
                return nil
            }
            return (candidate, publishedAt)
        }
        let ordered = fresh.enumerated().sorted {
            $0.element.publishedAt == $1.element.publishedAt
                ? $0.offset < $1.offset
                : $0.element.publishedAt > $1.element.publishedAt
        }.map(\.element)
        var groups: [HeadlineStoryGroup] = []
        for (index, item) in ordered.enumerated() {
            let candidate = item.candidate
            let feedTitle = candidate.feedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let feedID = candidate.feedID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let feedKey = feedID.flatMap { $0.isEmpty ? nil : "id:\($0)" } ?? "title:\(feedTitle)"
            let sourceTitle = feedTitle.isEmpty ? nil : feedTitle
            let matchingGroup = groups.firstIndex {
                $0.memberTitles.contains { HeadlineStoryMemory.isSameStory($0, candidate.title) }
            }
            if let matchingGroup {
                if item.publishedAt > groups[matchingGroup].publishedAt {
                    groups[matchingGroup].publishedAt = item.publishedAt
                    groups[matchingGroup].title = candidate.title
                }
                groups[matchingGroup].memberTitles.append(candidate.title)
                if !groups[matchingGroup].feedKeys.contains(feedKey) {
                    groups[matchingGroup].feedKeys.append(feedKey)
                    if let sourceTitle, !groups[matchingGroup].sourceTitles.contains(sourceTitle) {
                        groups[matchingGroup].sourceTitles.append(sourceTitle)
                    }
                }
            } else {
                groups.append(HeadlineStoryGroup(
                    title: candidate.title, publishedAt: item.publishedAt, firstSeen: index,
                    memberTitles: [candidate.title], feedKeys: [feedKey],
                    sourceTitles: sourceTitle.map { [$0] } ?? []))
            }
        }
        let stories = groups.sorted {
            if $0.feedKeys.count != $1.feedKeys.count { return $0.feedKeys.count > $1.feedKeys.count }
            if $0.publishedAt != $1.publishedAt { return $0.publishedAt > $1.publishedAt }
            return $0.firstSeen < $1.firstSeen
        }.prefix(maximumHeadlines).map {
            MorningReportStory(title: $0.title, sourceTitles: Array($0.sourceTitles.prefix(2)))
        }
        return Array(stories)
    }

    private struct HeadlineStoryGroup {
        var title: String
        var publishedAt: Date
        let firstSeen: Int
        var memberTitles: [String]
        var feedKeys: [String]
        var sourceTitles: [String]
    }

}

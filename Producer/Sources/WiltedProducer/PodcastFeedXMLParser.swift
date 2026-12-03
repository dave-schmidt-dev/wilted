import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import WiltedDomain

final class PodcastRSSParser: NSObject, XMLParserDelegate {
    private struct Item {
        var title: String?
        var guid: String?
        var author: String?
        var publishedAt: Date?
        var enclosureURL: URL?
        var enclosureType: String?
        var enclosureLength: Int64?
        var duration: Double?
        var artworkURL: URL?
        /// The item's plain RSS `<link>` text, unresolved. Atom links carry
        /// their address in an attribute and a namespace, and are not read.
        var link: String?
        var transcriptSources: [PodcastTranscriptSource] = []
        var chapterSource: PodcastChapterSource?
        /// Candidate show notes keyed by element, resolved after the item
        /// closes: feeds publish the same notes under two or three names and
        /// the fullest one is not always first.
        var notesCandidates: [String: String] = [:]
    }

    private let feedURL: URL
    private let createdAt: Date
    private var channelTitle: String?
    private var channelAuthor: String?
    private var channelArtworkURL: URL?
    private var currentItem: Item?
    private var completedItems: [Item] = []
    private var text = ""
    private var textElement: String?
    /// The current `<link>` outgrew `PodcastEpisode.maximumEpisodeLinkLength`; it is dropped, not fatal.
    private var linkOverflowed = false
    private var parseFailure: PodcastFeedClientError?

    init(feedURL: URL, createdAt: Date) {
        self.feedURL = feedURL
        self.createdAt = createdAt
    }

    func parse(_ data: Data) throws -> LoadedPodcastFeed {
        if let refusal = UntrustedXML.refusal(in: data, doctype: .refuseAll) {
            throw refusal.isDeclarationRefusal ? PodcastFeedClientError.externalEntity : PodcastFeedClientError.malformedXML
        }
        let parser = UntrustedXML.makeParser(data)
        parser.delegate = self
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        guard parser.parse() else { throw parseFailure ?? PodcastFeedClientError.malformedXML }
        if let parseFailure { throw parseFailure }
        guard let title = bounded(channelTitle, maximum: 1_024) else {
            throw PodcastFeedClientError.invalidMetadata("channel title")
        }
        let author = try optionalText(channelAuthor, maximum: 512, field: "channel author")
        let artworkURL = safeArtworkURL(channelArtworkURL)
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let feed = try PodcastFeed(
            itemID: feedID, canonicalURL: feedURL, title: title, author: author,
            artworkURL: artworkURL, createdAt: Timestamp(createdAt)
        )
        var episodes: [PodcastEpisode] = []
        var notesByItemID: [ItemID: [String: String]] = [:]
        for item in completedItems {
            guard let enclosureURL = item.enclosureURL else { continue }
            guard PodcastFeedClient.isHTTPS(enclosureURL) else {
                throw PodcastFeedClientError.invalidMetadata("enclosure URL")
            }
            guard let enclosureType = item.enclosureType, supportedAudioTypes.contains(enclosureType) else {
                throw PodcastFeedClientError.unsupportedEnclosureMediaType(item.enclosureType ?? "missing")
            }
            guard let title = bounded(item.title, maximum: 1_024) else {
                throw PodcastFeedClientError.invalidMetadata("episode title")
            }
            let guid = try optionalText(item.guid, maximum: 1_024, field: "episode GUID")
            let author = try optionalText(item.author, maximum: 512, field: "episode author")
            let artworkURL = safeArtworkURL(item.artworkURL)
            let episodeLink = Self.episodeLink(item.link, feedURL: feedURL, enclosureURL: enclosureURL)
            let episodeID = try ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: guid, enclosureURL: enclosureURL)
            // Keep the first occurrence's candidates to match `deduplicatedByItemID()`.
            if notesByItemID[episodeID] == nil {
                notesByItemID[episodeID] = item.notesCandidates
            }
            episodes.append(try PodcastEpisode(
                itemID: episodeID, feedID: feedID, feedURL: feedURL, rssGUID: guid,
                title: title, author: author, publishedTime: item.publishedAt.map(Timestamp.init),
                enclosureURL: enclosureURL, enclosureMediaType: enclosureType,
                enclosureByteCount: item.enclosureLength, durationSeconds: item.duration,
                artworkURL: artworkURL, transcriptSources: item.transcriptSources, chapterSource: item.chapterSource,
                notes: nil,
                episodeLink: episodeLink,
                createdAt: Timestamp(createdAt)
            ))
        }
        let (kept, dropped) = Self.newestEpisodes(episodes.deduplicatedByItemID())
        let episodesWithNotes = try kept.map { episode in
            guard let candidates = notesByItemID[episode.itemID], !candidates.isEmpty,
                  let notes = Self.notes(from: candidates) else {
                return episode
            }
            return try PodcastEpisode(
                itemID: episode.itemID, feedID: episode.feedID, feedURL: episode.feedURL, rssGUID: episode.rssGUID,
                title: episode.title, author: episode.author, publishedTime: episode.publishedTime,
                enclosureURL: episode.enclosureURL, enclosureMediaType: episode.enclosureMediaType,
                enclosureByteCount: episode.enclosureByteCount, durationSeconds: episode.durationSeconds,
                artworkURL: episode.artworkURL, transcriptSources: episode.transcriptSources,
                chapterSource: episode.chapterSource, notes: notes, episodeLink: episode.episodeLink,
                createdAt: episode.createdAt
            )
        }
        return LoadedPodcastFeed(feed: feed, episodes: episodesWithNotes, droppedEpisodeCount: dropped)
    }

    /// The episode's own page from an RSS `<link>`, or nil when it is unsafe.
    ///
    /// Like notes and transcripts this is an optional extra and never fails the
    /// feed. A relative address resolves against the feed; only http(s) with a
    /// host and no credentials is kept, and an address that is just the
    /// enclosure or the feed itself is not a page about the episode.
    static func episodeLink(_ raw: String?, feedURL: URL, enclosureURL: URL) -> URL? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              !raw.contains(where: { $0.isWhitespace || $0.isNewline }),
              let resolved = URL(string: raw, relativeTo: feedURL)?.absoluteURL,
              PodcastEpisode.isValidEpisodeLink(resolved)
        else { return nil }
        func withoutFragment(_ url: URL) -> String {
            var components = URLComponents(url: url, resolvingAgainstBaseURL: true)
            components?.fragment = nil
            return components?.string ?? url.absoluteString
        }
        let candidate = withoutFragment(resolved)
        guard candidate != withoutFragment(feedURL), candidate != withoutFragment(enclosureURL) else { return nil }
        return resolved
    }

    /// Show notes are an optional extra, like transcripts: they never fail the
    /// feed. The longest candidate wins because `content:encoded` is usually
    /// the full notes and `description` a summary of them, but not always, and
    /// the longer one is never the worse glossary. Over-long notes are cut,
    /// not refused.
    static func notes(from candidates: [String: String]) -> String? {
        let text = candidates.values
            .map(plainText(fromHTML:))
            .filter { !$0.isEmpty }
            .max { $0.count < $1.count }
        guard let text else { return nil }
        return String(text.prefix(PodcastEpisode.maximumNotesLength))
    }

    /// Element names, as `XMLParser` reports them with namespaces processed,
    /// that carry show notes; `encoded` is `content:encoded`, `summary` is
    /// `itunes:summary`.
    static let notesElements: Set<String> = ["description", "encoded", "summary"]
    /// Notes may run long; every other captured field is bounded far lower.
    static let maximumNotesBytes = 65_536

    /// Keeps the newest `PodcastFeedClient.maximumEpisodeCount` episodes and
    /// reports how many were dropped.
    ///
    /// Recency comes from the published time; an undated episode sorts behind
    /// every dated one because there is nothing to argue it is recent. Ties and
    /// undated episodes keep feed order, and the survivors are returned in feed
    /// order so truncation never reshuffles a feed that was under the ceiling.
    static func newestEpisodes(_ episodes: [PodcastEpisode]) -> (kept: [PodcastEpisode], dropped: Int) {
        guard episodes.count > PodcastFeedClient.maximumEpisodeCount else { return (episodes, 0) }
        let ranked = episodes.enumerated().sorted { lhs, rhs in
            switch (lhs.element.publishedTime?.date, rhs.element.publishedTime?.date) {
            case let (left?, right?) where left != right: return left > right
            case (nil, .some): return false
            case (.some, nil): return true
            default: return lhs.offset < rhs.offset
            }
        }
        let survivors = ranked.prefix(PodcastFeedClient.maximumEpisodeCount)
            .sorted { $0.offset < $1.offset }
            .map(\.element)
        return (survivors, episodes.count - survivors.count)
    }

    func parser(
        _ parser: XMLParser,
        foundExternalEntityDeclarationWithName name: String,
        publicID: String?,
        systemID: String?
    ) {
        parseFailure = .externalEntity
        parser.abortParsing()
    }

    /// The classifier refuses every internal entity declaration before the
    /// parser runs; this callback is the belt to that suspenders, so an
    /// encoding or lexical path that somehow reaches the parser still refuses
    /// instead of expanding.
    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
        parseFailure = .externalEntity
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, resolveExternalEntityName name: String, systemID: String?) -> Data? {
        parseFailure = .externalEntity
        parser.abortParsing()
        return nil
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        if parseFailure == nil { parseFailure = .malformedXML }
    }

    func parser(
        _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]
    ) {
        let name = elementName.lowercased()
        if name == "item" {
            currentItem = Item()
        }
        if name == "enclosure", currentItem != nil {
            currentItem?.enclosureURL = attributeDict["url"].flatMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            currentItem?.enclosureType = normalizedMediaType(attributeDict["type"])
            currentItem?.enclosureLength = attributeDict["length"].flatMap(Int64.init).flatMap { $0 > 0 ? $0 : nil }
        } else if name == "image", let href = attributeDict["href"], let url = URL(string: href.trimmingCharacters(in: .whitespacesAndNewlines)) {
            if currentItem != nil { currentItem?.artworkURL = url } else { channelArtworkURL = url }
        } else if name == "transcript", currentItem != nil {
            appendTranscriptSource(attributeDict)
        } else if name == "chapters", currentItem != nil, Self.isPodcastNamespace(namespaceURI) {
            if currentItem?.chapterSource == nil {
                currentItem?.chapterSource = PodcastChapterSourceParser.parse(attributeDict, relativeTo: feedURL)
            }
        }
        if capturesText(name) || (name == "link" && currentItem != nil && (namespaceURI ?? "").isEmpty) {
            textElement = name
            text = ""
            linkOverflowed = false
        }
    }

    /// Records one `<podcast:transcript>` tag.
    ///
    /// A malformed or unsupported entry is skipped rather than failing the
    /// feed. A transcript is an optional extra: refusing the whole feed because
    /// one publisher wrote a bad transcript URL would cost the episodes too.
    /// The cap is the domain's, applied here so a feed cannot make the episode
    /// initialiser throw from the parse path.
    private func appendTranscriptSource(_ attributes: [String: String]) {
        guard var item = currentItem, item.transcriptSources.count < PodcastEpisode.maximumTranscriptSources else { return }
        guard let href = attributes["url"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: href), PodcastFeedClient.isHTTPS(url),
              let type = attributes["type"]?.trimmingCharacters(in: .whitespacesAndNewlines), !type.isEmpty else { return }
        let language = attributes["language"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let source = try? PodcastTranscriptSource(
            url: url, mediaType: type,
            languageCode: (language?.isEmpty ?? true) ? nil : language,
            isCaptions: attributes["rel"]?.lowercased() == "captions"
        ) else { return }
        guard !item.transcriptSources.contains(where: { $0.url == source.url }) else { return }
        item.transcriptSources.append(source)
        currentItem = item
    }

    private static func isPodcastNamespace(_ raw: String?) -> Bool {
        guard let raw, let components = URLComponents(string: raw),
              let host = components.host?.lowercased() else { return false }
        return (host == "podcastindex.org" || host == "www.podcastindex.org")
            && components.path.hasSuffix("/namespace/1.0")
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        append(string, to: parser)
    }

    /// Notes are almost always CDATA-wrapped HTML, which arrives here rather
    /// than as characters.
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard let string = String(data: CDATABlock, encoding: .utf8) else { return }
        append(string, to: parser)
    }

    private func append(_ string: String, to parser: XMLParser) {
        guard let textElement else { return }
        if Self.notesElements.contains(textElement) {
            // Over-long notes are truncated at the item, not fatal to the feed;
            // stop accumulating rather than abort.
            guard text.utf8.count < Self.maximumNotesBytes else { return }
            text.append(string)
            return
        }
        if textElement == "link" {
            // An address longer than the episode allows can never be kept once it is resolved, and it
            // is an optional extra: stop accumulating instead of failing the feed.
            guard !linkOverflowed else { return }
            guard text.utf8.count + string.utf8.count <= PodcastEpisode.maximumEpisodeLinkLength else {
                linkOverflowed = true; text = ""; return
            }
            text.append(string)
            return
        }
        guard text.utf8.count + string.utf8.count <= 4_096 else {
            parseFailure = .invalidMetadata("text field too long"); parser.abortParsing(); return
        }
        text.append(string)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = elementName.lowercased()
        if textElement == name {
            applyText(text, element: name)
            textElement = nil
            text = ""
        }
        if name == "item", let item = currentItem {
            completedItems.append(item)
            currentItem = nil
        }
    }

    private func capturesText(_ name: String) -> Bool {
        switch name {
        case "title", "guid", "pubdate", "published", "updated", "duration", "author", "creator", "managingeditor": true
        // Notes only matter on an item; a channel description is not captured
        // at all, so it cannot trip the per-field byte limit either.
        case _ where Self.notesElements.contains(name): currentItem != nil
        default: false
        }
    }

    private func applyText(_ value: String, element: String) {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        if currentItem != nil {
            switch element {
            case _ where Self.notesElements.contains(element): currentItem?.notesCandidates[element] = value
            case "link": currentItem?.link = value
            case "title": currentItem?.title = value
            case "guid": currentItem?.guid = value
            case "author", "creator": currentItem?.author = value
            case "pubdate", "published", "updated": currentItem?.publishedAt = parseDate(value)
            case "duration":
                guard let duration = parseDuration(value), duration.isFinite, duration > 0 else {
                    parseFailure = .invalidMetadata("episode duration")
                    return
                }
                currentItem?.duration = duration
            default: break
            }
        } else {
            switch element {
            case "title": channelTitle = value
            case "author", "creator", "managingeditor": channelAuthor = value
            default: break
            }
        }
    }
}

/// Keeps each canonical episode identity once, at its first position.
///
/// A feed can list one episode twice -- a stitched duplicate item, a re-upload
/// that keeps its GUID -- and both spellings resolve to the same `ItemID`.
/// Left in, the repeat would spend two admission slots, two download claims,
/// and two places under the episode ceiling on one episode. Distinct IDs pass
/// through to feed admission, which compares them with retained episodes and
/// same-refresh peers before scheduling work.
extension Array where Element == PodcastEpisode {
    func deduplicatedByItemID() -> [PodcastEpisode] {
        var seen: Set<ItemID> = []
        return filter { seen.insert($0.itemID).inserted }
    }
}

private let supportedAudioTypes: Set<String> = [
    "audio/aac", "audio/flac", "audio/m4a", "audio/mp3", "audio/mp4", "audio/mpeg",
    "audio/ogg", "audio/opus", "audio/wav", "audio/x-flac", "audio/x-m4a", "audio/x-wav",
]

private func normalizedMediaType(_ value: String?) -> String? {
    value?.split(separator: ";", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
}

private func bounded(_ value: String?, maximum: Int) -> String? {
    guard let value else { return nil }
    let normalized = value.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines)
    return !normalized.isEmpty && normalized.utf8.count <= maximum ? normalized : nil
}

private func optionalText(_ value: String?, maximum: Int, field: String) throws -> String? {
    guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    guard let bounded = bounded(value, maximum: maximum) else { throw PodcastFeedClientError.invalidMetadata(field) }
    return bounded
}

/// Artwork advertised over plain HTTP is upgraded to HTTPS, not dropped.
///
/// Cover art is decoration, and real feeds still advertise it over plain HTTP:
/// Mac Power Users did in the 2026-08-31 import survey, which is why its row
/// showed the placeholder microphone while every other feed had art. Refusing
/// the whole podcast over its logo would lose every episode to fix nothing, and
/// dropping the URL loses the art for a host that almost always serves the same
/// bytes over TLS -- files.relay.fm does. So the scheme is rewritten and
/// nothing else is: same host, same path, same query. Wilted still never loads
/// the insecure URL. If the host has no HTTPS listener the fetch fails and the
/// row falls back to the placeholder, exactly as it did before.
private func safeArtworkURL(_ value: URL?) -> URL? {
    guard let value, value.host != nil, value.user == nil, value.password == nil else { return nil }
    if PodcastFeedClient.isHTTPS(value) { return value }
    guard value.scheme?.lowercased() == "http",
          var components = URLComponents(url: value, resolvingAgainstBaseURL: false) else { return nil }
    components.scheme = "https"
    guard let upgraded = components.url, PodcastFeedClient.isHTTPS(upgraded) else { return nil }
    return upgraded
}

private func parseDate(_ value: String) -> Date? {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    return formatter.date(from: value)
}

private func parseDuration(_ value: String) -> Double? {
    let fields = value.split(separator: ":", omittingEmptySubsequences: false)
    guard fields.count > 1 else { return Double(value) }
    guard fields.count <= 3 else { return nil }
    let components = fields.compactMap { Double($0) }
    guard components.count == fields.count, components.allSatisfy({ $0.isFinite && $0 >= 0 }) else { return nil }
    let duration = components.reversed().enumerated().reduce(0) { $0 + $1.element * pow(60, Double($1.offset)) }
    return duration.isFinite ? duration : nil
}

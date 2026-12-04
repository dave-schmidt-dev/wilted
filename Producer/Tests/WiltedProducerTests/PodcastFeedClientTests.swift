import Foundation
import Testing
import WiltedDomain
@testable import WiltedProducer

@Suite("Podcast feed client")
struct PodcastFeedClientTests {
    private let sourceURL = URL(string: "https://podcasts.example.test/feed.xml")!
    private let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)

    @Test func loadsBoundedNamespacedMetadata() async throws {
        let result = try await client(xml: """
        <rss xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd"><channel>
          <title> Example Show </title><itunes:author> Presenter </itunes:author><itunes:image href="https://images.example.test/show.jpg" />
          <item><title>Episode one</title><guid> stable-guid </guid><pubDate>Tue, 14 Nov 2023 22:13:20 GMT</pubDate><itunes:duration>01:02:03</itunes:duration><itunes:author>Guest</itunes:author><enclosure url="https://cdn.example.test/one.mp3" type="audio/mpeg" length="42" /></item>
          <item><title>No media</title></item>
        </channel></rss>
        """).load(sourceURL)
        #expect(result.feed.title == "Example Show")
        #expect(result.feed.author == "Presenter")
        #expect(result.feed.artworkURL?.absoluteString == "https://images.example.test/show.jpg")
        #expect(result.episodes.count == 1)
        #expect(result.episodes[0].rssGUID == "stable-guid")
        #expect(result.episodes[0].durationSeconds == 3_723)
        #expect(result.episodes[0].enclosureByteCount == 42)
    }

    @Test func capturesPublishedTranscriptsAndPrefersTimedCaptions() async throws {
        let result = try await client(xml: """
        <rss xmlns:podcast="https://podcastindex.org/namespace/1.0"><channel><title>Show</title>
          <item><title>Episode</title>
            <podcast:transcript url="https://cdn.example.test/one.html" type="text/html" />
            <podcast:transcript url="https://cdn.example.test/one.srt" type="application/x-subrip" language="en" />
            <podcast:transcript url="https://cdn.example.test/one.vtt" type="text/vtt" language="en" rel="captions" />
            <enclosure url="https://cdn.example.test/one.mp3" type="audio/mpeg" />
          </item>
        </channel></rss>
        """).load(sourceURL)
        let sources = result.episodes[0].transcriptSources
        #expect(sources.count == 3)
        #expect(sources.map(\.mediaType) == ["text/html", "application/x-subrip", "text/vtt"])
        #expect(sources.map(\.carriesTiming) == [false, true, true])
        #expect(sources[2].isCaptions)
        #expect(sources[2].languageCode == "en")
        // Captions win over the SRT that appears first: captions are authored
        // against the audio clock by definition.
        #expect(result.episodes[0].timedTranscriptSource?.mediaType == "text/vtt")
    }

    /// Show notes arrive as CDATA-wrapped HTML under two or three element
    /// names. The fullest is kept as readable text with its links, because the
    /// hosts, guests, and sponsor addresses in it are the words speech-to-text
    /// gets wrong.
    @Test func capturesShowNotesAsReadableTextWithLinks() async throws {
        let result = try await client(xml: """
        <rss xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd" xmlns:content="http://purl.org/rss/1.0/modules/content/"><channel>
          <title>Show</title><description>Channel blurb that is not an episode's notes</description>
          <item><title>Episode</title>
            <description>Short summary.</description>
            <content:encoded><![CDATA[<p>As AI-generated video blurs reality &amp; new Macs ship, who&#8217;s left behind?</p><ul>
            <li>NVIDIA&#39;s Profit Doubles</li>
            <li>  Apple&nbsp;Introduces   M6</li></ul>
            <p><strong>Host:</strong> <a href="https://twit.tv/people/leo-laporte">Leo Laporte</a></p>
            <p><strong>Guests:</strong> <a href="https://www.mollywhite.net/" target="_blank">Molly White</a></p>
            <p><strong>Sponsors:</strong><ul><li><a href="http://ZipRecruiter.com/twit" rel="sponsored">ZipRecruiter.com/twit</a></li></ul></p>
            <script>alert(1)</script>]]></content:encoded>
            <itunes:summary>Short summary.</itunes:summary>
            <enclosure url="https://cdn.example.test/one.mp3" type="audio/mpeg" />
          </item>
        </channel></rss>
        """).load(sourceURL)
        let notes = try #require(result.episodes[0].notes)
        #expect(notes == """
        As AI-generated video blurs reality & new Macs ship, who’s left behind?

        - NVIDIA's Profit Doubles
        - Apple Introduces M6

        Host: Leo Laporte (https://twit.tv/people/leo-laporte)

        Guests: Molly White (https://www.mollywhite.net/)

        Sponsors:
        - ZipRecruiter.com/twit
        """)
        #expect(!notes.contains("Channel blurb"))
    }

    /// A list inside a list item, a single-quoted `href`, and a hex numeric
    /// entity: three paths the readable-text decoder does not exercise
    /// elsewhere in this suite.
    @Test func rendersNestedListsSingleQuotedLinksAndHexEntities() async throws {
        let result = try await client(xml: feed(item: """
        <description><![CDATA[<p>Topics&#x2019; rundown:</p>
        <ul><li>Top stories<ul><li>First story</li><li>Second story</li></ul></li>
        <li>Sponsor: <a href='https://sponsor.example.test/deal'>sponsor.example.test/deal</a></li></ul>]]></description>
        <enclosure url="https://cdn.example.test/one.mp3" type="audio/mpeg" />
        """)).load(sourceURL)
        let notes = try #require(result.episodes[0].notes)
        #expect(notes == """
        Topics’ rundown:

        - Top stories
        - First story
        - Second story
        - Sponsor: sponsor.example.test/deal
        """)
    }

    @Test func showNotesAreOptionalAndOverLongNotesAreCutNotRefused() async throws {
        let bare = try await client(xml: feed(item: #"<enclosure url="https://cdn.example.test/one.mp3" type="audio/mpeg" />"#)).load(sourceURL)
        #expect(bare.episodes[0].notes == nil)
        let blank = try await client(xml: feed(item: #"<description><![CDATA[<p> </p>]]></description><enclosure url="https://cdn.example.test/one.mp3" type="audio/mpeg" />"#)).load(sourceURL)
        #expect(blank.episodes[0].notes == nil)
        let long = String(repeating: "word ", count: 20_000)
        let cut = try await client(xml: feed(item: "<description>\(long)</description><enclosure url=\"https://cdn.example.test/one.mp3\" type=\"audio/mpeg\" />")).load(sourceURL)
        let notes = try #require(cut.episodes[0].notes)
        #expect(notes.count <= PodcastEpisode.maximumNotesLength)
        #expect(notes.hasPrefix("word word"))
    }

    /// The item's `<link>` is the episode's own page. It is an optional extra:
    /// an unsafe, missing, or self-referential one costs the link, never the feed.
    @Test func capturesTheEpisodePageLinkAndResolvesRelativeOnes() async throws {
        let enclosure = #"<enclosure url="https://cdn.example.test/one.mp3" type="audio/mpeg" />"#
        let absolute = try await client(xml: feed(item: "<link> https://show.example.test/episodes/1 </link>\(enclosure)")).load(sourceURL)
        #expect(absolute.episodes[0].episodeLink?.absoluteString == "https://show.example.test/episodes/1")
        let relative = try await client(xml: feed(item: "<link>/episodes/2?x=1</link>\(enclosure)")).load(sourceURL)
        #expect(relative.episodes[0].episodeLink?.absoluteString == "https://podcasts.example.test/episodes/2?x=1")
        let plainHTTP = try await client(xml: feed(item: "<link>http://show.example.test/3</link>\(enclosure)")).load(sourceURL)
        #expect(plainHTTP.episodes[0].episodeLink?.scheme == "http")
    }

    @Test func dropsUnsafeMissingAndSelfReferentialEpisodeLinks() async throws {
        let enclosure = #"<enclosure url="https://cdn.example.test/one.mp3" type="audio/mpeg" />"#
        let unusable = [
            "javascript:alert(1)", "file:///etc/passwd", "ftp://show.example.test/1", "data:text/html,hi",
            "https://user:secret@show.example.test/1", "https:///nohost", "not a url at all", "   ",
            "https://cdn.example.test/one.mp3", "https://podcasts.example.test/feed.xml#top",
            "/feed.xml", "https://show.example.test/" + String(repeating: "a", count: 2_100),
        ]
        for link in unusable {
            let result = try await client(xml: feed(item: "<link>\(link)</link>\(enclosure)")).load(sourceURL)
            #expect(result.episodes.count == 1, "\(link) must not cost the episode")
            #expect(result.episodes[0].episodeLink == nil, "\(link) is not a usable episode page")
        }
        let missing = try await client(xml: feed(item: enclosure)).load(sourceURL)
        #expect(missing.episodes[0].episodeLink == nil)
    }

    private func linkItem(_ n: Int, link: String) -> String {
        "<item><title>Episode \(n)</title><link>\(link)</link>"
            + #"<enclosure url="https://cdn.example.test/\#(n).mp3" type="audio/mpeg" /></item>"#
    }

    private func links(of result: LoadedPodcastFeed) -> [String: String?] {
        Dictionary(uniqueKeysWithValues: result.episodes.map { ($0.title, $0.episodeLink?.absoluteString) })
    }

    /// An over-long link costs the link, never the episode or the feed. Each case guards a different check:
    /// a root-relative link of 2,047 characters is within bounds as written and over the episode's 2,048
    /// once the feed's origin is added (checked after resolution), and a link past the 4,096-byte text
    /// limit that fails a feed is discarded, not fatal (checked on the raw text).
    @Test(arguments: [
        LongLink(label: "resolves past the episode limit", link: "/" + String(repeating: "a", count: 2_047)),
        LongLink(label: "past the text field limit",
                 link: "https://show.example.test/" + String(repeating: "b", count: 10_000)),
    ])
    func aLinkOverALengthLimitCostsOnlyThatLink(longLink: LongLink) async throws {
        let xml = "<rss><channel><title>Show</title>"
            + linkItem(1, link: longLink.link)
            + linkItem(2, link: "https://show.example.test/episodes/2") + "</channel></rss>"
        let found = links(of: try await client(xml: xml).load(sourceURL))
        #expect(found["Episode 1"] == .some(nil))
        #expect(found["Episode 2"] == "https://show.example.test/episodes/2")
    }

    @Test func atomLinksAndChannelLinksAreNotEpisodePages() async throws {
        let result = try await client(xml: """
        <rss xmlns:atom="http://www.w3.org/2005/Atom"><channel><title>Show</title>
          <link>https://show.example.test/</link><atom:link rel="self" href="https://podcasts.example.test/feed.xml" />
          <item><title>Episode</title><atom:link rel="alternate" href="https://show.example.test/atom-page" />
            <enclosure url="https://cdn.example.test/one.mp3" type="audio/mpeg" /></item>
        </channel></rss>
        """).load(sourceURL)
        #expect(result.episodes[0].episodeLink == nil)
    }

    /// A transcript is an optional extra. One bad entry must cost that entry
    /// and nothing else -- refusing the feed would cost every episode in it.
    @Test func skipsUnusableTranscriptEntriesWithoutFailingTheFeed() async throws {
        let result = try await client(xml: """
        <rss xmlns:podcast="https://podcastindex.org/namespace/1.0"><channel><title>Show</title>
          <item><title>Episode</title>
            <podcast:transcript url="http://cdn.example.test/insecure.vtt" type="text/vtt" />
            <podcast:transcript url="https://cdn.example.test/no-type.vtt" />
            <podcast:transcript url="not a url at all" type="text/vtt" />
            <podcast:transcript url="https://cdn.example.test/good.vtt" type="text/vtt" language="not valid!" />
            <podcast:transcript url="https://cdn.example.test/good.vtt" type="text/vtt" />
            <podcast:transcript url="https://cdn.example.test/good.vtt" type="text/vtt" />
            <enclosure url="https://cdn.example.test/one.mp3" type="audio/mpeg" />
          </item>
        </channel></rss>
        """).load(sourceURL)
        #expect(result.episodes.count == 1)
        let sources = result.episodes[0].transcriptSources
        #expect(sources.map(\.url.absoluteString) == ["https://cdn.example.test/good.vtt"],
                "insecure, typeless, unparseable, bad-language, and duplicate entries all drop")
    }

    @Test func boundsPublishedTranscriptsPerEpisode() async throws {
        let tags = (0..<20).map {
            "<podcast:transcript url=\"https://cdn.example.test/\($0).vtt\" type=\"text/vtt\" />"
        }.joined()
        let result = try await client(xml: """
        <rss xmlns:podcast="https://podcastindex.org/namespace/1.0"><channel><title>Show</title>
          <item><title>Episode</title>\(tags)<enclosure url="https://cdn.example.test/one.mp3" type="audio/mpeg" /></item>
        </channel></rss>
        """).load(sourceURL)
        #expect(result.episodes[0].transcriptSources.count == PodcastEpisode.maximumTranscriptSources)
    }

    @Test func reportsNoTimedSourceWhenOnlyProseIsPublished() async throws {
        let result = try await client(xml: """
        <rss xmlns:podcast="https://podcastindex.org/namespace/1.0"><channel><title>Show</title>
          <item><title>Episode</title>
            <podcast:transcript url="https://cdn.example.test/one.html" type="text/html" />
            <enclosure url="https://cdn.example.test/one.mp3" type="audio/mpeg" />
          </item>
        </channel></rss>
        """).load(sourceURL)
        #expect(result.episodes[0].transcriptSources.count == 1)
        #expect(result.episodes[0].timedTranscriptSource == nil,
                "a web page is words without a clock, so nothing may be synchronised from it")
    }

    @Test func acceptsOptionalFieldsAndLowercasesMediaType() async throws {
        let result = try await client(xml: "<rss><channel><title>Show</title><item><title>Episode</title><enclosure url=\"https://cdn.example.test/one.m4a\" type=\"AUDIO/X-M4A; charset=binary\" /></item></channel></rss>").load(sourceURL)
        #expect(result.feed.author == nil)
        #expect(result.episodes[0].rssGUID == nil)
        #expect(result.episodes[0].enclosureMediaType == "audio/x-m4a")
    }

    @Test func rejectsInitialAndFinalNonHTTPSURLs() async {
        await expect(.invalidURL) {
            try await PodcastFeedClient(loader: StubLoader(response: .init(url: self.sourceURL, statusCode: 200, data: Data()))).load(URL(string: "http://podcasts.example.test/feed.xml")!)
        }
        await expect(.invalidURL) { try await client(finalURL: URL(string: "http://podcasts.example.test/feed.xml")!).load(self.sourceURL) }
    }

    @Test func preservesRedirectDowngradeFailure() async {
        await expect(.redirectDowngrade) { try await PodcastFeedClient(loader: RedirectDowngradeLoader()).load(self.sourceURL) }
    }

    @Test func redirectsKeepTheSubscribedFeedAndEpisodeIDs() async throws {
        let redirectedURL = URL(string: "https://cdn.example.test/moved/feed.xml")!
        let result = try await client(
            xml: feed(item: "<guid>stable</guid><enclosure url=\"https://cdn.example.test/one.mp3\" type=\"audio/mpeg\" />"),
            finalURL: redirectedURL
        ).load(sourceURL)
        let expectedFeedID = try ItemID.derivePodcastFeed(from: sourceURL)
        #expect(result.feed.itemID == expectedFeedID)
        #expect(result.feed.canonicalURL == sourceURL)
        #expect(result.episodes[0].feedID == expectedFeedID)
        #expect(result.episodes[0].itemID == (try ItemID.derivePodcastEpisode(
            feedURL: sourceURL, rssGUID: "stable", enclosureURL: URL(string: "https://cdn.example.test/one.mp3")!
        )))
    }

    @Test func rejectsBadStatusAndOversizedResponses() async {
        await expect(.invalidResponse(503)) { try await client(status: 503).load(self.sourceURL) }
        await expect(.responseTooLarge) {
            try await PodcastFeedClient(loader: StubLoader(response: .init(url: self.sourceURL, statusCode: 200, data: Data(repeating: 0, count: PodcastFeedClient.maximumFeedBytes + 1)))).load(self.sourceURL)
        }
    }

    @Test func rejectsMalformedXMLAndExternalEntities() async {
        await expect(.malformedXML) { try await client(xml: "<rss><channel><title>broken</channel></rss>").load(self.sourceURL) }
        await expect(.externalEntity) { try await client(xml: "<!DOCTYPE rss [<!ENTITY xxe SYSTEM 'https://evil.example.test/a'>]><rss><channel><title>&xxe;</title></channel></rss>").load(self.sourceURL) }
        let longPrefix = "<!--\(String(repeating: "x", count: 65 * 1_024))-->"
        await expect(.externalEntity) {
            try await client(xml: "\(longPrefix)<!DOCTYPE rss [<!ENTITY xxe SYSTEM 'https://evil.example.test/a'>]><rss><channel><title>&xxe;</title></channel></rss>").load(self.sourceURL)
        }
        var utf16 = Data([0xFF, 0xFE])
        utf16.append("<!DOCTYPE rss [<!ENTITY xxe SYSTEM 'https://evil.example.test/a'>]><rss><channel><title>&xxe;</title></channel></rss>".data(using: .utf16LittleEndian)!)
        let utf16Document = utf16
        await expect(.externalEntity) { try await client(data: utf16Document).load(self.sourceURL) }
    }

    @Test func allowsEntitySyntaxInsideCommentsAndCDATA() async throws {
        let result = try await client(xml: "<rss><channel><!-- <!DOCTYPE example> --><description><![CDATA[<!ENTITY example SYSTEM 'https://example.test/a'>]]></description><title>Show</title></channel></rss>").load(sourceURL)
        #expect(result.feed.title == "Show")
    }

    @Test func rejectsInvalidEnclosures() async {
        await expect(.invalidMetadata("enclosure URL")) { try await client(xml: feed(item: "<enclosure url=\"http://cdn.example.test/one.mp3\" type=\"audio/mpeg\" />")).load(self.sourceURL) }
        await expect(.unsupportedEnclosureMediaType("video/mp4")) { try await client(xml: feed(item: "<enclosure url=\"https://cdn.example.test/one.mp4\" type=\"video/mp4\" />")).load(self.sourceURL) }
    }

    @Test func rejectsInvalidDurationsAsMetadata() async {
        for duration in ["0", "-5", "nan", "inf", "10::20"] {
            await expect(.invalidMetadata("episode duration")) {
                try await client(xml: feed(item: "<itunes:duration>\(duration)</itunes:duration><enclosure url=\"https://cdn.example.test/one.mp3\" type=\"audio/mpeg\" />")).load(self.sourceURL)
            }
        }
    }

    @Test func mapsDomainValidationFailuresToInvalidMetadata() async {
        let path = String(repeating: "a", count: 4_100)
        await expectInvalidMetadata {
            try await client(xml: feed(item: "<enclosure url=\"https://cdn.example.test/\(path)\" type=\"audio/mpeg\" />")).load(self.sourceURL)
        }
    }

    /// Cover art advertised over plain HTTP is upgraded to HTTPS rather than
    /// dropped. Real feeds do this -- Mac Power Users did in the 2026-08-31
    /// import survey, and its row was the only one showing the placeholder
    /// microphone -- and the same host serves the same bytes over TLS. Only the
    /// scheme changes; the insecure URL is never what gets kept or fetched.
    @Test func upgradesPlainHTTPArtworkToHTTPS() async throws {
        let channel = try await client(xml: "<rss xmlns:itunes=\"http://www.itunes.com/dtds/podcast-1.0.dtd\"><channel><title>Show</title><itunes:image href=\"http://images.example.test/show.jpg?v=2\" /><item><title>Episode</title><enclosure url=\"https://cdn.example.test/one.mp3\" type=\"audio/mpeg\" /></item></channel></rss>").load(sourceURL)
        #expect(channel.feed.artworkURL?.absoluteString == "https://images.example.test/show.jpg?v=2")
        #expect(channel.episodes.count == 1)

        let episode = try await client(xml: feed(item: "<itunes:image href=\"http://images.example.test/episode.jpg\" /><enclosure url=\"https://cdn.example.test/one.mp3\" type=\"audio/mpeg\" />")).load(sourceURL)
        #expect(episode.episodes.count == 1)
        #expect(episode.episodes[0].artworkURL?.absoluteString == "https://images.example.test/episode.jpg")
    }

    /// A scheme that is neither HTTP nor HTTPS is still dropped, and so is one
    /// carrying credentials. Upgrading the scheme is a narrow allowance for
    /// plain-HTTP cover art, not a general "fetch whatever the feed says".
    @Test func dropsArtworkThatIsNotUpgradeableHTTP() async throws {
        let ftp = try await client(xml: "<rss xmlns:itunes=\"http://www.itunes.com/dtds/podcast-1.0.dtd\"><channel><title>Show</title><itunes:image href=\"ftp://images.example.test/show.jpg\" /><item><title>Episode</title><enclosure url=\"https://cdn.example.test/one.mp3\" type=\"audio/mpeg\" /></item></channel></rss>").load(sourceURL)
        #expect(ftp.feed.artworkURL == nil)
        #expect(ftp.episodes.count == 1)

        let credentialed = try await client(xml: "<rss xmlns:itunes=\"http://www.itunes.com/dtds/podcast-1.0.dtd\"><channel><title>Show</title><itunes:image href=\"http://user:pass@images.example.test/show.jpg\" /><item><title>Episode</title><enclosure url=\"https://cdn.example.test/one.mp3\" type=\"audio/mpeg\" /></item></channel></rss>").load(sourceURL)
        #expect(credentialed.feed.artworkURL == nil)
    }

    /// A feed longer than the episode ceiling is truncated to its newest
    /// episodes and reports the drop; it is never rejected outright. Two of the
    /// listener's 29 subscribed feeds exceeded the ceiling in the 2026-08-31
    /// survey, and rejecting them lost the entire podcast.
    @Test func keepsNewestEpisodesWhenAFeedExceedsTheCeiling() async throws {
        let overflow = 3
        let total = PodcastFeedClient.maximumEpisodeCount + overflow
        // Oldest first, so a client that merely takes the first N keeps the
        // wrong end of the feed and this test fails.
        let items = (0..<total).map { index in
            let published = Date(timeIntervalSince1970: 1_700_000_000 + Double(index) * 3_600)
            return "<item><title>Episode \(index)</title><guid>guid-\(index)</guid>"
                + "<pubDate>\(Self.rfc822.string(from: published))</pubDate>"
                + "<enclosure url=\"https://cdn.example.test/\(index).mp3\" type=\"audio/mpeg\" /></item>"
        }.joined()
        let result = try await client(xml: "<rss><channel><title>Show</title>\(items)</channel></rss>").load(sourceURL)

        #expect(result.episodes.count == PodcastFeedClient.maximumEpisodeCount)
        #expect(result.droppedEpisodeCount == overflow)
        #expect(result.episodes.first?.rssGUID == "guid-\(overflow)")
        #expect(result.episodes.last?.rssGUID == "guid-\(total - 1)")
        // Feed order survives truncation.
        let published = result.episodes.compactMap(\.publishedTime?.date)
        #expect(published == published.sorted())
    }

    @Test func overflowingFeedMatchesEquivalentSmallFeedEpisodesAndNotes() async throws {
        let overflow = 5
        let total = PodcastFeedClient.maximumEpisodeCount + overflow
        let itemXML: (Int) -> String = { index in
            let published = Date(timeIntervalSince1970: 1_700_000_000 + Double(index) * 3_600)
            let notesXML = index.isMultiple(of: 2)
                ? "<description><![CDATA[<p>Summary \(index)</p>]]></description>"
                  + "<content:encoded><![CDATA[<p>Full &amp; detailed notes \(index) with <a href=\"https://example.test/\(index)\">link</a></p>]]></content:encoded>"
                : "<description>Plain notes \(index)</description>"
            return "<item><title>Episode \(index)</title><guid>guid-\(index)</guid>"
                + "<pubDate>\(Self.rfc822.string(from: published))</pubDate>"
                + notesXML
                + "<enclosure url=\"https://cdn.example.test/\(index).mp3\" type=\"audio/mpeg\" /></item>"
        }
        let allItems = (0..<total).map(itemXML).joined()
        // A few kept episodes, both note shapes and both ends of the kept range, parsed with nothing dropped.
        let sampled = [overflow, overflow + 1, total - 1]
        let sampledItems = sampled.map(itemXML).joined()
        let ns = #"xmlns:content="http://purl.org/rss/1.0/modules/content/""#

        let largeResult = try await client(xml: "<rss \(ns)><channel><title>Show</title>\(allItems)</channel></rss>").load(sourceURL)
        let smallResult = try await client(xml: "<rss \(ns)><channel><title>Show</title>\(sampledItems)</channel></rss>").load(sourceURL)

        #expect(largeResult.droppedEpisodeCount == overflow)
        #expect(smallResult.droppedEpisodeCount == 0)
        #expect(smallResult.episodes.count == sampled.count)
        #expect(smallResult.episodes.allSatisfy { $0.notes != nil }, "every sampled item carries notes")
        let keptSample = largeResult.episodes.filter { episode in
            smallResult.episodes.contains { $0.itemID == episode.itemID }
        }
        #expect(keptSample == smallResult.episodes)
    }

    /// An undated episode cannot claim to be recent, so it yields to every dated
    /// episode when the ceiling forces a choice.
    @Test func undatedEpisodesLoseToDatedOnesAtTheCeiling() async throws {
        let dated = (0..<PodcastFeedClient.maximumEpisodeCount).map { index in
            "<item><title>Dated \(index)</title><guid>dated-\(index)</guid>"
                + "<pubDate>\(Self.rfc822.string(from: Date(timeIntervalSince1970: 1_700_000_000 + Double(index))))</pubDate>"
                + "<enclosure url=\"https://cdn.example.test/d\(index).mp3\" type=\"audio/mpeg\" /></item>"
        }.joined()
        let undated = "<item><title>Undated</title><guid>undated</guid>"
            + "<enclosure url=\"https://cdn.example.test/u.mp3\" type=\"audio/mpeg\" /></item>"
        let result = try await client(xml: "<rss><channel><title>Show</title>\(undated)\(dated)</channel></rss>").load(sourceURL)

        #expect(result.droppedEpisodeCount == 1)
        #expect(!result.episodes.contains { $0.rssGUID == "undated" })
    }

    /// A feed that lists one episode twice -- a stitched duplicate item, a
    /// re-upload that keeps its GUID -- must contribute that episode once, at
    /// its first publisher position. Two episodes for one canonical ID would
    /// otherwise cost two admission slots, two download claims, and two places
    /// under the episode ceiling.
    @Test func collapsesRepeatedCanonicalItemIDsAtTheFirstPublisherPosition() async throws {
        let items = """
        <item><title>First spelling</title><guid>duplicate-guid</guid><enclosure url="https://cdn.example.test/one.mp3" type="audio/mpeg" /></item>
        <item><title>Second spelling</title><guid>duplicate-guid</guid><enclosure url="https://cdn.example.test/one.mp3" type="audio/mpeg" /></item>
        <item><title>Another episode</title><guid>other-guid</guid><enclosure url="https://cdn.example.test/two.mp3" type="audio/mpeg" /></item>
        """
        let result = try await client(xml: "<rss><channel><title>Show</title>\(items)</channel></rss>").load(sourceURL)
        let duplicated = try ItemID.derivePodcastEpisode(
            feedURL: sourceURL, rssGUID: "duplicate-guid",
            enclosureURL: URL(string: "https://cdn.example.test/one.mp3")!
        )
        let distinct = try ItemID.derivePodcastEpisode(
            feedURL: sourceURL, rssGUID: "other-guid",
            enclosureURL: URL(string: "https://cdn.example.test/two.mp3")!
        )
        #expect(result.episodes.map(\.itemID) == [duplicated, distinct])
        #expect(result.episodes.first?.title == "First spelling", "the first publisher position wins")
        #expect(result.droppedEpisodeCount == 0, "a repeated source ID is not a dropped episode")
    }

    /// Distinct GUIDs keep distinct identities even when every other field
    /// matches. Metadata is not association proof, so the parser must not fold
    /// a re-release under a new GUID into the episode it resembles.
    @Test func keepsDistinctGUIDTwinsAsSeparateEpisodes() async throws {
        let items = """
        <item><title>Same words</title><guid>twin-one</guid><pubDate>Tue, 14 Nov 2023 22:13:20 GMT</pubDate><duration>01:00:00</duration><enclosure url="https://cdn.example.test/one.mp3" type="audio/mpeg" /></item>
        <item><title>Same words</title><guid>twin-two</guid><pubDate>Tue, 14 Nov 2023 22:13:20 GMT</pubDate><duration>01:00:00</duration><enclosure url="https://cdn.example.test/two.mp3" type="audio/mpeg" /></item>
        """
        let result = try await client(xml: "<rss><channel><title>Show</title>\(items)</channel></rss>").load(sourceURL)
        #expect(result.episodes.count == 2)
        #expect(Set(result.episodes.map(\.itemID)).count == 2)
        #expect(result.episodes.compactMap(\.durationSeconds) == [3_600, 3_600])
    }

    private static let rfc822: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter
    }()

    @Test func mapsTaskCancellationToTypedCancellation() async {
        let task = Task {
            try await PodcastFeedClient(loader: WaitingLoader()).load(sourceURL)
        }
        task.cancel()
        await expect(.cancelled) { _ = try await task.value }
    }

    private func client(xml: String = "<rss><channel><title>Show</title></channel></rss>", status: Int = 200, finalURL: URL? = nil) -> PodcastFeedClient {
        client(data: Data(xml.utf8), status: status, finalURL: finalURL)
    }

    private func client(data: Data, status: Int = 200, finalURL: URL? = nil) -> PodcastFeedClient {
        PodcastFeedClient(loader: StubLoader(response: .init(url: finalURL ?? sourceURL, statusCode: status, data: data)), now: { fixedNow })
    }

    private func feed(item: String) -> String { "<rss><channel><title>Show</title><item><title>Episode</title>\(item)</item></channel></rss>" }

    private func expect<T: Sendable>(_ expected: PodcastFeedClientError, _ operation: @escaping @Sendable () async throws -> T) async {
        do { _ = try await operation(); Issue.record("Expected \(expected)") }
        catch let error as PodcastFeedClientError { #expect(error == expected) }
        catch { Issue.record("Unexpected error: \(error)") }
    }

    private func expectInvalidMetadata<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async {
        do { _ = try await operation(); Issue.record("Expected invalid metadata") }
        catch PodcastFeedClientError.invalidMetadata { }
        catch { Issue.record("Unexpected error: \(error)") }
    }
}

private struct StubLoader: PodcastFeedLoading {
    let response: PodcastFeedHTTPResponse
    func load(_ url: URL, maximumBytes: Int) async throws -> PodcastFeedHTTPResponse { response }
}

private struct WaitingLoader: PodcastFeedLoading {
    func load(_ url: URL, maximumBytes: Int) async throws -> PodcastFeedHTTPResponse {
        try await Task.sleep(for: .seconds(10))
        return PodcastFeedHTTPResponse(url: url, statusCode: 200, data: Data())
    }
}

private struct RedirectDowngradeLoader: PodcastFeedLoading {
    func load(_ url: URL, maximumBytes: Int) async throws -> PodcastFeedHTTPResponse {
        throw PodcastFeedClientError.redirectDowngrade
    }
}

struct LongLink: Sendable, CustomTestStringConvertible {
    let label: String
    let link: String
    var testDescription: String { label }
}

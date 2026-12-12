import CryptoKit
import Foundation
import XCTest
import WiltedDomain

final class CloudIdentityTests: XCTestCase {
    private enum FixtureParseError: Error {
        case unsafeXML
        case malformedXML
    }

    private struct RSSItem {
        let guid: String?
        let enclosureURL: String
        let duration: String?
        let namespacedDurationCount: Int
    }

    private final class RSSItemParser: NSObject, XMLParserDelegate {
        private(set) var guid: String?
        private(set) var enclosureURL: String?
        private(set) var duration: String?
        private(set) var namespacedDurationCount = 0
        private var activeText: String?
        private var activeElement: String?

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            if elementName == "enclosure" { enclosureURL = attributeDict["url"] }
            if elementName == "guid" || elementName == "duration" {
                activeElement = elementName
                activeText = ""
            }
            if elementName == "duration", namespaceURI == "http://www.itunes.com/dtds/podcast-1.0.dtd" {
                namespacedDurationCount += 1
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            activeText?.append(string)
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            guard activeElement == elementName, let activeText else { return }
            if elementName == "guid" { guid = activeText }
            if elementName == "duration" { duration = activeText }
            self.activeElement = nil
            self.activeText = nil
        }
    }

    func testSharedRSSVectorsMatchItemIDAndVerifiedAudioRevision() throws {
        let fixture = try loadFixture()
        let input = try object(fixture["input"], "input")
        let expected = try object(fixture["expected"], "expected")
        let vectors = try array(input["identityVectors"], "input.identityVectors")
        let expectedVectors = try array(expected["identityVectors"], "expected.identityVectors")
        XCTAssertEqual(vectors.count, expectedVectors.count)

        var derived: [String: (feed: ItemID, episode: ItemID, enclosure: URL)] = [:]
        for (rawVector, rawExpected) in zip(vectors, expectedVectors) {
            let vector = try object(rawVector, "identity vector")
            let output = try object(rawExpected, "expected identity vector")
            let name = try string(vector["name"], "identity vector name")
            XCTAssertEqual(name, try string(output["name"], "expected identity name"))
            let rss = try parseSyntheticItem(try string(vector["xml"], "\(name).xml"))
            let feedURL = try XCTUnwrap(URL(string: string(vector["feedURL"], "\(name).feedURL")))
            let enclosure = try XCTUnwrap(URL(string: rss.enclosureURL))
            let canonicalFeedURL = try ItemID.canonicalURL(feedURL)
            let feedID = try ItemID.derivePodcastFeed(from: feedURL)
            let episodeID = try ItemID.derivePodcastEpisode(
                feedURL: feedURL,
                rssGUID: rss.guid,
                enclosureURL: enclosure
            )

            XCTAssertEqual(canonicalFeedURL.absoluteString, try string(output["canonicalFeedURL"], "canonicalFeedURL"))
            XCTAssertEqual(feedID.rawValue, try string(output["feedID"], "feedID"))
            XCTAssertEqual(episodeID.rawValue, try string(output["itemID"], "itemID"))
            XCTAssertEqual(
                try ItemID.canonicalURL(enclosure).absoluteString,
                try string(output["canonicalEnclosureURL"], "canonicalEnclosureURL")
            )
            let normalizedGUID = rss.guid.map {
                $0.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            XCTAssertEqual(normalizedGUID, output["normalizedGUID"] as? String)
            if name == "guid-canonical" || name == "guid-churn" || name == "guid-other-feed" || name == "query-changed" {
                XCTAssertEqual(rss.namespacedDurationCount, 1, "RSS namespace prefix must not affect the fixture parser")
                XCTAssertEqual(rss.duration?.trimmingCharacters(in: .whitespacesAndNewlines), "42")
            }
            derived[name] = (feedID, episodeID, enclosure)
        }

        XCTAssertEqual(derived["guid-canonical"]?.feed, derived["guid-churn"]?.feed)
        XCTAssertEqual(derived["guid-canonical"]?.episode, derived["guid-churn"]?.episode)
        XCTAssertNotEqual(derived["guid-canonical"]?.episode, derived["guid-other-feed"]?.episode)
        XCTAssertNotEqual(derived["fallback-one"]?.episode, derived["fallback-churn"]?.episode)
        XCTAssertNotEqual(derived["guid-canonical"]?.feed, derived["query-changed"]?.feed)
        XCTAssertNotEqual(derived["guid-canonical"]?.episode, derived["query-changed"]?.episode)

        let namespace = try object(expected["namespace"], "expected.namespace")
        let articleURL = try XCTUnwrap(URL(string: string(input["articleFeedURL"], "articleFeedURL")))
        let articleFeedID = try ItemID.articleFeed(canonicalFeedURL: articleURL)
        let podcastFeedID = try ItemID.derivePodcastFeed(from: articleURL)
        let articleEnclosureID = try ItemID.derive(from: derived["guid-canonical"]!.enclosure)
        XCTAssertEqual(articleFeedID.rawValue, try string(namespace["articleFeedID"], "articleFeedID"))
        XCTAssertEqual(podcastFeedID.rawValue, try string(namespace["podcastFeedID"], "podcastFeedID"))
        XCTAssertEqual(articleEnclosureID.rawValue, try string(namespace["articleEnclosureID"], "articleEnclosureID"))
        XCTAssertNotEqual(articleFeedID, podcastFeedID)

        let mediaInput = try object(input["mediaExamples"], "input.mediaExamples")
        let mediaExpected = try object(expected["mediaExamples"], "expected.mediaExamples")
        let primaryHash = try string(try object(mediaExpected["primary"], "primary")["contentHash"], "primary.contentHash")
        for name in ["primary", "changed"] {
            let sample = try object(mediaInput[name], "\(name).media")
            let result = try object(mediaExpected[name], "\(name).expected")
            let bytes = Data(try string(sample["utf8"], "\(name).utf8").utf8)
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            let contentHash = "sha256:\(digest)"
            let revisionID = try RevisionID.derive(
                podcastDownloadedAudioItemID: derived["guid-canonical"]!.episode,
                contentHash: contentHash
            )
            XCTAssertEqual(bytes.count, try integer(result["byteCount"], "\(name).byteCount"))
            XCTAssertEqual(contentHash, try string(result["contentHash"], "\(name).contentHash"))
            XCTAssertEqual(revisionID.rawValue, try string(result["revisionID"], "\(name).revisionID"))
            let revision = try AudioRevision(
                itemID: derived["guid-canonical"]!.episode,
                revisionID: revisionID,
                durationSeconds: 42,
                byteCount: Int64(bytes.count),
                contentHash: contentHash,
                mediaType: "audio/mpeg",
                createdAt: try Timestamp(iso8601: "2026-12-01T00:00:00Z"),
                schemaVersion: 1
            )
            XCTAssertEqual(revision.readiness, .ready)
            XCTAssertEqual(revision.itemID, derived["guid-canonical"]!.episode)
            XCTAssertEqual(revision.byteCount, Int64(bytes.count))
            let range = try object(result["range"], "\(name).range")
            let start = try integer(range["start"], "range.start")
            let end = try integer(range["end"], "range.end")
            XCTAssertEqual(bytes.subdata(in: start..<(end + 1)).base64EncodedString(), try string(range["base64"], "range.base64"))
        }
        let legacyRevision = try RevisionID.derive(downloadedAudioContentHash: primaryHash)
        XCTAssertNotEqual(legacyRevision.rawValue, try string(try object(mediaExpected["primary"], "primary")["revisionID"], "primary.revisionID"))
        XCTAssertNotEqual(
            try RevisionID.derive(
                podcastDownloadedAudioItemID: derived["guid-other-feed"]!.episode,
                contentHash: primaryHash
            ),
            try RevisionID.derive(podcastDownloadedAudioItemID: derived["guid-canonical"]!.episode, contentHash: primaryHash)
        )
    }

    func testCatalogLabelAndCueExamplesAreDeterministic() throws {
        let fixture = try loadFixture()
        let input = try object(fixture["input"], "input")
        let expected = try object(fixture["expected"], "expected")
        let catalog = try object(input["catalog"], "catalog")
        let advanced = try object(catalog["advanced"], "catalog.advanced")
        let expectedCatalog = try object(expected["catalog"], "expected.catalog")
        XCTAssertEqual(advanced["title"] as? String, expectedCatalog["title"] as? String)
        XCTAssertEqual(advanced["label"] as? String, expectedCatalog["label"] as? String)
        let cues = try array(advanced["cues"], "catalog.advanced.cues")
        let expectedCues = try array(expectedCatalog["cues"], "expected catalog cues")
        XCTAssertEqual(cues.count, expectedCues.count)
        for (rawCue, rawExpectedCue) in zip(cues, expectedCues) {
            let cue = try object(rawCue, "cue")
            let expectedCue = try object(rawExpectedCue, "expected cue")
            XCTAssertEqual(cue["startSeconds"] as? Double, expectedCue["startSeconds"] as? Double)
            XCTAssertEqual(cue["endSeconds"] as? Double, expectedCue["endSeconds"] as? Double)
            XCTAssertEqual(cue["text"] as? String, expectedCue["text"] as? String)
        }
        let labels = try array(input["labelExamples"], "labelExamples")
        let expectedLabels = try array(expected["labelExamples"], "expected labelExamples")
        XCTAssertEqual(labels.count, expectedLabels.count)
        for (rawInput, rawExpected) in zip(labels, expectedLabels) {
            let inputLabel = try object(rawInput, "label example")
            let expectedLabel = try object(rawExpected, "expected label example")
            XCTAssertEqual(inputLabel["state"] as? String, expectedLabel["state"] as? String)
        }
        XCTAssertEqual(try string(object(expectedLabels[0], "ready label")["label"], "ready label"), "Ready")
        XCTAssertEqual(try string(object(expectedLabels[1], "preparing label")["label"], "preparing label"), "Preparing")
    }

    private func loadFixture() throws -> [String: Any] {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let path = root.appendingPathComponent("contracts/fixtures/cloud-parity.json")
        return try object(JSONSerialization.jsonObject(with: Data(contentsOf: path)), "cloud-parity.json")
    }

    private func parseSyntheticItem(_ xml: String) throws -> RSSItem {
        let upper = xml.uppercased()
        guard xml.utf8.count <= 32_768,
              !upper.contains("<!DOCTYPE"),
              !upper.contains("<!ENTITY"),
              xml.hasPrefix("<rss") else {
            XCTFail("fixture XML must be a bounded synthetic RSS document")
            throw FixtureParseError.unsafeXML
        }
        let parser = XMLParser(data: Data(xml.utf8))
        let delegate = RSSItemParser()
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = delegate
        guard parser.parse() else {
            XCTFail("synthetic RSS fixture should parse: \(parser.parserError?.localizedDescription ?? "unknown")")
            throw FixtureParseError.malformedXML
        }
        return try RSSItem(
            guid: delegate.guid,
            enclosureURL: XCTUnwrap(delegate.enclosureURL),
            duration: delegate.duration,
            namespacedDurationCount: delegate.namespacedDurationCount
        )
    }

    private func object(_ value: Any?, _ path: String) throws -> [String: Any] {
        try XCTUnwrap(value as? [String: Any], "\(path) must be an object")
    }

    private func array(_ value: Any?, _ path: String) throws -> [Any] {
        try XCTUnwrap(value as? [Any], "\(path) must be an array")
    }

    private func string(_ value: Any?, _ path: String) throws -> String {
        let result = try XCTUnwrap(value as? String, "\(path) must be a string")
        XCTAssertFalse(result.isEmpty, "\(path) must not be empty")
        return result
    }

    private func integer(_ value: Any?, _ path: String) throws -> Int {
        try XCTUnwrap(value as? Int, "\(path) must be an integer")
    }
}

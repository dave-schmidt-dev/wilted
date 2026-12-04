import Foundation
import XCTest
@testable import WiltedLibrary

final class VoiceShowMatcherTests: XCTestCase {
    // MARK: - Normalization Tests

    /// Every `normalize` input and its expected output. Each case names its input in its failure message,
    /// and a failing case does not stop the others.
    func testNormalizeLowercasesAndStripsAccentsAndPunctuation() {
        let cases: [(input: String, expected: String)] = [
            // Case, accents and punctuation.
            ("Café Society!", "cafe society"),
            ("cafe society", "cafe society"),
            // A leading article is dropped.
            ("The Daily", "daily"),
            ("the daily", "daily"),
            ("Daily", "daily"),
            // A later article, and words that merely start with "the", stay.
            ("Theater of the Mind", "theater of the mind"),
            ("Into the Wild", "into the wild"),
            // Runs of spaces collapse; blank input is empty.
            ("  The   Tech   Crunch   ", "tech crunch"),
            ("", ""),
            ("   ", ""),
        ]
        for (input, expected) in cases {
            XCTAssertEqual(VoiceShowMatcher.normalize(input), expected, "normalize(\"\(input)\")")
        }
    }

    // MARK: - Match Tier Tests

    /// Spoken name against one title: the space-free tier ("tech crunch daily" vs "TechCrunch Daily") and
    /// the fuzzy tier ("dailey" vs "Daily"). Each case names its spoken name in its failure message.
    func testMatchEqualNormalizedSpacesRemoved() {
        let cases: [(spoken: String, title: String)] = [
            ("tech crunch daily", "TechCrunch Daily"),
            ("tech crunch dailey", "TechCrunch Daily"),
        ]
        for (spoken, title) in cases {
            XCTAssertEqual(VoiceShowMatcher.match(spoken, among: [title]), .match(title), "spoken \"\(spoken)\"")
        }
    }

    func testMatchContainsTier() {
        // "techcrunch daily" vs "TechCrunch Daily Crunch" (contains tier)
        let result = VoiceShowMatcher.match("techcrunch daily", among: ["TechCrunch Daily Crunch"])
        XCTAssertEqual(result, .match("TechCrunch Daily Crunch"))

        // Reverse containment: spoken contains title
        let reverseResult = VoiceShowMatcher.match("TechCrunch Daily Crunch", among: ["TechCrunch Daily"])
        XCTAssertEqual(reverseResult, .match("TechCrunch Daily"))

        // Shorter side under 4 letters does not qualify for contains tier
        let shortResult = VoiceShowMatcher.match("car", among: ["Scary Stories"])
        XCTAssertEqual(shortResult, .none)

        // Four letters inside a longer word never qualify: only whole-word runs do
        let fourLetterResult = VoiceShowMatcher.match("scar", among: ["Scary Stories"])
        XCTAssertEqual(fourLetterResult, .none)

        // Four letters that are a whole word of the title do
        XCTAssertEqual(VoiceShowMatcher.match("scary", among: ["Scary Stories"]), .match("Scary Stories"))
    }

    func testMatchLeadingArticleDrop() {
        // "the daily" vs "Daily"
        let result = VoiceShowMatcher.match("the daily", among: ["Daily"])
        XCTAssertEqual(result, .match("Daily"))

        let reverse = VoiceShowMatcher.match("daily", among: ["The Daily"])
        XCTAssertEqual(reverse, .match("The Daily"))
    }

    func testMatchPunctuationAndAccents() {
        // "Café Society!" vs "cafe society"
        let result = VoiceShowMatcher.match("cafe society", among: ["Café Society!"])
        XCTAssertEqual(result, .match("Café Society!"))

        let spokenWithPunct = VoiceShowMatcher.match("Café Society!", among: ["cafe society"])
        XCTAssertEqual(spokenWithPunct, .match("cafe society"))
    }

    func testMatchWordSubsetTier() {
        // Spoken words are subset of title words, but title does not contain spoken as space-free substring
        let result = VoiceShowMatcher.match("planet school", among: ["Planet Money Summer School"])
        XCTAssertEqual(result, .match("Planet Money Summer School"))

        let dailyNewsResult = VoiceShowMatcher.match("daily show", among: ["The Daily News Show"])
        XCTAssertEqual(dailyNewsResult, .match("The Daily News Show"))
    }

    func testMatchNoMatch() {
        let result = VoiceShowMatcher.match("xyz", among: ["TechCrunch Daily"])
        XCTAssertEqual(result, .none)

        let emptyTitles = VoiceShowMatcher.match("TechCrunch", among: [])
        XCTAssertEqual(emptyTitles, .none)
    }

    func testMatchAmbiguousWhenTwoDistinctTitlesTie() {
        let result = VoiceShowMatcher.match("techcrunch", among: ["TechCrunch Daily", "TechCrunch Weekly"])
        XCTAssertEqual(result, .ambiguous(["TechCrunch Daily", "TechCrunch Weekly"]))
    }

    func testMatchDuplicateTitlesCountOnce() {
        // Identical duplicate titles
        let identical = VoiceShowMatcher.match("tech crunch daily", among: ["TechCrunch Daily", "TechCrunch Daily"])
        XCTAssertEqual(identical, .match("TechCrunch Daily"))

        // Titles that differ only in case are the same feed
        let caseDuplicates = VoiceShowMatcher.match(
            "tech crunch daily", among: ["TechCrunch Daily", "techcrunch daily"])
        XCTAssertEqual(caseDuplicates, .match("TechCrunch Daily"))

        // Titles that differ beyond case are distinct feeds, so the match is ambiguous
        let distinct = VoiceShowMatcher.match(
            "tech crunch daily", among: ["TechCrunch Daily", "The TechCrunch Daily!"])
        XCTAssertEqual(distinct, .ambiguous(["TechCrunch Daily", "The TechCrunch Daily!"]))
    }

    func testMatchEmptySpokenNameIsNone() {
        XCTAssertEqual(VoiceShowMatcher.match("", among: ["TechCrunch Daily"]), .none)
        XCTAssertEqual(VoiceShowMatcher.match("   ", among: ["TechCrunch Daily"]), .none)
        XCTAssertEqual(VoiceShowMatcher.match("The", among: ["TechCrunch Daily"]), .none)
        XCTAssertEqual(VoiceShowMatcher.match("!!!", among: ["TechCrunch Daily"]), .none)
    }

    func testAWordInsideAnotherWordNeverMatches() {
        XCTAssertEqual(VoiceShowMatcher.match("Science", among: ["Conscience"]), .none)
    }

    func testFeedsThatNormalizeAlikeStaySeparate() {
        let titles = ["The Daily", "Daily"]
        XCTAssertEqual(VoiceShowMatcher.match("The Daily", among: titles), .match("The Daily"))
        XCTAssertEqual(VoiceShowMatcher.match("daily", among: titles), .match("Daily"))
    }
}


import Testing
@testable import WiltedProducer

@Suite("HTML plain text")
struct HTMLPlainTextTests {
    @Test func convertsMixedHTMLSampleDeterministically() {
        let html = """
        <Style>.x { color: red; }</Style>
        <!-- hidden comment -->
        <h2>Episode&nbsp;Notes</h2>
        <p>Welcome &amp; enjoy&#8217;s &#x201C;show&#x201D;&mdash;with<br/>line break.</p>
        <ul>
          <li>Read <a href="https://example.com/a">Article A</a></li>
          <li>Visit <a href='https://example.com/b'>Site   B</a></li>
          <li>Sponsor: <a href="https://www.sponsor.example/deal/">sponsor.example/deal</a></li>
        </ul>
        <blockquote>Quote\u{00A0}\u{00A0}here</blockquote>
        <script>console.log('ignore')</script>
        """
        let expected = """
        Episode Notes

        Welcome & enjoy’s “show”—with
        line break.

        - Read Article A (https://example.com/a)
        - Visit Site B (https://example.com/b)
        - Sponsor: sponsor.example/deal

        Quote here
        """
        #expect(plainText(fromHTML: html) == expected)
    }

    @Test func preservesPlainTextWithoutTagsOrEntitiesExceptWhitespaceRules() {
        let alreadyClean = "Plain notes with no tags or entities.\n\nSecond paragraph."
        #expect(plainText(fromHTML: alreadyClean) == alreadyClean)

        let whitespaceHeavy = "  First\t\tline\u{00A0}here  \n\n\n  Second line  \n"
        #expect(plainText(fromHTML: whitespaceHeavy) == "First line here\n\nSecond line")

        let duplicateLink = "Visit example.com (https://www.example.com/) today."
        #expect(plainText(fromHTML: duplicateLink) == "Visit example.com today.")
    }

    @Test func dropsOnlyAnAddressRepeatedRightAfterItself() {
        let cases = [
            ("a.com (a.com) and b.com (https://b.com)", "a.com and b.com"),
            ("see:Example.com (https://www.example.com/ )", "see:Example.com"),
            ("https://a.com/x (https://a.com/x)", "https://a.com/x"),
            ("Read more (https://a.com/x)", "Read more (https://a.com/x)"),
            ("a.com (a.com", "a.com (a.com"),
            ("a (b (b) c", "a (b c"),
            ("caf\u{E9}.fr \u{1F96C} a.com (a.com)", "caf\u{E9}.fr \u{1F96C} a.com"),
        ]
        for (input, expected) in cases { #expect(plainText(fromHTML: input) == expected) }
    }

    /// Long tracking addresses once made one feed's notes take over a minute to clean.
    @Test func longAddressesAreCleanedWithoutRescanningThem() {
        let address = "https://example.com/" + String(repeating: "a1b2c3d4", count: 750)
        let notes = (0..<8).map { "Sponsor \($0) (\(address)\($0))" }.joined(separator: "\n")
        let started = ContinuousClock.now
        #expect(plainText(fromHTML: notes) == notes)
        #expect(ContinuousClock.now - started < .seconds(5))
    }
}

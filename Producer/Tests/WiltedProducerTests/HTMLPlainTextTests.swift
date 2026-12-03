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
}

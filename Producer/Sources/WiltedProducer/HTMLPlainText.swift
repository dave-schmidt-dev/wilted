import Foundation
import WiltedDomain

/// Raw HTML candidates longer than this are prefixed before running regex passes.
///
/// Show notes are ultimately truncated to `PodcastEpisode.maximumNotesLength` (32,768 characters)
/// and `PodcastFeedXMLParser` caps captured notes at 65,536 bytes, so inputs under 4× that ceiling
/// (131,072 characters) are processed untouched with identical output, while multi-megabyte inputs
/// passed directly cannot burn CPU across a dozen regex passes.
let maximumHTMLPlainTextInputCharacters = PodcastEpisode.maximumNotesLength * 4

private enum HTMLPlainTextRegex {
    static let scriptOrStyle = compile(#"<\s*(script|style)[^>]*>[\s\S]*?<\s*/\s*\1\s*>"#)
    static let comment = compile(#"<!--[\s\S]*?-->"#)
    static let doubleQuotedLink = compile(#"<\s*a\b[^>]*\bhref\s*=\s*"([^"]*)"[^>]*>([\s\S]*?)<\s*/\s*a\s*>"#)
    static let singleQuotedLink = compile(#"<\s*a\b[^>]*\bhref\s*=\s*'([^']*)'[^>]*>([\s\S]*?)<\s*/\s*a\s*>"#)
    static let lineBreak = compile(#"<\s*br\s*/?\s*>"#)
    static let listItemOpen = compile(#"<\s*li\b[^>]*>"#)
    static let listItemClose = compile(#"<\s*/\s*li\s*>"#)
    static let blockClose = compile(#"<\s*/\s*(p|div|ul|ol|h[1-6]|tr|blockquote|pre|table)\s*>"#)
    static let blockOpen = compile(#"<\s*(p|div|h[1-6]|tr|blockquote|pre|table)\b[^>]*>"#)
    static let anyTag = compile(#"<[^>]+>"#)
    static let duplicateLinkText = compile(#"(\S+) \(\s*(https?://)?(www\.)?\1/?\s*\)"#)
    /// A " (" with, in group 1, everything a repeated address after it could occupy: optional
    /// spaces, one unbroken run (group 2), optional spaces and a closing parenthesis.
    static let parenthesizedRun = compile(#" \((?=(\s*(\S+)\s*\)?))"#)
    // ICU spells a code point `\x{...}`; Swift's `\u{...}` is not a regex
    // escape and an invalid pattern silently replaces nothing.
    static let inlineWhitespace = compile(#"[ \t\x{00A0}]+"#, options: [])

    private static func compile(
        _ pattern: String,
        options: NSRegularExpression.Options = [.caseInsensitive]
    ) -> NSRegularExpression {
        do {
            return try NSRegularExpression(pattern: pattern, options: options)
        } catch {
            preconditionFailure("Invalid HTMLPlainText regex pattern '\(pattern)': \(error)")
        }
    }
}

private extension NSRegularExpression {
    func replacingMatches(in string: String, with template: String) -> String {
        let range = NSRange(string.startIndex..<string.endIndex, in: string)
        return stringByReplacingMatches(in: string, options: [], range: range, withTemplate: template)
    }
}

/// Show notes as readable text: block tags become line breaks, list items
/// become dashes, links keep their address after the text (the address is
/// often the only spelling of a sponsor or a guest's site that speech-to-text
/// will never produce), everything else is stripped, and entities decoded.
///
/// Hand-rolled rather than `NSAttributedString(html:)`: that route loads
/// WebKit, must run on the main thread, and is the wrong tool for a parser
/// that runs off it on every refresh. Plain text without tags is also a
/// safer thing to keep and hand to a language model than markup.
func plainText(fromHTML html: String) -> String {
    var text = html.utf8.count > maximumHTMLPlainTextInputCharacters
        ? String(html.prefix(maximumHTMLPlainTextInputCharacters))
        : html

    if text.contains("<") {
        text = HTMLPlainTextRegex.scriptOrStyle.replacingMatches(in: text, with: "")
        text = HTMLPlainTextRegex.comment.replacingMatches(in: text, with: "")
        text = HTMLPlainTextRegex.doubleQuotedLink.replacingMatches(in: text, with: "$2 ($1)")
        text = HTMLPlainTextRegex.singleQuotedLink.replacingMatches(in: text, with: "$2 ($1)")
        text = HTMLPlainTextRegex.lineBreak.replacingMatches(in: text, with: "\n")
        // An item opens its own line; its close adds nothing, or every list
        // would be double-spaced.
        text = HTMLPlainTextRegex.listItemOpen.replacingMatches(in: text, with: "\n- ")
        text = HTMLPlainTextRegex.listItemClose.replacingMatches(in: text, with: "")
        text = HTMLPlainTextRegex.blockClose.replacingMatches(in: text, with: "\n")
        text = HTMLPlainTextRegex.blockOpen.replacingMatches(in: text, with: "\n")
        text = HTMLPlainTextRegex.anyTag.replacingMatches(in: text, with: "")
    }

    if text.contains("&") {
        text = decodingHTMLEntities(text)
    }

    // "text (url)" where the text already is the address reads twice; keep one.
    if text.contains(" (") {
        text = removingDuplicateLinkText(text)
    }

    let lines = text.components(separatedBy: "\n").map { line in
        let normalized = (line.contains(" ") || line.contains("\t") || line.contains("\u{00A0}"))
            ? HTMLPlainTextRegex.inlineWhitespace.replacingMatches(in: line, with: " ")
            : line
        return normalized.trimmingCharacters(in: .whitespaces)
    }

    var collapsed: [String] = []
    for line in lines where !(line.isEmpty && collapsed.last?.isEmpty != false) {
        // Markup indentation between items became a blank line; consecutive
        // items stay together.
        if line.hasPrefix("- "), collapsed.last == "", collapsed.dropLast().last?.hasPrefix("- ") == true {
            collapsed.removeLast()
        }
        collapsed.append(line)
    }
    return collapsed.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Turns "address (address)" into "address", where the repeat may add a scheme, "www." or a slash.
///
/// `duplicateLinkText` run over a whole text rescans each unbroken run once per character, and show
/// notes full of long tracking addresses made that minutes of CPU for one feed. The repeated text
/// is part of the one word before " (" and no longer than the run inside the parentheses, so the
/// pattern is only tried from inside that word.
private func removingDuplicateLinkText(_ text: String) -> String {
    let source = text as NSString
    var result = ""
    var copied = 0
    let whole = NSRange(location: 0, length: source.length)
    for opening in HTMLPlainTextRegex.parenthesizedRun.matches(in: text, range: whole) {
        let earliest = max(copied, opening.range.location - opening.range(at: 2).length)
        var start = opening.range.location
        while start > earliest, ![0x20, 0x0A, 0x09].contains(source.character(at: start - 1)) { start -= 1 }
        let end = NSMaxRange(opening.range(at: 1))
        guard let match = (start..<opening.range.location).lazy.compactMap({
            HTMLPlainTextRegex.duplicateLinkText.firstMatch(
                in: text, options: .anchored, range: NSRange(location: $0, length: end - $0)
            )
        }).first else { continue }
        result += source.substring(with: NSRange(location: copied, length: match.range.location - copied))
        result += source.substring(with: match.range(at: 1))
        copied = NSMaxRange(match.range)
    }
    return copied == 0 ? text : result + source.substring(from: copied)
}

private let namedHTMLEntities: [String: String] = [
    "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}",
    "ndash": "\u{2013}", "mdash": "\u{2014}", "hellip": "\u{2026}", "copy": "\u{00A9}",
    "lsquo": "\u{2018}", "rsquo": "\u{2019}", "ldquo": "\u{201C}", "rdquo": "\u{201D}",
]

private func decodingHTMLEntities(_ text: String) -> String {
    var result = ""
    var remainder = Substring(text)
    while let ampersand = remainder.firstIndex(of: "&") {
        result += remainder[..<ampersand]
        let afterAmpersand = remainder[remainder.index(after: ampersand)...]
        guard let semicolon = afterAmpersand.firstIndex(of: ";"),
              afterAmpersand.distance(from: afterAmpersand.startIndex, to: semicolon) <= 8 else {
            result.append("&")
            remainder = afterAmpersand
            continue
        }
        let name = String(afterAmpersand[..<semicolon])
        let decoded: String?
        if name.hasPrefix("#x") || name.hasPrefix("#X") {
            decoded = UInt32(name.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
        } else if name.hasPrefix("#") {
            decoded = UInt32(name.dropFirst()).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
        } else {
            decoded = namedHTMLEntities[name]
        }
        if let decoded {
            result += decoded
            remainder = afterAmpersand[afterAmpersand.index(after: semicolon)...]
        } else {
            result.append("&")
            remainder = afterAmpersand
        }
    }
    result += remainder
    return result
}

import Foundation
import WiltedDomain

/// The transcript name-and-spelling correction pass: prompt, reply parsing,
/// the candidate guard, two-run agreement and whole-word application.
///
/// Pure only: no I/O, no clock, no provider. The pipeline decides when a
/// correction runs and owns every failure; nothing here can throw.
enum TranscriptCorrection {
    /// The model the correction pass always uses, independent of the owner's
    /// ad-labeller model and level.
    static let modelID = "deepseek-v4.1-flash"
    /// The reasoning level the correction pass always uses.
    static let level = "low"
    /// How many characters of the show notes the prompt may carry.
    static let maximumShowNotesCharacters = 4_000
    /// How long a finished cut waits for the two correction replies before publishing uncorrected.
    static let waitAfterCut: Duration = .seconds(240)

    /// One replacement one reply proposed: the shortest text that identifies
    /// the name, exactly as the transcript spells it, and its correct form.
    struct Replacement: Equatable, Sendable {
        var from: String
        var to: String
        /// Which prompt rule the model invoked; kept for fidelity only.
        var rule: String
        /// The model's short justification; kept for fidelity only.
        var why: String
    }

    /// The instruction block, used verbatim as the prompt's opening.
    static let instruction = #"""
    You correct spelling errors in an automatic speech-to-text transcript of a podcast episode. The transcriber writes what it hears, so names and version numbers can be spelled wrongly while sounding right. Work name by name, not line by line: decide once per name, and your decision is applied to every line.

    Go through each distinct proper name and version number in the transcript once and put it in exactly one of three groups.

    GROUP 1, replace. Use this when one of these holds:
    a. The title or show notes spell it differently and it sounds the same.
    b. A version number is malformed (a missing point or a hyphen for a point) and the title, notes or other lines show the right form.
    c. You know this exact person, company, product, show or benchmark, the transcript's description of them (role, employer, what they did) matches what you know, and you are sure of the correct spelling. Being known to people who follow this field is enough; they do not need to be famous.
    d. A plain word is an obvious sound-alike error that the sentence makes clear.

    GROUP 2, unsure. Use this when the name could plausibly be misheard and you do not know the entity well enough to be sure of its spelling. If one name is spelled two ways and you do not know which is right, it goes here. Do not pick one.

    GROUP 3, leave. Everything else. Say nothing about these.

    Rules:
    - The same name always lands in the same group. Never replace it on one line and list it as unsure on another.
    - The replacement must sound the same or nearly the same as what was transcribed. Never substitute a different person, product or version. This episode may be newer than your knowledge: an unfamiliar model name or version is not an error.
    - Do not change grammar, punctuation, capitalisation of ordinary words, or wording. A missed error is acceptable. A wrong correction is not.
    - "from" is the shortest text that identifies the name (a surname alone if only the surname is wrong) exactly as it appears in the transcript. It is replaced wherever it appears as whole words.
    - Decide quickly. Do not re-read the transcript line by line or deliberate over names in group 3.

    Reply with one JSON object and nothing else:
    {"replace":[{"from":"","to":"","rule":"a|b|c|d","why":""}],"unsure":[{"name":"","line":0,"context":"","query":""}]}
    "unsure" has at most six entries, people and handles first. "query" is a short web search made of the name as heard plus identifying words from the transcript.
    """#

    // MARK: Prompt

    /// The correction prompt: the instruction block, then the episode title,
    /// the show notes (plain text, capped) and the transcript as numbered
    /// lines, one cue per line.
    static func prompt(episodeTitle: String, showNotes: String?, cues: [LabellerCue]) -> String {
        var lines = [instruction, "", "TITLE: " + episodeTitle]
        if let notes = boundedShowNotes(showNotes) {
            lines.append("SHOW NOTES:")
            lines.append(notes)
        }
        lines.append("TRANSCRIPT:")
        for (index, cue) in cues.enumerated() {
            lines.append("\(index + 1). " + cue.text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// The show notes as plain text, trimmed and capped, or nil when the feed
    /// publishes none.
    static func boundedShowNotes(_ notes: String?) -> String? {
        guard let trimmed = notes?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return String(trimmed.prefix(maximumShowNotesCharacters))
    }

    // MARK: Reply parsing

    /// Parses one reply. The object is found between the first `{` and the
    /// last `}`, so prose around it is tolerated; anything else is nil. The
    /// `unsure` list is ignored: only agreed, guarded replacements apply.
    static func parse(reply: String) -> [Replacement]? {
        guard let start = reply.firstIndex(of: "{"), let end = reply.lastIndex(of: "}"), start < end,
              let data = String(reply[start...end]).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = object["replace"] as? [[String: Any]] else { return nil }
        var pairs: [Replacement] = []
        for entry in raw {
            guard let from = entry["from"] as? String, let to = entry["to"] as? String else { continue }
            pairs.append(Replacement(from: from, to: to,
                                     rule: entry["rule"] as? String ?? "",
                                     why: entry["why"] as? String ?? ""))
        }
        return pairs
    }

    // MARK: Agreement

    /// Whether a pair from one reply matches a pair from the other: each
    /// side's key must contain the other's, for both `from` and `to`.
    static func agrees(_ p: Replacement, _ q: Replacement) -> Bool {
        let fromP = key(p.from), fromQ = key(q.from), toP = key(p.to), toQ = key(q.to)
        let toAgrees = toP.contains(toQ) || toQ.contains(toP)
        let fromAgrees = fromP.contains(fromQ) || fromQ.contains(fromP)
        return toAgrees && fromAgrees
    }

    /// The union of both replies' pairs that agree with a pair in the other
    /// reply, deduplicated, and how many proposed pairs found no partner.
    static func agreeingCandidates(_ first: [Replacement], _ second: [Replacement])
        -> (candidates: [Replacement], held: Int) {
        var candidates: [Replacement] = []
        var seen: Set<String> = []
        var held = 0
        func admit(_ pair: Replacement, against other: [Replacement], agrees: (Replacement, Replacement) -> Bool) {
            let found = other.contains { agrees(pair, $0) }
            guard found else { held += 1; return }
            if seen.insert(pair.from + "\u{0}" + pair.to).inserted { candidates.append(pair) }
        }
        for pair in first { admit(pair, against: second, agrees: { agrees($0, $1) }) }
        for pair in second { admit(pair, against: first, agrees: { agrees($1, $0) }) }
        // One spelling with two different corrections is a disagreement: hold both.
        var targets: [String: Set<String>] = [:]
        for pair in candidates { targets[pair.from, default: []].insert(pair.to) }
        let settled = candidates.filter { targets[$0.from]?.count == 1 }
        return (settled, held + candidates.count - settled.count)
    }

    // MARK: Guard

    /// Returns nil to accept a replacement, else the reason it is refused.
    /// A direct port of the reference spike's `guard`, given names included.
    static func guardReplacement(_ rawFrom: String, _ rawTo: String, text: String) -> String? {
        let a = rawFrom.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = rawTo.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty || b.isEmpty || a == b { return "no-op" }
        let n = wholeWordCount(a, in: text)
        if n == 0 { return "not in transcript" }
        if n > 40 { return "too many places" }
        let wa = words(a), wb = words(b)
        if wa.count > 4 || wb.count > 5 { return "too long" }
        let da = digits(a), db = digits(b)
        if a.range(of: "[A-Za-z]", options: .regularExpression) == nil {
            // Numbers only: allow "6-2" to "6.2", never bare "63".
            return da == db && a.range(of: #"\d[-. ]\d"#, options: .regularExpression) != nil
                ? nil : "number only"
        }
        if key(a) == key(b) { return nil }
        if !da.isEmpty && da != db { return "digits changed" }
        if abs(wa.count - wb.count) > 2 { return "word count" }
        if similarityRatio(key(a), key(b)) < 0.6 { return "not similar" }
        if wa.count == 1 {
            let w = wa[0]
            if givenNames.contains(w.lowercased()), n > 1 { return "common first name, more than one place" }
            if isLowercaseWord(w), n > 1, w.lowercased() != key(b) {
                return "ordinary word, more than one place"
            }
            if w.count < 4 { return "too short" }
        }
        return nil
    }

    /// The reference guard's given names, refused a replacement in more than one place.
    static let givenNames: Set<String> = Set(
        ("james john robert michael william david richard joseph thomas charles chris christopher daniel "
        + "matthew matt anthony mark donald steven steve paul andrew andy joshua josh kenneth ken kevin "
        + "brian george edward ed ronald tim timothy jason jeffrey jeff ryan jacob jake gary nicholas nick "
        + "eric jonathan stephen larry justin scott brandon ben benjamin sam samuel greg gregory frank "
        + "alex alexander patrick jack dennis jerry tyler aaron jose adam henry nathan douglas doug zach "
        + "zachary peter kyle walter ethan jeremy harold keith christian roger noah gerald carl terry "
        + "sean austin arthur lawrence jesse dylan bryan joe jordan billy bruce albert willie gabriel "
        + "logan alan juan wayne roy ralph randy eugene vincent russell elijah louis bobby philip phil "
        + "johnny marcus adrian tony mike dan tom bill bob jim rob will dave max leo ian luke "
        + "mary patricia jennifer linda elizabeth barbara susan jessica sarah karen nancy lisa betty "
        + "margaret sandra ashley kimberly emily donna michelle dorothy carol amanda melissa deborah "
        + "stephanie rebecca sharon laura cynthia kathleen amy shirley angela helen anna brenda pamela "
        + "nicole emma samantha katherine christine debra rachel catherine carolyn janet ruth maria "
        + "heather diane virginia julie joyce victoria olivia kelly christina lauren joan evelyn judith "
        + "megan cheryl andrea hannah martha jacqueline frances gloria ann teresa kathryn sara janice "
        + "jean alice madison doris abigail julia judy grace denise amber marilyn beverly danielle "
        + "theresa sophia marie diana brittany natalie isabella charlotte rose alexis kayla charlie "
        + "claire kate katie tori")
            .split(separator: " ").map(String.init))

    // MARK: Application

    /// Applies the guard-accepted replacements to every cue text and the whole
    /// text, as whole-word matches (never inside a longer alphanumeric run),
    /// longest `from` first, case-sensitive. Cue count, order, timing, speaker
    /// and word timing never change; a corrected cue that would be invalid
    /// keeps its original. Returns how many replacements matched somewhere.
    static func apply(_ replacements: [Replacement], cues: inout [TranscriptCue], text: inout String?) -> Int {
        let ordered = replacements.sorted {
            $0.from.count == $1.from.count ? $0.from < $1.from : $0.from.count > $1.from.count
        }
        var applied = 0
        for replacement in ordered {
            let from = replacement.from.trimmingCharacters(in: .whitespacesAndNewlines)
            let to = replacement.to.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !from.isEmpty, !to.isEmpty, from != to else { continue }
            var changed = false
            var updated: [TranscriptCue] = []
            updated.reserveCapacity(cues.count)
            for cue in cues {
                if let corrected = replacingWholeWords(in: cue.text, from: from, to: to),
                   let rebuilt = try? TranscriptCue(
                    startSeconds: cue.startSeconds, endSeconds: cue.endSeconds, text: corrected,
                    speaker: cue.speaker, rawText: cue.rawText, words: cue.words) {
                    updated.append(rebuilt)
                    changed = true
                } else {
                    updated.append(cue)
                }
            }
            cues = updated
            if let whole = text, let corrected = replacingWholeWords(in: whole, from: from, to: to) {
                text = corrected
                changed = true
            }
            if changed { applied += 1 }
        }
        return applied
    }

    // MARK: Shared helpers

    /// Lowercased with every character outside a-z0-9 removed.
    static func key(_ s: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789")
        return String(s.lowercased().filter { allowed.contains($0) })
    }

    /// Every run of ASCII letters and digits.
    static func words(_ s: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: "[A-Za-z0-9]+")
        return regex.matches(in: s, range: NSRange(s.startIndex..., in: s)).compactMap {
            Range($0.range, in: s).map { String(s[$0]) }
        }
    }

    /// How many times `needle` appears in `text` as whole words, case-sensitive:
    /// not preceded or followed by an ASCII letter or digit.
    static func wholeWordCount(_ needle: String, in text: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        guard let regex = try? NSRegularExpression(pattern: wholeWordPattern(needle)) else { return 0 }
        return regex.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    /// `text` with every whole-word occurrence of `from` replaced by `to`,
    /// case-sensitive, or nil when `from` does not appear as whole words.
    static func replacingWholeWords(in text: String, from: String, to: String) -> String? {
        let pattern = wholeWordPattern(from)
        guard text.range(of: pattern, options: .regularExpression) != nil else { return nil }
        return text.replacingOccurrences(
            of: pattern, with: NSRegularExpression.escapedTemplate(for: to), options: .regularExpression)
    }

    private static func wholeWordPattern(_ needle: String) -> String {
        "(?<![A-Za-z0-9])" + NSRegularExpression.escapedPattern(for: needle) + "(?![A-Za-z0-9])"
    }

    private static func digits(_ s: String) -> String {
        String(s.filter { ("0"..."9").contains($0) })
    }

    /// Python `str.islower()` for one word: at least one cased character, all
    /// cased characters lowercase.
    private static func isLowercaseWord(_ w: String) -> Bool {
        w == w.lowercased() && w.range(of: "[A-Za-z]", options: .regularExpression) != nil
    }

    /// Ratcliff/Obershelp similarity, as `difflib.SequenceMatcher(None, a, b).ratio()`:
    /// 2*M/T where M is the total length of the recursively found longest
    /// matching blocks. No junk heuristic; the guard's strings are short.
    static func similarityRatio(_ a: String, _ b: String) -> Double {
        let total = a.count + b.count
        guard total > 0 else { return 1 }
        return Double(2 * matchedCharacters(Array(a), Array(b))) / Double(total)
    }

    private static func matchedCharacters(_ a: [Character], _ b: [Character]) -> Int {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        var bestStartA = 0, bestStartB = 0, bestLength = 0
        var previous = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            var current = [Int](repeating: 0, count: b.count + 1)
            for j in 1...b.count where a[i - 1] == b[j - 1] {
                current[j] = previous[j - 1] + 1
                if current[j] > bestLength {
                    bestLength = current[j]
                    bestStartA = i - bestLength
                    bestStartB = j - bestLength
                }
            }
            previous = current
        }
        guard bestLength > 0 else { return 0 }
        let leftA = Array(a[0..<bestStartA]), rightA = Array(a[(bestStartA + bestLength)...])
        let leftB = Array(b[0..<bestStartB]), rightB = Array(b[(bestStartB + bestLength)...])
        return bestLength + matchedCharacters(leftA, leftB) + matchedCharacters(rightA, rightB)
    }
}

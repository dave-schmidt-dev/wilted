import CoreFoundation
import Foundation
import WiltedDomain

/// The transcript name-and-spelling correction pass: prompt, reply parsing,
/// the candidate guard, two-run agreement and atomic whole-word application.
///
/// Pure only: no I/O, no clock, no provider. The pipeline decides when a
/// correction runs and owns every failure; nothing here can throw.
enum TranscriptCorrection {
    /// How many characters of the show notes the prompt may carry.
    static let maximumShowNotesCharacters = 4_000
    /// Maximum replacement entries accepted from one reply.
    static let maximumReplacementsPerReply = 128
    /// Maximum characters accepted in one `from` or `to` operand.
    static let maximumOperandCharacters = 128
    /// Upper UTF-8 byte bound on a raw reply before JSON parsing.
    private static let maximumReplyUTF8Bytes = 262_144
    /// How long a finished cut waits for the two correction replies before publishing uncorrected.
    static let waitAfterCut: Duration = .seconds(240)

    /// One replacement one reply proposed: the shortest text that identifies
    /// the name, exactly as the transcript spells it, and its correct form.
    struct Replacement: Equatable, Hashable, Sendable {
        var from: String
        var to: String
        /// Which prompt rule the model invoked; kept for fidelity only.
        var rule: String
        /// The model's short justification; kept for fidelity only.
        var why: String
    }

    struct OperandPair: Hashable, Sendable {
        let from: String
        let to: String
    }

    /// The instruction block, used verbatim as the prompt's opening.
    static let instruction = #"""
    You correct spelling errors in an automatic speech-to-text transcript of a podcast episode. The transcriber writes what it hears, so names, version numbers and spoken URLs can be spelled wrongly while sounding right. Work item by item, not line by line: decide once per name, version or URL, and your decision is applied to every line.

    Go through each distinct proper name, version number and spoken URL in the transcript once and put it in exactly one of three groups.

    GROUP 1, replace. Use this when one of these holds:
    a. The title or show notes spell it differently and it sounds the same.
    b. A version number is malformed (a missing point or a hyphen for a point) and the title, notes or other lines show the right form.
    c. You know this exact person, company, product, show or benchmark, the transcript's description of them (role, employer, what they did) matches what you know, and you are sure of the correct spelling. Being known to people who follow this field is enough; they do not need to be famous.
    d. A plain word is an obvious sound-alike error that the sentence makes clear.
    e. A spoken URL has a redundant word "slash" alongside a "/" at the boundary of its path, with whitespace separating the spoken word from a path delimiter (for example "example.com/slash offer" or "example.com slash/offer" for "example.com/offer"). Include the host and the following path in both "from" and "to" so the complete address can be checked. Without that whitespace, a path such as "example.com/slash/offer" is ambiguous and must stay unchanged. Never treat an ordinary literal path like "/slash" or dates and scores as errors.

    GROUP 2, unsure. Use this when the name could plausibly be misheard and you do not know the entity well enough to be sure of its spelling. If one name is spelled two ways and you do not know which is right, it goes here. Do not pick one.

    GROUP 3, leave. Everything else. Say nothing about these.

    Rules:
    - The same name always lands in the same group. Never replace it on one line and list it as unsure on another.
    - The replacement must sound the same or nearly the same as what was transcribed. Never substitute a different person, product or version. This episode may be newer than your knowledge: an unfamiliar model name or version is not an error. Never rewrite dates, scores or money.
    - Do not change grammar, punctuation, capitalisation of ordinary words, or wording. A missed error is acceptable. A wrong correction is not.
    - "from" is the shortest text that identifies the name, version or URL (a surname alone if only the surname is wrong) exactly as it appears in the transcript. It is replaced wherever it appears as whole words.
    - Decide quickly. Do not re-read the transcript line by line or deliberate over names in group 3.

    Reply with one JSON object and nothing else:
    {"replace":[{"from":"","to":"","rule":"a|b|c|d|e","why":""}],"unsure":[{"name":"","line":0,"context":"","query":""}]}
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
    /// last `}`, so prose around it is tolerated; malformed or excessive
    /// replies return nil. A reply's own unsure list vetoes matching proposals.
    static func parse(reply: String) -> [Replacement]? {
        let allowedReplyFields: Set<String> = ["replace", "unsure"]
        guard reply.utf8.count <= maximumReplyUTF8Bytes,
              let start = reply.firstIndex(of: "{"),
              let end = reply.lastIndex(of: "}"),
              start < end,
              let data = String(reply[start...end]).data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              Set(object.keys).isSubset(of: allowedReplyFields),
              let raw = object["replace"] as? [Any],
              raw.count <= maximumReplacementsPerReply else {
            return nil
        }
        var unsureNames: [String] = []
        if let value = object["unsure"] {
            guard let rawUnsure = value as? [[String: Any]], rawUnsure.count <= 6 else { return nil }
            let allowedFields: Set<String> = ["name", "line", "context", "query"]
            for entry in rawUnsure {
                guard Set(entry.keys).isSubset(of: allowedFields),
                      let rawName = entry["name"] as? String,
                      isBoundedOperand(rawName),
                      !containsControlCharacter(rawName) else {
                    return nil
                }
                let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return nil }
                for field in ["context", "query"] {
                    if let rawValue = entry[field] {
                        guard let value = rawValue as? String,
                              value.utf8.count <= 4_096,
                              value.unicodeScalars.count <= 1_024,
                              !containsControlCharacter(value) else { return nil }
                    }
                }
                if let rawLine = entry["line"] {
                    guard let line = rawLine as? NSNumber,
                          CFGetTypeID(line) != CFBooleanGetTypeID(),
                          line.doubleValue.isFinite,
                          line.doubleValue.rounded(.towardZero) == line.doubleValue,
                          (0...Double(Transcript.maximumCueCount)).contains(line.doubleValue) else {
                        return nil
                    }
                }
                unsureNames.append(name)
            }
        }
        var pairs: [Replacement] = []
        pairs.reserveCapacity(raw.count)
        let allowedReplacementFields: Set<String> = ["from", "to", "rule", "why"]
        for item in raw {
            guard let entry = item as? [String: Any],
                  Set(entry.keys).isSubset(of: allowedReplacementFields),
                  let rawFrom = entry["from"] as? String,
                  let rawTo = entry["to"] as? String,
                  isBoundedOperand(rawFrom),
                  isBoundedOperand(rawTo),
                  !containsControlCharacter(rawFrom),
                  !containsControlCharacter(rawTo) else {
                return nil
            }
            let from = rawFrom.trimmingCharacters(in: .whitespacesAndNewlines)
            let to = rawTo.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !from.isEmpty, !to.isEmpty else { return nil }
            let rule: String
            if let rawRule = entry["rule"] {
                guard let value = rawRule as? String,
                      isBoundedOperand(value),
                      !containsControlCharacter(value) else { return nil }
                rule = value
            } else {
                rule = ""
            }
            let why: String
            if let rawWhy = entry["why"] {
                guard let value = rawWhy as? String,
                      value.utf8.count <= 4_096,
                      value.unicodeScalars.count <= 1_024,
                      !containsControlCharacter(value) else { return nil }
                why = value
            } else {
                why = ""
            }
            pairs.append(Replacement(from: from, to: to, rule: rule, why: why))
        }
        return pairs.filter { pair in
            !unsureNames.contains { name in
                containsUncertainName(name, in: pair.from) || containsUncertainName(name, in: pair.to)
            }
        }
    }

    static func isBoundedOperand(_ value: String) -> Bool {
        value.utf8.count <= maximumOperandCharacters * 4
            && value.unicodeScalars.count <= maximumOperandCharacters
    }

    private static func containsUncertainName(_ name: String, in operand: String) -> Bool {
        let uncertainWords = words(name).map(key)
        let operandWords = words(operand).map(key)
        return uncertainWords.contains { operandWords.contains($0) }
    }

    // MARK: Agreement

    static func normalizedOperandPair(_ pair: Replacement) -> OperandPair? {
        guard isBoundedOperand(pair.from),
              isBoundedOperand(pair.to),
              !containsControlCharacter(pair.from),
              !containsControlCharacter(pair.to) else {
            return nil
        }
        let from = pair.from.trimmingCharacters(in: .whitespacesAndNewlines)
        let to = pair.to.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !from.isEmpty, !to.isEmpty else { return nil }
        return OperandPair(from: from, to: to)
    }

    /// Whether a pair from one reply literally matches a pair from the other
    /// on both `from` and `to`.
    static func agrees(_ p: Replacement, _ q: Replacement) -> Bool {
        guard let lhs = normalizedOperandPair(p), let rhs = normalizedOperandPair(q) else { return false }
        return lhs == rhs
    }

    /// Pairs both replies literally agree on, deduplicated, with any same-source
    /// conflict within or across replies held, plus how many proposed entries
    /// did not settle.
    static func agreeingCandidates(_ first: [Replacement], _ second: [Replacement])
        -> (candidates: [Replacement], held: Int) {
        guard first.count <= maximumReplacementsPerReply,
              second.count <= maximumReplacementsPerReply else {
            return ([], first.count + second.count)
        }
        var targetsBySource: [String: Set<String>] = [:]
        var taintedSources: Set<String> = []
        var firstSet: Set<OperandPair> = []
        var secondSet: Set<OperandPair> = []

        func record(_ pair: Replacement, into bucket: inout Set<OperandPair>) {
            if let normalized = normalizedOperandPair(pair) {
                bucket.insert(normalized)
                targetsBySource[normalized.from, default: []].insert(normalized.to)
            } else if isBoundedOperand(pair.from) {
                let trimmedFrom = pair.from.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedFrom.isEmpty { taintedSources.insert(trimmedFrom) }
            }
        }

        for pair in first { record(pair, into: &firstSet) }
        for pair in second { record(pair, into: &secondSet) }

        var candidates: [Replacement] = []
        var seen: Set<OperandPair> = []
        var held = 0
        func admit(_ pair: Replacement, against other: Set<OperandPair>) {
            guard let normalized = normalizedOperandPair(pair),
                  !taintedSources.contains(normalized.from),
                  targetsBySource[normalized.from]?.count == 1,
                  other.contains(normalized) else {
                held += 1
                return
            }
            if seen.insert(normalized).inserted {
                candidates.append(Replacement(
                    from: normalized.from, to: normalized.to, rule: pair.rule, why: pair.why))
            }
        }
        for pair in first { admit(pair, against: secondSet) }
        for pair in second { admit(pair, against: firstSet) }
        return (candidates, held)
    }

    // MARK: Guard

    /// Returns nil to accept a replacement, else the reason it is refused.
    static func guardReplacement(_ rawFrom: String, _ rawTo: String, text: String) -> String? {
        if !isBoundedOperand(rawFrom) || !isBoundedOperand(rawTo)
            || text.utf8.count > Transcript.maximumTextUTF8Bytes {
            return "too long"
        }
        if containsControlCharacter(rawFrom) || containsControlCharacter(rawTo) {
            return "control character"
        }
        let a = rawFrom.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = rawTo.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty || b.isEmpty || a == b { return "no-op" }

        let n = wholeWordCount(a, in: text)
        if n == 0 { return "not in transcript" }
        if n > 40 { return "too many places" }

        if isValidSpokenURLSlashFix(a, b) {
            return nil
        }
        if a.contains("/") || b.contains("/") {
            return "unsafe slash"
        }

        let wa = words(a), wb = words(b)
        if wa.isEmpty || wb.isEmpty { return "no words" }
        if wa.count > 4 || wb.count > 5 { return "too long" }

        let da = digits(a), db = digits(b)
        if !containsLetter(a) {
            guard isValidNumberOnlyVersionFix(a, b, digitsA: da, digitsB: db),
                  !hasUnsafeBareNumberContext(a, proposed: b, in: text) else {
                return "number only"
            }
            return nil
        }
        if !containsLetter(b) {
            return "number only"
        }
        if da != db { return "digits changed" }
        var numericSeparatorFix = false
        if !da.isEmpty {
            guard isValidMixedNumericReplacement(a, b, wordsA: wa, wordsB: wb) else {
                return "unsafe number"
            }
            numericSeparatorFix = numericSpans(in: a) != numericSpans(in: b)
        }

        if isCaseOnlyChange(a, b), n > 1 {
            return "case only, more than one place"
        }
        if abs(wa.count - wb.count) > 2 { return "word count" }

        let keyA = key(a), keyB = key(b)
        if keyA.isEmpty || keyB.isEmpty { return "not similar" }
        if keyA == keyB, wa == wb, !numericSeparatorFix { return "punctuation only" }
        if similarityRatio(keyA, keyB) < 0.6 { return "not similar" }
        if !changedSpanIsSimilar(wordsA: wa, wordsB: wb) {
            return "not similar"
        }
        if da.isEmpty, isBothOccurringCloseNameVariant(wordsA: wa, wordsB: wb, text: text) {
            return "both spellings in transcript"
        }
        if wa.count == 1 {
            let w = wa[0]
            if givenNames.contains(w.lowercased()), n > 1 { return "common first name, more than one place" }
            if isLowercaseWord(w), n > 1 {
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

    // MARK: Guard helpers

    static func containsControlCharacter(_ s: String) -> Bool {
        s.unicodeScalars.contains { scalar in
            scalar.value < 0x20 || scalar.value == 0x7F || (0x80...0x9F).contains(scalar.value)
                || scalar.value == 0x2028 || scalar.value == 0x2029
        }
    }

    private static func containsLetter(_ s: String) -> Bool {
        s.contains(where: \.isLetter)
    }

    private static func digits(_ s: String) -> String {
        String(s.filter { ("0"..."9").contains($0) })
    }

    private static func isLowercaseWord(_ w: String) -> Bool {
        w == w.lowercased() && w != w.uppercased()
    }

    private static func isCaseOnlyChange(_ a: String, _ b: String) -> Bool {
        a != b && a.lowercased() == b.lowercased()
    }

    private static func isValidNumberOnlyVersionFix(
        _ a: String, _ b: String, digitsA: String, digitsB: String
    ) -> Bool {
        guard !containsLetter(b), !digitsA.isEmpty, digitsA == digitsB,
              b.range(of: #"^(?:0|[1-9]\d?)(?:\.\d)+$"#, options: .regularExpression) != nil,
              a.range(of: #"^(?:0|[1-9]\d?)(?:[-. ]\d)+$"#, options: .regularExpression) != nil else {
            return false
        }
        let groupsA = a.split(whereSeparator: { $0 == "-" || $0 == "." || $0 == " " })
        let groupsB = b.split(separator: ".")
        return groupsA == groupsB
    }

    private static let scoreContextWords: Set<String> = [
        "score", "scores", "game", "games", "match", "matches", "won", "beat", "defeated",
        "versus", "vs", "loss", "losses", "round", "rounds", "win", "wins", "lost", "led", "defeat",
    ]
    private static let dateContextWords: Set<String> = [
        "january", "february", "march", "april", "may", "june", "july", "august", "september",
        "october", "november", "december", "jan", "feb", "mar", "apr", "jun", "jul", "aug",
        "sep", "sept", "oct", "nov", "dec", "date", "dated",
    ]
    private static let moneyContextWords: Set<String> = [
        "dollar", "dollars", "usd", "eur", "gbp", "cent", "cents", "bucks", "price", "prices",
        "cost", "costs", "fee", "fees", "paid", "pay", "spend", "spent", "budget", "money",
        "ticket", "tickets", "tuition",
    ]
    private static let ordinaryNumericUnitWords: Set<String> = [
        "seat", "seats", "vote", "votes", "point", "points", "person", "people", "episode",
        "episodes", "minute", "minutes", "hour", "hours", "day", "days", "week", "weeks",
        "month", "months", "year", "years", "page", "pages", "mile", "miles", "meter", "meters",
        "kilometer", "kilometers", "km", "byte", "bytes", "mb", "gb", "tb", "item", "items",
        "player", "players", "user", "users", "subscriber", "subscribers", "listener", "listeners",
        "download", "downloads", "like", "likes", "view", "views", "follower", "followers",
    ]

    private static func hasUnsafeBareNumberContext(_ source: String, proposed: String, in text: String) -> Bool {
        guard let regex = wholeWordRegex(for: source) else { return true }
        let fullRange = NSRange(text.startIndex..., in: text)
        for match in regex.matches(in: text, range: fullRange) {
            guard let range = Range(match.range, in: text) else { return true }
            let contextStart = text.index(range.lowerBound, offsetBy: -32, limitedBy: text.startIndex) ?? text.startIndex
            let contextEnd = text.index(range.upperBound, offsetBy: 32, limitedBy: text.endIndex) ?? text.endIndex
            let before = text[contextStart..<range.lowerBound]
            let after = text[range.upperBound..<contextEnd]
            let trimmedBefore = before.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedAfter = after.trimmingCharacters(in: .whitespacesAndNewlines)
            if let symbol = trimmedBefore.last, "$€£¥".contains(symbol) { return true }
            if let symbol = trimmedAfter.first, "%$€£¥".contains(symbol) { return true }
            if before.range(of: #"\d\s*[-/.]\s*$"#, options: .regularExpression) != nil
                || after.range(of: #"^\s*[-/.]\s*\d"#, options: .regularExpression) != nil {
                return true
            }
            let leading = words(String(before)).map { $0.lowercased() }
            let trailing = words(String(after)).map { $0.lowercased() }
            let nearby = leading + trailing
            if nearby.contains(where: { scoreContextWords.contains($0) || dateContextWords.contains($0) }) {
                return true
            }
            // In “what version 7-3 costs”, the number identifies the product.
            // Require independent evidence in the transcript before allowing
            // this reading. Amounts and other currency language still veto it.
            if nearby.contains(where: moneyContextWords.contains) {
                guard let verb = trailing.first, verb == "cost" || verb == "costs",
                      !(leading + trailing.dropFirst()).contains(where: moneyContextWords.contains),
                      nearby.contains(where: { ["model", "models", "version", "versions", "release"].contains($0) }),
                      wholeWordCount(proposed, in: text) >= 2 else { return true }
            }
            // A unit can qualify the number on either side. Farther away, words like
            // “point” and “like” often belong to a different part of the sentence.
            if (leading.suffix(2) + trailing.prefix(2)).contains(where: ordinaryNumericUnitWords.contains) {
                return true
            }
        }
        return false
    }

    private static let forbiddenNumericContextWords: Set<String> = [
        "january", "february", "march", "april", "may", "june", "july", "august",
        "september", "october", "november", "december",
        "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
        "dollar", "dollars", "usd", "eur", "gbp", "cent", "cents", "bucks",
        "million", "billion", "trillion", "percent", "am", "pm",
    ]

    private static func isValidMixedNumericReplacement(
        _ a: String, _ b: String, wordsA: [String], wordsB: [String]
    ) -> Bool {
        let spansA = numericSpans(in: a), spansB = numericSpans(in: b)
        if spansA == spansB {
            return currencyAndPercentSymbols(in: a) == currencyAndPercentSymbols(in: b)
        }
        guard currencyAndPercentSymbols(in: a).isEmpty,
              currencyAndPercentSymbols(in: b).isEmpty,
              !a.contains(","), !b.contains(","),
              !a.contains(":"), !b.contains(":"),
              a.range(of: #"\d{4,}"#, options: .regularExpression) == nil,
              b.range(of: #"\d{4,}"#, options: .regularExpression) == nil else {
            return false
        }
        for word in wordsA + wordsB {
            let lowered = word.lowercased()
            if forbiddenNumericContextWords.contains(lowered) || scoreContextWords.contains(lowered)
                || moneyContextWords.contains(lowered) || ordinaryNumericUnitWords.contains(lowered) { return false }
            if lowered.range(of: #"^\d+(?:st|nd|rd|th)$"#, options: .regularExpression) != nil {
                return false
            }
        }
        guard (wordsA + wordsB).contains(where: hasIdentifierCapitalization) else { return false }
        guard spansA.count == spansB.count else { return false }
        for (spanA, spanB) in zip(spansA, spansB) where spanA != spanB {
            guard spanB.range(of: #"^(?:0|[1-9]\d?)(?:\.\d{1,2})+$"#, options: .regularExpression) != nil,
                  !spanB.hasSuffix(".00"),
                  digits(spanA) == digits(spanB) else {
                return false
            }
            if spanA.allSatisfy({ ("0"..."9").contains($0) }) {
                guard (2...3).contains(spanA.count),
                      spanB.filter({ $0 == "." }).count == 1 else {
                    return false
                }
            } else {
                let partsA = spanA.split(whereSeparator: { $0 == "-" || $0 == "." || $0 == " " })
                let partsB = spanB.split(separator: ".")
                guard partsA == partsB else { return false }
            }
        }
        return true
    }

    private static func hasIdentifierCapitalization(_ word: String) -> Bool {
        let letters = String(word.filter(\.isLetter))
        guard letters.count >= 2 else { return false }
        if letters == letters.uppercased() { return true }
        let first = String(letters.prefix(1))
        return first == first.uppercased() && letters != letters.lowercased()
    }

    private static func numericSpans(in s: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"\d+(?:(?:[.,:-]|\s+)\d+)*"#) else {
            return []
        }
        return regex.matches(in: s, range: NSRange(s.startIndex..., in: s)).compactMap {
            Range($0.range, in: s).map { String(s[$0]) }
        }
    }

    private static func currencyAndPercentSymbols(in s: String) -> String {
        let symbols = Set("$€£¥%")
        return String(s.filter { symbols.contains($0) })
    }

    private static let redundantSlashSeparators: Set<String> = [
        "/slash ", "/ slash/", "/ slash ",
        " /slash/", " /slash ", " slash/", " slash /",
    ]

    private static func isValidSpokenURLSlashFix(_ a: String, _ b: String) -> Bool {
        guard !b.contains(where: \.isWhitespace) else { return false }
        let schemePrefix: String
        let withoutScheme: Substring
        if b.hasPrefix("https://") {
            schemePrefix = "https://"
            withoutScheme = b.dropFirst(8)
        } else if b.hasPrefix("http://") {
            schemePrefix = "http://"
            withoutScheme = b.dropFirst(7)
        } else {
            schemePrefix = ""
            withoutScheme = Substring(b)
        }
        guard let firstSlash = withoutScheme.firstIndex(of: "/") else { return false }
        let host = String(withoutScheme[..<firstSlash])
        let path = String(withoutScheme[withoutScheme.index(after: firstSlash)...])
        guard isValidURLHost(host), isValidURLPath(path) else { return false }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard segments.allSatisfy({ !$0.isEmpty }) else { return false }
        for boundary in 0..<segments.count {
            let left = boundary == 0
                ? schemePrefix + host
                : schemePrefix + host + "/" + segments[0..<boundary].joined(separator: "/")
            let right = segments[boundary...].joined(separator: "/")
            guard let firstRight = right.first, firstRight.isLetter || firstRight.isNumber else { continue }
            guard a.hasPrefix(left), a.hasSuffix(right), a.count > left.count + right.count else { continue }
            let start = a.index(a.startIndex, offsetBy: left.count)
            let end = a.index(a.endIndex, offsetBy: -right.count)
            if redundantSlashSeparators.contains(a[start..<end].lowercased()) {
                return true
            }
        }
        return false
    }

    private static func isValidURLHost(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, let tld = labels.last, (2...24).contains(tld.count),
              tld.allSatisfy({ ("A"..."Z").contains($0) || ("a"..."z").contains($0) }) else {
            return false
        }
        return labels.allSatisfy { label in
            guard !label.isEmpty, label.first != "-", label.last != "-" else { return false }
            return label.allSatisfy {
                ("A"..."Z").contains($0) || ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-"
            }
        }
    }

    private static func isValidURLPath(_ path: String) -> Bool {
        guard let first = path.first,
              ("A"..."Z").contains(first) || ("a"..."z").contains(first) || ("0"..."9").contains(first) else {
            return false
        }
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._~/-?=&%+#")
        return path.allSatisfy { allowed.contains($0) }
    }
}

import Foundation
import WiltedDomain

extension TranscriptCorrection {
    // MARK: Atomic application

    private struct CompiledRule {
        let id: Int
        let from: String
        let to: String
        let regex: NSRegularExpression
    }

    private struct CandidateMatch {
        let ruleID: Int
        let from: String
        let to: String
        let range: Range<String.Index>
        let utf16Range: NSRange
        let charLength: Int
    }

    private struct TranscriptTextEdit {
        let range: Range<String.Index>
        let replacement: String
    }

    /// Applies agreed, non-conflicting replacements atomically to every
    /// retained cue and the whole transcript text, matching Unicode whole
    /// words on the unmodified original cues with longest-first deterministic
    /// overlap resolution.
    ///
    /// Cue count, order, timing, speaker, rawText and word timings never
    /// change. Cross-cue matches, ambiguous cue-to-text correspondence (such
    /// as dropped malformed cues), per-cue overflow or whole-transcript domain
    /// overflow retain the original cues and original text everywhere.
    static func apply(
        _ replacements: [Replacement],
        cues: inout [TranscriptCue],
        text: inout String?
    ) -> Int {
        guard !cues.isEmpty,
              !replacements.isEmpty,
              replacements.count <= maximumReplacementsPerReply,
              cues.count <= Transcript.maximumCueCount,
              let originalText = text,
              originalText.utf8.count <= Transcript.maximumTextUTF8Bytes,
              !originalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return 0
        }
        let rules = compileRules(from: replacements)
        guard !rules.isEmpty,
              let cueRanges = decomposeTranscriptText(cues: cues, text: originalText) else {
            return 0
        }

        var candidateCues: [TranscriptCue] = []
        candidateCues.reserveCapacity(cues.count)
        var textEdits: [TranscriptTextEdit] = []
        var appliedRuleIDs: Set<Int> = []

        for (cueIndex, cue) in cues.enumerated() {
            let matches = collectMatches(in: cue.text, rules: rules)
            if matches.isEmpty {
                candidateCues.append(cue)
                continue
            }
            let selected = selectNonOverlappingMatches(matches)
            var rebuiltText = ""
            rebuiltText.reserveCapacity(cue.text.count)
            var cursor = cue.text.startIndex
            for match in selected {
                rebuiltText.append(contentsOf: cue.text[cursor..<match.range.lowerBound])
                rebuiltText.append(match.to)
                let lowerOffset = cue.text.distance(from: cue.text.startIndex, to: match.range.lowerBound)
                let upperOffset = cue.text.distance(from: cue.text.startIndex, to: match.range.upperBound)
                let transcriptStart = originalText.index(cueRanges[cueIndex].lowerBound, offsetBy: lowerOffset)
                let transcriptEnd = originalText.index(cueRanges[cueIndex].lowerBound, offsetBy: upperOffset)
                textEdits.append(TranscriptTextEdit(range: transcriptStart..<transcriptEnd, replacement: match.to))
                cursor = match.range.upperBound
                appliedRuleIDs.insert(match.ruleID)
            }
            rebuiltText.append(contentsOf: cue.text[cursor...])
            guard let rebuiltCue = try? TranscriptCue(
                startSeconds: cue.startSeconds,
                endSeconds: cue.endSeconds,
                text: rebuiltText,
                speaker: cue.speaker,
                rawText: cue.rawText,
                words: cue.words
            ) else {
                return 0
            }
            candidateCues.append(rebuiltCue)
        }

        guard !appliedRuleIDs.isEmpty else { return 0 }

        let candidateText = applying(textEdits, to: originalText)

        guard isValidTranscriptCandidate(cues: candidateCues, text: candidateText) else {
            return 0
        }
        cues = candidateCues
        text = candidateText
        return appliedRuleIDs.count
    }

    private static func applying(_ edits: [TranscriptTextEdit], to original: String) -> String {
        let ordered = edits.sorted { $0.range.lowerBound < $1.range.lowerBound }
        var result = ""
        result.reserveCapacity(original.count)
        var cursor = original.startIndex
        for edit in ordered {
            result.append(contentsOf: original[cursor..<edit.range.lowerBound])
            result.append(edit.replacement)
            cursor = edit.range.upperBound
        }
        result.append(contentsOf: original[cursor...])
        return result
    }

    private static func compileRules(from replacements: [Replacement]) -> [CompiledRule] {
        var targetsBySource: [String: Set<String>] = [:]
        var taintedSources: Set<String> = []
        var orderedPairs: [OperandPair] = []
        var seenPairs: Set<OperandPair> = []

        for replacement in replacements {
            guard let normalized = normalizedOperandPair(replacement) else {
                if replacement.from.count <= maximumOperandCharacters {
                    let trimmedFrom = replacement.from.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmedFrom.isEmpty { taintedSources.insert(trimmedFrom) }
                }
                continue
            }
            if normalized.from == normalized.to { continue }
            targetsBySource[normalized.from, default: []].insert(normalized.to)
            if seenPairs.insert(normalized).inserted {
                orderedPairs.append(normalized)
            }
        }

        var rules: [CompiledRule] = []
        rules.reserveCapacity(orderedPairs.count)
        for pair in orderedPairs {
            guard !taintedSources.contains(pair.from),
                  targetsBySource[pair.from]?.count == 1,
                  let regex = wholeWordRegex(for: pair.from) else {
                continue
            }
            rules.append(CompiledRule(id: rules.count, from: pair.from, to: pair.to, regex: regex))
        }
        return rules
    }

    private static func collectMatches(in cueText: String, rules: [CompiledRule]) -> [CandidateMatch] {
        let fullRange = NSRange(cueText.startIndex..., in: cueText)
        var matches: [CandidateMatch] = []
        for rule in rules {
            for nsMatch in rule.regex.matches(in: cueText, range: fullRange) {
                guard nsMatch.range.length > 0,
                      let swiftRange = Range(nsMatch.range, in: cueText) else {
                    continue
                }
                let length = cueText.distance(from: swiftRange.lowerBound, to: swiftRange.upperBound)
                matches.append(CandidateMatch(
                    ruleID: rule.id,
                    from: rule.from,
                    to: rule.to,
                    range: swiftRange,
                    utf16Range: nsMatch.range,
                    charLength: length
                ))
            }
        }
        return matches
    }

    private static func selectNonOverlappingMatches(_ matches: [CandidateMatch]) -> [CandidateMatch] {
        let prioritized = matches.sorted { lhs, rhs in
            if lhs.charLength != rhs.charLength { return lhs.charLength > rhs.charLength }
            if lhs.utf16Range.location != rhs.utf16Range.location {
                return lhs.utf16Range.location < rhs.utf16Range.location
            }
            return lhs.from < rhs.from
        }
        var selected: [CandidateMatch] = []
        for candidate in prioritized {
            let overlaps = selected.contains { existing in
                NSIntersectionRange(existing.utf16Range, candidate.utf16Range).length > 0
            }
            if !overlaps {
                selected.append(candidate)
            }
        }
        selected.sort { $0.utf16Range.location < $1.utf16Range.location }
        return selected
    }

    /// Verifies that `text` consists strictly of `cues` in order separated only
    /// by whitespace (non-empty whitespace between adjacent cues), returning
    /// the exact separators so reassembly preserves whitespace losslessly.
    private static func decomposeTranscriptText(cues: [TranscriptCue], text: String) -> [Range<String.Index>]? {
        var ranges: [Range<String.Index>] = []
        ranges.reserveCapacity(cues.count)
        var cursor = text.startIndex
        for (index, cue) in cues.enumerated() {
            let wsStart = cursor
            while cursor < text.endIndex, text[cursor].isWhitespace {
                cursor = text.index(after: cursor)
            }
            if index > 0, wsStart == cursor { return nil }
            let cueText = cue.text
            guard !cueText.isEmpty,
                  let end = text.index(cursor, offsetBy: cueText.count, limitedBy: text.endIndex),
                  text[cursor..<end] == cueText else {
                return nil
            }
            ranges.append(cursor..<end)
            cursor = end
        }
        guard text[cursor...].allSatisfy(\.isWhitespace) else {
            return nil
        }
        return ranges
    }

    private static func isValidTranscriptCandidate(cues: [TranscriptCue], text: String) -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= Transcript.maximumTextUTF8Bytes,
              !cues.isEmpty,
              cues.count <= Transcript.maximumCueCount,
              zip(cues, cues.dropFirst()).allSatisfy({ $1.startSeconds >= $0.startSeconds }),
              let encodedCues = try? JSONEncoder().encode(cues),
              encodedCues.count <= Transcript.maximumCuesEncodedBytes else {
            return false
        }
        return true
    }

    // MARK: Shared Unicode matching & similarity helpers

    /// Diacritic-folded, lowercased Unicode letters and digits only.
    static func key(_ s: String) -> String {
        guard isBoundedOperand(s) else { return "" }
        let folded = s.folding(
            options: [.diacriticInsensitive, .caseInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )
        var result = ""
        result.reserveCapacity(folded.count)
        for ch in folded where ch.isLetter || ch.isNumber {
            result.append(contentsOf: ch.lowercased())
        }
        return result
    }

    /// Every contiguous run of Unicode letters, combining marks and digits.
    static func words(_ s: String) -> [String] {
        guard isBoundedOperand(s),
              let regex = try? NSRegularExpression(pattern: #"[\p{L}\p{M}\p{N}]+"#) else {
            return []
        }
        return regex.matches(in: s, range: NSRange(s.startIndex..., in: s)).compactMap {
            Range($0.range, in: s).map { String(s[$0]) }
        }
    }

    /// How many times `needle` appears in `text` as Unicode whole words,
    /// case-sensitive: never bordering another Unicode letter, mark or digit.
    static func wholeWordCount(_ needle: String, in text: String) -> Int {
        guard text.utf8.count <= Transcript.maximumTextUTF8Bytes,
              let regex = wholeWordRegex(for: needle) else { return 0 }
        let fullRange = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: fullRange).reduce(into: 0) { count, match in
            if Range(match.range, in: text) != nil {
                count += 1
            }
        }
    }

    /// `text` with every Unicode whole-word occurrence of `from` replaced by
    /// `to`, case-sensitive, or nil when `from` is invalid or absent.
    static func replacingWholeWords(in text: String, from: String, to: String) -> String? {
        guard text.utf8.count <= Transcript.maximumTextUTF8Bytes,
              isBoundedOperand(to),
              !containsControlCharacter(to),
              let regex = wholeWordRegex(for: from) else {
            return nil
        }
        let fullRange = NSRange(text.startIndex..., in: text)
        let matches = regex.matches(in: text, range: fullRange).compactMap { Range($0.range, in: text) }
        guard !matches.isEmpty else { return nil }
        var result = ""
        result.reserveCapacity(text.count)
        var cursor = text.startIndex
        for range in matches {
            result.append(contentsOf: text[cursor..<range.lowerBound])
            result.append(to)
            cursor = range.upperBound
        }
        result.append(contentsOf: text[cursor...])
        return result
    }

    static func wholeWordRegex(for needle: String) -> NSRegularExpression? {
        guard !needle.isEmpty,
              isBoundedOperand(needle),
              !containsControlCharacter(needle) else {
            return nil
        }
        let startsWithDigit = needle.first.map { ("0"..."9").contains($0) } ?? false
        let endsWithDigit = needle.last.map { ("0"..."9").contains($0) } ?? false
        let leading = startsWithDigit ? #"(?<![\p{L}\p{M}\p{N}])(?<!\p{N}\.)"# : #"(?<![\p{L}\p{M}\p{N}])"#
        let trailing = endsWithDigit ? #"(?![\p{L}\p{M}\p{N}])(?!\.\p{N})"# : #"(?![\p{L}\p{M}\p{N}])"#
        let pattern = leading + NSRegularExpression.escapedPattern(for: needle) + trailing
        return try? NSRegularExpression(pattern: pattern)
    }

    /// Iterative Ratcliff/Obershelp similarity, bounded to operand length caps.
    static func similarityRatio(_ a: String, _ b: String) -> Double {
        guard isBoundedOperand(a), isBoundedOperand(b) else { return 0 }
        let charsA = Array(a), charsB = Array(b)
        let total = charsA.count + charsB.count
        guard total > 0 else { return 1 }
        return Double(2 * matchedCharacters(charsA, charsB)) / Double(total)
    }

    private static func matchedCharacters(_ a: [Character], _ b: [Character]) -> Int {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        var matched = 0
        var pending: [(Range<Int>, Range<Int>)] = [(0..<a.count, 0..<b.count)]
        while let (rangeA, rangeB) = pending.popLast() {
            guard !rangeA.isEmpty, !rangeB.isEmpty else { continue }
            let lenB = rangeB.count
            var bestOffsetA = 0, bestOffsetB = 0, bestLength = 0
            var previous = [Int](repeating: 0, count: lenB + 1)
            for (offsetA, indexA) in rangeA.enumerated() {
                var current = [Int](repeating: 0, count: lenB + 1)
                for (offsetB, indexB) in rangeB.enumerated() where a[indexA] == b[indexB] {
                    let length = previous[offsetB] + 1
                    current[offsetB + 1] = length
                    if length > bestLength {
                        bestLength = length
                        bestOffsetA = offsetA + 1 - length
                        bestOffsetB = offsetB + 1 - length
                    }
                }
                previous = current
            }
            guard bestLength > 0 else { continue }
            matched += bestLength
            let matchStartA = rangeA.lowerBound + bestOffsetA
            let matchEndA = matchStartA + bestLength
            let matchStartB = rangeB.lowerBound + bestOffsetB
            let matchEndB = matchStartB + bestLength
            if matchEndA < rangeA.upperBound && matchEndB < rangeB.upperBound {
                pending.append((matchEndA..<rangeA.upperBound, matchEndB..<rangeB.upperBound))
            }
            if rangeA.lowerBound < matchStartA && rangeB.lowerBound < matchStartB {
                pending.append((rangeA.lowerBound..<matchStartA, rangeB.lowerBound..<matchStartB))
            }
        }
        return matched
    }

    static func changedSpanIsSimilar(wordsA: [String], wordsB: [String]) -> Bool {
        guard wordsA.count >= 2 || wordsB.count >= 2 else { return true }
        var prefixLen = 0
        while prefixLen < wordsA.count, prefixLen < wordsB.count,
              key(wordsA[prefixLen]) == key(wordsB[prefixLen]) {
            prefixLen += 1
        }
        var suffixLen = 0
        while suffixLen < (wordsA.count - prefixLen), suffixLen < (wordsB.count - prefixLen),
              key(wordsA[wordsA.count - 1 - suffixLen]) == key(wordsB[wordsB.count - 1 - suffixLen]) {
            suffixLen += 1
        }
        let sliceA = wordsA[prefixLen..<(wordsA.count - suffixLen)]
        let sliceB = wordsB[prefixLen..<(wordsB.count - suffixLen)]
        if sliceA.isEmpty && sliceB.isEmpty { return true }
        if sliceA.isEmpty != sliceB.isEmpty { return false }
        let rawA = sliceA.map(key).joined(), rawB = sliceB.map(key).joined()
        let phonA = sliceA.map(phoneticKey).joined(), phonB = sliceB.map(phoneticKey).joined()
        return max(similarityRatio(rawA, rawB), similarityRatio(phonA, phonB)) >= 0.5
    }

    private static func phoneticKey(_ s: String) -> String {
        var value = key(s)
        for (source, target) in [
            ("eaux", "o"), ("aux", "o"), ("eau", "o"), ("au", "o"),
            ("ph", "f"), ("ght", "t"), ("kn", "n"), ("wr", "r"),
            ("ck", "k"), ("qu", "kw"), ("oo", "u"), ("ee", "i"),
        ] {
            value = value.replacingOccurrences(of: source, with: target)
        }
        var collapsed = ""
        var previous: Character?
        for ch in value where ch != previous {
            collapsed.append(ch)
            previous = ch
        }
        return collapsed
    }

    static func isBothOccurringCloseNameVariant(
        wordsA: [String], wordsB: [String], text: String
    ) -> Bool {
        guard wordsA.count == wordsB.count else { return false }
        var diffIndex: Int?
        for index in wordsA.indices where wordsA[index] != wordsB[index] {
            if diffIndex != nil { return false }
            diffIndex = index
        }
        guard let index = diffIndex else { return false }
        let wordA = wordsA[index], wordB = wordsB[index]
        let foldA = key(wordA), foldB = key(wordB)
        guard !foldA.isEmpty, !foldB.isEmpty, foldA != foldB else { return false }
        let closeVariant = isOneEditDistance(foldA, foldB)
            || (givenNames.contains(foldA) && givenNames.contains(foldB))
        guard closeVariant else { return false }
        return wholeWordCount(wordA, in: text) > 0 && wholeWordCount(wordB, in: text) > 0
    }

    private static func isOneEditDistance(_ a: String, _ b: String) -> Bool {
        let charsA = Array(a), charsB = Array(b)
        if charsA.count == charsB.count {
            var diffs = 0
            for (lhs, rhs) in zip(charsA, charsB) where lhs != rhs {
                diffs += 1
                if diffs > 1 { return false }
            }
            return diffs == 1
        }
        if charsA.count + 1 == charsB.count {
            return isOneInsertion(shorter: charsA, longer: charsB)
        }
        if charsB.count + 1 == charsA.count {
            return isOneInsertion(shorter: charsB, longer: charsA)
        }
        return false
    }

    private static func isOneInsertion(shorter: [Character], longer: [Character]) -> Bool {
        var i = 0, j = 0, skipped = false
        while i < shorter.count, j < longer.count {
            if shorter[i] == longer[j] {
                i += 1
                j += 1
            } else if !skipped {
                skipped = true
                j += 1
            } else {
                return false
            }
        }
        return true
    }
}

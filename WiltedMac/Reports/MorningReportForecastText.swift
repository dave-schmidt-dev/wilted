import Foundation
import WiltedWeather

/// The spoken weather for one forecast period: the National Weather Service's detailed text
/// without wind speeds, directions or gusts, keeping a one-word "Breezy" or "Windy".
enum MorningReportForecastText {
    private static let windCharacters = ["Breezy", "Windy", "Blustery"]

    static func spokenForecast(_ period: NWSForecastPeriod) -> String {
        let sentences = splitSentences(period.detailedForecast)
        var spoken: [String] = []
        var keptWindCharacter = false

        for sentence in sentences {
            if mentionsWindSpeedOrGusts(sentence) {
                if let kept = textBeforeWind(in: sentence) {
                    spoken.append(kept + ".")
                    keptWindCharacter = keptWindCharacter || windCharacter(in: kept) != nil
                }
            } else {
                spoken.append(sentence)
                keptWindCharacter = keptWindCharacter || windCharacter(in: sentence) != nil
            }
        }

        if !keptWindCharacter, let adjective = windCharacter(in: period.shortForecast) {
            spoken.append(adjective + ".")
        }
        if !spoken.isEmpty {
            return spoken.joined(separator: " ")
        }

        let temperature = period.temperature.map(String.init) ?? "unknown"
        let level = period.isDaytime ? "high" : "low"
        return "\(period.shortForecast), \(level) near \(temperature)."
    }

    private static func splitSentences(_ text: String) -> [String] {
        var sentences: [String] = []
        var start = text.startIndex

        for index in text.indices where ".!?".contains(text[index]) {
            let next = text.index(after: index)
            guard next == text.endIndex || text[next].isWhitespace else { continue }
            let sentence = text[start..<next].trimmingCharacters(in: .whitespacesAndNewlines)
            if !sentence.isEmpty { sentences.append(sentence) }
            start = next
        }

        let finalSentence = text[start...].trimmingCharacters(in: .whitespacesAndNewlines)
        if !finalSentence.isEmpty { sentences.append(finalSentence) }
        return sentences
    }

    private static func mentionsWindSpeedOrGusts(_ sentence: String) -> Bool {
        let lowercased = sentence.lowercased()
        return ["mph", "knots", "km/h"].contains { lowercased.contains($0) }
            || lowercased.contains("gust")
    }

    /// Words that only introduce the wind clause ("with a northwest wind"), dropped with it.
    private static let windLeadIns: Set<String> = [
        "with", "and", "a", "an", "light", "calm", "variable", "north", "south", "east", "west",
        "northeast", "northwest", "southeast", "southwest",
    ]

    /// The part of a sentence before its wind detail, so "Sunny, with a high near 45 and a
    /// northwest wind 10 to 15 mph." keeps "Sunny, with a high near 45" and "Breezy, with a
    /// west wind 15 to 20 mph." keeps "Breezy". `nil` when nothing but the wind remains.
    private static func textBeforeWind(in sentence: String) -> String? {
        let pattern = #"\b(winds?|gusts?)\b(?!\s+chill)|\bmph\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: sentence, range: NSRange(sentence.startIndex..., in: sentence)),
              let range = Range(match.range, in: sentence) else { return nil }
        var words = sentence[..<range.lowerBound].split(whereSeparator: \.isWhitespace).map(String.init)
        while let last = words.last,
              windLeadIns.contains(last.lowercased().trimmingCharacters(in: .punctuationCharacters)) {
            words.removeLast()
        }
        let kept = words.joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: ", ").union(.whitespaces))
        return kept.isEmpty ? nil : kept
    }

    private static func windCharacter(in text: String) -> String? {
        let matches = windCharacters.compactMap { word -> (String.Index, String)? in
            text.range(of: word, options: .caseInsensitive).map { ($0.lowerBound, word) }
        }
        return matches.min { $0.0 < $1.0 }?.1
    }
}

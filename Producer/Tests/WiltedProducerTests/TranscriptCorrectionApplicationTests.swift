import Foundation
import Testing
import WiltedDomain
@testable import WiltedProducer

@Suite("Transcript correction application")
struct TranscriptCorrectionApplicationTests {
    private func replacement(_ from: String, _ to: String) -> TranscriptCorrection.Replacement {
        TranscriptCorrection.Replacement(from: from, to: to, rule: "c", why: "synthetic fixture")
    }

    @Test func aDistantWordDoesNotTurnAVersionIntoAUnitOrScore() {
        let text = "The point is that Orion version 6-2 has a new entry point."
        #expect(TranscriptCorrection.guardReplacement("6-2", "6.2", text: text) == nil)
        for context in ["We won 6-2.", "They led 6-2.", "The vote was 6-2.", "We counted 6-2 extra points."] {
            #expect(TranscriptCorrection.guardReplacement("6-2", "6.2", text: context) != nil)
        }
        #expect(TranscriptCorrection.guardReplacement("Score 63", "Score 6.3", text: "Score 63.") != nil)
    }

    @Test func productCostsNeedCorroborationAndNeverChangeAmounts() {
        let mentions = "We use 7.3 with 7.3 available on all models. "
        let asking = "What did 7-3 cost? The newer model is faster."
        #expect(TranscriptCorrection.guardReplacement("7-3", "7.3", text: mentions + asking) == nil)
        for text in [
            asking, mentions + "It cost 7-3.", mentions + "The model was $7-3.",
            mentions + "We paid 7-3 dollars.", mentions + "The version 7-3 costs 9 euros and 7-3 dollars.",
            "The replacement was $7-3.", "The asking price was 7-3€.",
        ] {
            #expect(TranscriptCorrection.guardReplacement("7-3", "7.3", text: text) != nil)
        }
    }

    @Test func unicodeWordBoundariesRejectAccentedFragmentsAndApplyFullAccentedNames() throws {
        let decomposed = "Beyonce\u{0301}"
        var cues = [
            try TranscriptCue(
                startSeconds: 0,
                endSeconds: 3,
                text: "Beyoncé visited Montréal café with Søren, François and \(decomposed)."
            ),
            try TranscriptCue(
                startSeconds: 3,
                endSeconds: 6,
                text: "Sinisa Zec discussed 1.63 Astra and 63.5 metrics."
            ),
        ]
        let originalCues = cues
        var text: String? = cues.map(\.text).joined(separator: " ")
        let originalText = text

        for fragment in ["Beyonc", "Beyonce", "caf", "real", "Montr", "ren", "ois"] {
            #expect(TranscriptCorrection.wholeWordCount(fragment, in: cues[0].text) == 0,
                    "accented fragment \(fragment) must not match as a whole word")
            #expect(TranscriptCorrection.guardReplacement(fragment, "Replaced", text: cues[0].text)
                == "not in transcript")
        }
        #expect(TranscriptCorrection.wholeWordCount("63 Astra", in: cues[1].text) == 0)
        #expect(TranscriptCorrection.wholeWordCount("63", in: cues[1].text) == 0)

        let fragmentApplied = TranscriptCorrection.apply(
            [
                replacement("Beyonc", "Beyonce"),
                replacement("Beyonce", "Beyoncé"),
                replacement("caf", "cafe"),
                replacement("real", "reel"),
                replacement("63 Astra", "6.3 Astra"),
                replacement("63", "6.3"),
            ],
            cues: &cues,
            text: &text
        )
        #expect(fragmentApplied == 0)
        #expect(cues == originalCues)
        #expect(text == originalText)

        var accentedCues = [
            try TranscriptCue(startSeconds: 0, endSeconds: 2, text: "Sinisa Zec praised Beyonce."),
        ]
        var accentedText: String? = "Sinisa Zec praised Beyonce."
        let applied = TranscriptCorrection.apply(
            [replacement("Sinisa Zec", "Siniša Zec"), replacement("Beyonce", "Beyoncé")],
            cues: &accentedCues,
            text: &accentedText
        )
        #expect(applied == 2)
        #expect(accentedCues[0].text == "Siniša Zec praised Beyoncé.")
        #expect(accentedText == "Siniša Zec praised Beyoncé.")
    }

    @Test func applyPreservesTimingSpeakerRawTextWordsAndExactWhitespaceOnSafeEdits() throws {
        let cue0Words = [
            try TranscriptWord(startSeconds: 0.1, endSeconds: 0.6, text: "Amadei", rawText: " Amadei "),
            try TranscriptWord(startSeconds: 0.7, endSeconds: 1.4, text: "6-2", rawText: "6-2"),
        ]
        let cue1Words = [
            try TranscriptWord(
                startSeconds: 2.2,
                endSeconds: 3.8,
                text: "example.com/slash/offer",
                rawText: "example.com/slash/offer"
            ),
        ]
        var cues = [
            try TranscriptCue(
                startSeconds: 0.0,
                endSeconds: 2.0,
                text: "Amadei reviewed version 6-2.",
                speaker: "Host One",
                rawText: "raw-cue-zero-unmodified",
                words: cue0Words
            ),
            try TranscriptCue(
                startSeconds: 2.0,
                endSeconds: 4.5,
                text: "Visit example.com/slash offer or /slash today.",
                speaker: "Guest Two",
                rawText: "raw-cue-one-unmodified",
                words: cue1Words
            ),
        ]
        var text: String? = "  Amadei reviewed version 6-2.\n\nVisit example.com/slash offer or /slash today.\n"

        #expect(TranscriptCorrection.instruction.contains("Include the host and the following path"))
        let firstReply = try #require(TranscriptCorrection.parse(reply: #"""
        {"replace":[
            {"from":"Amadei","to":"Amodei","rule":"c","why":"name"},
            {"from":"6-2","to":"6.2","rule":"b","why":"version"},
            {"from":"example.com/slash offer","to":"example.com/offer","rule":"e","why":"spoken url"},
            {"from":"/slash","to":"/","rule":"e","why":"literal path"}
        ]}
        """#))
        let secondReply = firstReply
        let (agreed, held) = TranscriptCorrection.agreeingCandidates(firstReply, secondReply)
        #expect(held == 0)
        #expect(agreed.count == 4)

        let retainedText = cues.map(\.text).joined(separator: "\n")
        let accepted = agreed.filter {
            TranscriptCorrection.guardReplacement($0.from, $0.to, text: retainedText) == nil
        }
        #expect(accepted.map(\.from) == ["Amadei", "6-2", "example.com/slash offer"])

        let applied = TranscriptCorrection.apply(accepted, cues: &cues, text: &text)
        #expect(applied == 3)
        #expect(cues[0].text == "Amodei reviewed version 6.2.")
        #expect(cues[1].text == "Visit example.com/offer or /slash today.")
        #expect(text == "  Amodei reviewed version 6.2.\n\nVisit example.com/offer or /slash today.\n")

        #expect(cues[0].startSeconds == 0.0 && cues[0].endSeconds == 2.0)
        #expect(cues[0].speaker == "Host One")
        #expect(cues[0].rawText == "raw-cue-zero-unmodified")
        #expect(cues[0].words == cue0Words)

        #expect(cues[1].startSeconds == 2.0 && cues[1].endSeconds == 4.5)
        #expect(cues[1].speaker == "Guest Two")
        #expect(cues[1].rawText == "raw-cue-one-unmodified")
        #expect(cues[1].words == cue1Words)
    }

    @Test func applyPreservesCanonicalBytesOutsideChangedRanges() throws {
        let decomposedCue = "Cafe\u{0301} introduced Amadei; Cafe\u{0301} stayed."
        let composedTranscript = "Café introduced Amadei; Café stayed."
        var cues = [try TranscriptCue(startSeconds: 0, endSeconds: 3, text: decomposedCue)]
        var text: String? = composedTranscript

        #expect(TranscriptCorrection.apply(
            [replacement("Amadei", "Amodei")], cues: &cues, text: &text
        ) == 1)
        #expect(cues[0].text == "Cafe\u{0301} introduced Amodei; Cafe\u{0301} stayed.")
        #expect(Array(text!.utf8) == Array("Café introduced Amodei; Café stayed.".utf8))
    }

    @Test func applyPreventsCascadingChainsRejectsConflictingSourcesAndResolvesOverlapsDeterministically() throws {
        var singleCues = [try TranscriptCue(startSeconds: 0, endSeconds: 2, text: "Alton spoke.")]
        var singleText: String? = "Alton spoke."
        let singleApplied = TranscriptCorrection.apply(
            [replacement("Alton", "Dalton"), replacement("Dalton", "Danton")],
            cues: &singleCues,
            text: &singleText
        )
        #expect(singleApplied == 1)
        #expect(singleCues[0].text == "Dalton spoke.")
        #expect(singleText == "Dalton spoke.")

        var bothCues = [try TranscriptCue(startSeconds: 0, endSeconds: 2, text: "Alton met Dalton.")]
        var bothText: String? = "Alton met Dalton."
        let bothApplied = TranscriptCorrection.apply(
            [replacement("Alton", "Dalton"), replacement("Dalton", "Danton")],
            cues: &bothCues,
            text: &bothText
        )
        #expect(bothApplied == 2)
        #expect(bothCues[0].text == "Dalton met Danton.")
        #expect(bothText == "Dalton met Danton.")

        var overlapCues = [try TranscriptCue(startSeconds: 0, endSeconds: 2, text: "Alpha Beta Gamma.")]
        var overlapText: String? = "Alpha Beta Gamma."
        let overlapApplied = TranscriptCorrection.apply(
            [replacement("Beta Gamma", "Beta G"), replacement("Alpha Beta", "A Beta")],
            cues: &overlapCues,
            text: &overlapText
        )
        #expect(overlapApplied == 1)
        #expect(overlapCues[0].text == "A Beta Gamma.")
        #expect(overlapText == "A Beta Gamma.")

        var conflictCues = [try TranscriptCue(startSeconds: 0, endSeconds: 2, text: "Amadei spoke.")]
        var conflictText: String? = "Amadei spoke."
        let conflictApplied = TranscriptCorrection.apply(
            [replacement("Amadei", "Amodei"), replacement("Amadei", "Amoday")],
            cues: &conflictCues,
            text: &conflictText
        )
        #expect(conflictApplied == 0)
        #expect(conflictCues[0].text == "Amadei spoke.")
        #expect(conflictText == "Amadei spoke.")
    }

    @Test func applyRejectsCrossCueSplitMatchesWithoutCreatingTextOnlyEdits() throws {
        var splitOnlyCues = [
            try TranscriptCue(startSeconds: 0, endSeconds: 1.5, text: "We interviewed Mark"),
            try TranscriptCue(startSeconds: 1.5, endSeconds: 3.0, text: "Kern yesterday."),
        ]
        var splitOnlyText: String? = "We interviewed Mark Kern yesterday."
        let splitApplied = TranscriptCorrection.apply(
            [replacement("Mark Kern", "Mark Kurn")],
            cues: &splitOnlyCues,
            text: &splitOnlyText
        )
        #expect(splitApplied == 0)
        #expect(splitOnlyCues.map(\.text) == ["We interviewed Mark", "Kern yesterday."])
        #expect(splitOnlyText == "We interviewed Mark Kern yesterday.")

        var mixedCues = [
            try TranscriptCue(startSeconds: 0, endSeconds: 1.5, text: "We interviewed Mark"),
            try TranscriptCue(startSeconds: 1.5, endSeconds: 3.0, text: "Kern and Amadei."),
        ]
        var mixedText: String? = "We interviewed Mark Kern and Amadei."
        let mixedApplied = TranscriptCorrection.apply(
            [replacement("Mark Kern", "Mark Kurn"), replacement("Amadei", "Amodei")],
            cues: &mixedCues,
            text: &mixedText
        )
        #expect(mixedApplied == 1)
        #expect(mixedCues.map(\.text) == ["We interviewed Mark", "Kern and Amodei."])
        #expect(mixedText == "We interviewed Mark Kern and Amodei.")
    }

    @Test func applyRetainsOriginalTextAndRetainedCuesWhenDroppedCuesBreakCorrespondence() throws {
        let retained = [
            try TranscriptCue(startSeconds: 0, endSeconds: 2, text: "Amadei opened."),
            try TranscriptCue(startSeconds: 4, endSeconds: 6, text: "Amadei closed."),
        ]
        let mismatchedTexts = [
            "Amadei opened. Malformed dropped middle cue. Amadei closed.",
            "Dropped opening cue. Amadei opened. Amadei closed.",
            "Amadei opened. Amadei closed. Dropped trailing cue.",
            "Amadei opened. Amadei opened. Amadei closed.",
        ]
        for whole in mismatchedTexts {
            var cues = retained
            var text: String? = whole
            let applied = TranscriptCorrection.apply(
                [replacement("Amadei", "Amodei")],
                cues: &cues,
                text: &text
            )
            #expect(applied == 0)
            #expect(cues == retained)
            #expect(text == whole)
        }

        var emptyCues: [TranscriptCue] = []
        var standaloneText: String? = "Amadei without timed cues."
        #expect(TranscriptCorrection.apply([replacement("Amadei", "Amodei")], cues: &emptyCues, text: &standaloneText) == 0)
        #expect(standaloneText == "Amadei without timed cues.")
    }

    @Test func applyRollsBackAtomicallyAtThe8192ByteCueLimit() throws {
        let prefix = String(repeating: "x", count: TranscriptCue.maximumTextUTF8Bytes - 7) + " "
        let exactCueText = prefix + "Amadei"
        #expect(exactCueText.utf8.count == TranscriptCue.maximumTextUTF8Bytes)

        var fittingCues = [
            try TranscriptCue(startSeconds: 0, endSeconds: 2, text: exactCueText),
            try TranscriptCue(startSeconds: 2, endSeconds: 4, text: "Amadei second cue."),
        ]
        var fittingText: String? = fittingCues.map(\.text).joined(separator: " ")
        #expect(TranscriptCorrection.apply(
            [replacement("Amadei", "Amodei")],
            cues: &fittingCues,
            text: &fittingText
        ) == 1)
        #expect(fittingCues[0].text.hasSuffix("Amodei"))
        #expect(fittingCues[1].text == "Amodei second cue.")

        var overflowCues = [
            try TranscriptCue(startSeconds: 0, endSeconds: 2, text: exactCueText),
            try TranscriptCue(startSeconds: 2, endSeconds: 4, text: "Amadei second cue."),
        ]
        let originalOverflowCues = overflowCues
        var overflowText: String? = overflowCues.map(\.text).joined(separator: " ")
        let originalOverflowText = overflowText

        let applied = TranscriptCorrection.apply(
            [replacement("Amadei", "Amodei Extended")],
            cues: &overflowCues,
            text: &overflowText
        )
        #expect(applied == 0)
        #expect(overflowCues == originalOverflowCues)
        #expect(overflowText == originalOverflowText)
    }

    @Test func applyRevalidatesWholeTranscriptTextAndEncodedCueByteLimitsAtomically() throws {
        let textFiller = String(repeating: "w", count: 4_992)
        let baseTextCues = try (0..<100).map { index in
            try TranscriptCue(
                startSeconds: Double(index),
                endSeconds: Double(index + 1),
                text: "Amadei " + textFiller
            )
        }
        let baseWholeText = baseTextCues.map(\.text).joined(separator: " ")
        #expect(baseWholeText.utf8.count == Transcript.maximumTextUTF8Bytes - 1)

        var overflowTextCues = baseTextCues
        var overflowWholeText: String? = baseWholeText
        #expect(TranscriptCorrection.apply(
            [replacement("Amadei", "Amodeii")],
            cues: &overflowTextCues,
            text: &overflowWholeText
        ) == 0)
        #expect(overflowTextCues == baseTextCues)
        #expect(overflowWholeText == baseWholeText)

        var fittingTextCues = baseTextCues
        var fittingWholeText: String? = baseWholeText
        #expect(TranscriptCorrection.apply(
            [replacement("Amadei", "Amodei")],
            cues: &fittingTextCues,
            text: &fittingWholeText
        ) == 1)
        #expect(fittingWholeText?.utf8.count == Transcript.maximumTextUTF8Bytes - 1)

        // Build cues with small text but large rawText metadata so encoded cue JSON
        // sits exactly 10 bytes below the 1,000,000-byte domain limit while text is tiny.
        let heavyRaw = String(repeating: "r", count: 4_000)
        let sampleCue = try TranscriptCue(startSeconds: 100, endSeconds: 101, text: "Amadei spoke.", rawText: heavyRaw)
        let perCueEstimate = try JSONEncoder().encode([sampleCue]).count
        let initialCount = (Transcript.maximumCuesEncodedBytes - 5_000) / perCueEstimate
        var nearCapCues = try (0..<initialCount).map { index in
            try TranscriptCue(
                startSeconds: Double(index),
                endSeconds: Double(index + 1),
                text: "Amadei spoke.",
                rawText: heavyRaw
            )
        }
        while Transcript.maximumCuesEncodedBytes - (try JSONEncoder().encode(nearCapCues).count) > 4_500 {
            let nextIndex = nearCapCues.count
            nearCapCues.append(try TranscriptCue(
                startSeconds: Double(nextIndex),
                endSeconds: Double(nextIndex + 1),
                text: "Amadei spoke.",
                rawText: heavyRaw
            ))
        }
        let oneCharCue = try TranscriptCue(
            startSeconds: Double(nearCapCues.count),
            endSeconds: Double(nearCapCues.count + 1),
            text: "Amadei spoke.",
            rawText: "r"
        )
        let bytesWithOneR = try JSONEncoder().encode(nearCapCues + [oneCharCue]).count
        let tailRawCount = 1 + (Transcript.maximumCuesEncodedBytes - 10 - bytesWithOneR)
        nearCapCues.append(try TranscriptCue(
            startSeconds: Double(nearCapCues.count),
            endSeconds: Double(nearCapCues.count + 1),
            text: "Amadei spoke.",
            rawText: String(repeating: "r", count: tailRawCount)
        ))
        let calibratedBytes = try JSONEncoder().encode(nearCapCues).count
        #expect(calibratedBytes == Transcript.maximumCuesEncodedBytes - 10)

        let nearCapText = nearCapCues.map(\.text).joined(separator: " ")
        var overflowEncodedCues = nearCapCues
        var overflowEncodedText: String? = nearCapText
        #expect(TranscriptCorrection.apply(
            [replacement("Amadei", "Amodei Extended Spelling")],
            cues: &overflowEncodedCues,
            text: &overflowEncodedText
        ) == 0)
        #expect(overflowEncodedCues == nearCapCues)
        #expect(overflowEncodedText == nearCapText)

        var fittingEncodedCues = nearCapCues
        var fittingEncodedText: String? = nearCapText
        #expect(TranscriptCorrection.apply(
            [replacement("Amadei", "Amodei")],
            cues: &fittingEncodedCues,
            text: &fittingEncodedText
        ) == 1)
        #expect((try? TranscriptCueCodec.encode(fittingEncodedCues)) != nil)
    }
}

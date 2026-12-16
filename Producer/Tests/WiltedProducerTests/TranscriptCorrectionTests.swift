import Foundation
import os
import Testing
import WiltedDomain
@testable import WiltedProducer

@Suite("Transcript correction")
struct TranscriptCorrectionTests {
    private func replacement(_ from: String, _ to: String) -> TranscriptCorrection.Replacement {
        TranscriptCorrection.Replacement(from: from, to: to, rule: "c", why: "invented fixture")
    }

    /// A short synthetic sentence containing `from` exactly `places` times.
    private func fixtureText(from: String, places: Int) -> String {
        guard places > 0 else { return "They named nobody openly." }
        return Array(repeating: "They named \(from) openly.", count: places)
            .joined(separator: " ")
    }

    // MARK: Guard table

    /// Every row of the reference spike's expected verdicts. `accepts` false
    /// with a `reason` asserts the exact refusal reason; without one, any
    /// refusal is enough.
    @Test(arguments: [
        (from: "Amadei", to: "Amodei", places: 1, accepts: true, reason: nil as String?),
        (from: "Schumer", to: "Shumer", places: 9, accepts: true, reason: nil),
        (from: "Matt Kern", to: "Mark Kern", places: 1, accepts: true, reason: nil),
        (from: "Grums", to: "Grummz", places: 3, accepts: true, reason: nil),
        (from: "Claire Vaux", to: "Claire Vo", places: 1, accepts: true, reason: nil),
        (from: "How IAI", to: "How I AI", places: 1, accepts: true, reason: nil),
        (from: "6-2", to: "6.2", places: 1, accepts: true, reason: nil),
        (from: "63 Astra", to: "6.3 Astra", places: 7, accepts: true, reason: nil),
        (from: "open I AI", to: "OpenAI", places: 1, accepts: true, reason: nil),
        (from: "Chat GPT", to: "ChatGPT", places: 1, accepts: true, reason: nil),
        (from: "Powell Walter Networks", to: "Palo Alto Networks", places: 1, accepts: true, reason: nil),
        (from: "Magic Warrant", to: "Magic Quadrant", places: 1, accepts: true, reason: nil),
        (from: "Charlie XCX", to: "Charli XCX", places: 1, accepts: true, reason: nil),
        (from: "Thomas Kalnulki", to: "Tomas Kalnoky", places: 1, accepts: true, reason: nil),
        (from: "Dribble", to: "Dribbble", places: 4, accepts: true, reason: nil),
        (from: "Senisha Zetz", to: "Sinisa Zec", places: 1, accepts: true, reason: nil),
        (from: "Charlie", to: "Charli", places: 3, accepts: false,
         reason: "common first name, more than one place"),
        (from: "Tori", to: "Torey", places: 2, accepts: false,
         reason: "common first name, more than one place"),
        (from: "Mark", to: "Marques", places: 4, accepts: false, reason: nil),
        (from: "rubric", to: "Rubrik", places: 3, accepts: false,
         reason: "ordinary word, more than one place"),
        (from: "plod", to: "Plaud", places: 2, accepts: false,
         reason: "ordinary word, more than one place"),
        (from: "3.js", to: "Three.js", places: 1, accepts: false, reason: "digits changed"),
        (from: "Jochi", to: "Dzotsi", places: 1, accepts: false, reason: "not similar"),
        (from: "G twenty", to: "G20", places: 1, accepts: false, reason: nil),
        (from: "BNO", to: "B&O", places: 1, accepts: false, reason: "too short"),
        (from: "63", to: "6.3", places: 7, accepts: false, reason: "number only"),
        (from: "Emma", to: "Emma", places: 1, accepts: false, reason: "no-op"),
        (from: "Zebra", to: "Zebrah", places: 0, accepts: false, reason: "not in transcript"),
    ])
    func guardTableVerdicts(
        argument: (from: String, to: String, places: Int, accepts: Bool, reason: String?)
    ) {
        let text = fixtureText(from: argument.from, places: argument.places)
        let verdict = TranscriptCorrection.guardReplacement(argument.from, argument.to, text: text)
        if argument.accepts {
            #expect(verdict == nil, "\(argument.from) → \(argument.to) was refused: \(verdict ?? "")")
        } else {
            #expect(verdict != nil, "\(argument.from) → \(argument.to) was accepted")
            if let reason = argument.reason { #expect(verdict == reason) }
        }
    }

    // MARK: Agreement

    @Test func aPairProposedByOneReplyOnlyIsHeld() {
        let pair = replacement("Amadei", "Amodei")
        let result = TranscriptCorrection.agreeingCandidates([pair], [])
        #expect(result.candidates.isEmpty)
        #expect(result.held == 1)
    }

    @Test func aContainedPairAgreesWithItsShorterForm() {
        let short = replacement("Adrian", "Adrianne")
        let full = replacement("Adrian Lilly", "Adrianne Lilly")
        #expect(TranscriptCorrection.agrees(short, full))
        #expect(TranscriptCorrection.agrees(full, short))
        let result = TranscriptCorrection.agreeingCandidates([short], [full])
        #expect(result.candidates.count == 2)
        #expect(result.held == 0)
    }

    @Test func oneSpellingWithTwoDifferentCorrectionsIsHeld() {
        let singular = replacement("Gento Monsters", "Gentle Monster")
        let plural = replacement("Gento Monsters", "Gentle Monsters")
        let other = replacement("Amadei", "Amodei")
        let result = TranscriptCorrection.agreeingCandidates([singular, other], [plural, other])
        #expect(result.candidates == [other])
        #expect(result.held == 2)
    }

    @Test func aCorrectionSlowerThanTheLimitIsCancelledAndYieldsNothing() async {
        let slow = Task<[TranscriptCorrection.Replacement]?, Never> {
            do { try await Task.sleep(for: .seconds(30)); return [] } catch { return nil }
        }
        let fast = Task<[TranscriptCorrection.Replacement]?, Never> { [] }
        let stages = OSAllocatedUnfairLock<[String]>(initialState: [])
        let result = await PodcastPreparationPipeline.awaitTranscriptCorrections(
            plan: .init(prompt: "p"), first: slow, second: fast, limit: .milliseconds(50),
            onStatus: { progress in stages.withLock { $0.append(progress.stage) } })
        #expect(result.0 == nil)
        #expect(result.1 == [])
        #expect(stages.withLock { $0 } == ["transcript.correct.wait"])
    }

    @Test func identicalPairsInBothRepliesMakeOneCandidate() {
        let pair = replacement("Amadei", "Amodei")
        let result = TranscriptCorrection.agreeingCandidates([pair], [pair])
        #expect(result.candidates == [pair])
        #expect(result.held == 0)
    }

    // MARK: Apply

    @Test func applyReplacesWholeWordsLongestFirstKeepingCueShape() throws {
        var cues = [
            try TranscriptCue(startSeconds: 0, endSeconds: 2, text: "Mark Kern spoke about Marketing."),
            try TranscriptCue(startSeconds: 2, endSeconds: 4, text: "Amadei too."),
        ]
        var text: String? = "Mark Kern spoke about Marketing. Amadei too."
        let applied = TranscriptCorrection.apply(
            [replacement("Mark", "Marc"), replacement("Mark Kern", "Mark Kurn"), replacement("Amadei", "Amodei")],
            cues: &cues, text: &text)
        #expect(applied == 3)
        #expect(cues.count == 2)
        #expect(cues[0].startSeconds == 0 && cues[0].endSeconds == 2)
        #expect(cues[1].startSeconds == 2 && cues[1].endSeconds == 4)
        // Longest first: "Mark Kern" becomes "Mark Kurn" before "Mark" replaces
        // what remains of it, and "Marketing" is never touched.
        #expect(cues[0].text == "Marc Kurn spoke about Marketing.")
        #expect(cues[1].text == "Amodei too.")
        #expect(text == "Marc Kurn spoke about Marketing. Amodei too.")
    }

    @Test func applyCountsOccurrencesOutsideLongerWordsOnly() {
        #expect(TranscriptCorrection.wholeWordCount("Mark", in: "Mark and Marketing.") == 1)
        #expect(TranscriptCorrection.wholeWordCount("63", in: "Version 63 and 6.3 differ.") == 1)
        #expect(TranscriptCorrection.replacingWholeWords(in: "Marketing", from: "Mark", to: "Marc") == nil)
        #expect(TranscriptCorrection.replacingWholeWords(in: "Say 63 twice: 63", from: "63", to: "6.3")
            == "Say 6.3 twice: 6.3")
    }

    // MARK: Reply parsing

    @Test func parseToleratesProseAroundTheJSONObject() {
        let reply = """
            Sure, here is my answer:
            {"replace":[{"from":"Amadei","to":"Amodei","rule":"c","why":"the invented chief"}],"unsure":[{"name":"Zetz","line":3,"context":"invented","query":"Zetz invented"}]}
            Hope that helps.
            """
        #expect(TranscriptCorrection.parse(reply: reply)
            == [TranscriptCorrection.Replacement(from: "Amadei", to: "Amodei", rule: "c", why: "the invented chief")])
    }

    @Test func parseRejectsRepliesWithoutAJSONObject() {
        #expect(TranscriptCorrection.parse(reply: "no json here at all") == nil)
        #expect(TranscriptCorrection.parse(reply: #"{"replace":"#) == nil)
    }

    // MARK: Prompt

    @Test func promptCarriesTitleBoundedNotesAndNumberedCues() {
        let cues = [
            LabellerCue(id: 0, start: 0, end: 2, text: "First invented line."),
            LabellerCue(id: 1, start: 2, end: 4, text: "Second invented line."),
        ]
        let prompt = TranscriptCorrection.prompt(episodeTitle: "Invented Show", showNotes: nil, cues: cues)
        #expect(prompt.hasPrefix(TranscriptCorrection.instruction))
        #expect(prompt.contains("TITLE: Invented Show"))
        #expect(!prompt.contains("SHOW NOTES"))
        #expect(prompt.contains("TRANSCRIPT:\n1. First invented line.\n2. Second invented line."))

        let noted = TranscriptCorrection.prompt(
            episodeTitle: "Invented Show",
            showNotes: "Host notes. " + String(repeating: "n", count: 5_000),
            cues: [])
        #expect(noted.contains("SHOW NOTES:\nHost notes."))
        #expect(!noted.contains(String(repeating: "n", count: TranscriptCorrection.maximumShowNotesCharacters + 1)))
    }

    @Test func theCorrectionModelAndLevelAreFixed() {
        #expect(TranscriptCorrection.modelID == "deepseek-v4.1-flash")
        #expect(TranscriptCorrection.level == "low")
    }
}

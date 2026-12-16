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

    /// Verify the exact refusal reason where the reference cases specify one.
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

    @Test func guardRejectsRepeatedCaseOnlyEdits() {
        for (from, to, places) in [
            ("focus", "Focus", 3),
            ("Openai", "OpenAI", 2),
            ("Relay", "RELAY", 3),
            ("open source", "Open Source", 2),
        ] {
            let text = fixtureText(from: from, places: places)
            #expect(TranscriptCorrection.guardReplacement(from, to, text: text) != nil,
                    "repeated case-only \(from) → \(to) should be refused")
        }
        #expect(TranscriptCorrection.guardReplacement("Widon", "Widon!", text: "A new Widon.") != nil)
    }

    @Test func guardBlocksUngroundedCloseNameVariantsWhenBothSpellingsOccur() {
        let contrastingSuffixT = "Huber opened the panel. "
            + Array(repeating: "Hubert answered clearly.", count: 5).joined(separator: " ")
        #expect(TranscriptCorrection.guardReplacement("Huber", "Hubert", text: contrastingSuffixT) != nil)
        #expect(TranscriptCorrection.guardReplacement("Hubert", "Huber", text: contrastingSuffixT) != nil)

        let contrastingDoubleT = Array(repeating: "Bret asked a question.", count: 4).joined(separator: " ")
            + " Brett replied once."
        #expect(TranscriptCorrection.guardReplacement("Bret", "Brett", text: contrastingDoubleT) != nil)
        #expect(TranscriptCorrection.guardReplacement("Brett", "Bret", text: contrastingDoubleT) != nil)

        let fullNameBothPresent = "Bret Mercer introduced the topic. Brett Mercer wrapped up."
        #expect(TranscriptCorrection.guardReplacement("Bret Mercer", "Brett Mercer", text: fullNameBothPresent) != nil)

        let givenNamePair = "Steven joined early and Stephen joined late."
        #expect(TranscriptCorrection.guardReplacement("Steven", "Stephen", text: givenNamePair) != nil)
    }

    @Test func guardContrastsRetainedOccurrenceCounts() {
        #expect(TranscriptCorrection.guardReplacement("Amadei", "Amodei", text: "Only retained cues remain.")
            == "not in transcript")
        #expect(TranscriptCorrection.guardReplacement("plod", "Plaud", text: fixtureText(from: "plod", places: 1))
            == nil)
        #expect(TranscriptCorrection.guardReplacement("plod", "Plaud", text: fixtureText(from: "plod", places: 2))
            == "ordinary word, more than one place")
        #expect(TranscriptCorrection.guardReplacement("Amadei", "Amodei", text: fixtureText(from: "Amadei", places: 40))
            == nil)
        #expect(TranscriptCorrection.guardReplacement("Amadei", "Amodei", text: fixtureText(from: "Amadei", places: 41))
            == "too many places")
    }

    @Test func guardAcceptsNearHomophonesAndRejectsUnrelatedOrAggressiveProductChanges() {
        for (from, to) in [
            ("Kora Vane", "Cora Vayne"),
            ("Fenix", "Phoenix"),
            ("Astra 4-5", "Astra 4.5"),
            ("Python 311", "Python 3.11"),
            ("18-2", "18.2"),
        ] {
            let text = fixtureText(from: from, places: 1)
            #expect(TranscriptCorrection.guardReplacement(from, to, text: text) == nil,
                    "\(from) → \(to) should be accepted")
        }

        for (from, to) in [
            ("63 Astra", "6.3 Astra"),
            ("GPT-63 Astra", "GPT-6.3 Astra"),
            ("Python 311", "Python 3.11"),
        ] {
            #expect(TranscriptCorrection.guardReplacement(from, to, text: "We tested \(from) today.") == nil)
        }

        for (from, to, places) in [
            ("their", "there", 2),
            ("peek", "peak", 3),
            ("Orbit Sonnet", "Orbit Opus", 1),
            ("Nimbus Air", "Nimbus Pro", 1),
            ("Acme Flash", "Acme Max", 1),
            ("Christopher Nolan", "Christopher Walken", 1),
            ("Orbit Watch", "Orbit Watch Ultra", 1),
            ("Orbit Watch Ultra", "Orbit Watch", 1),
            ("Astra 3", "Astra 4", 1),
            ("Astra", "Astra 4", 1),
            ("Astra 6.3", "Astra 63", 1),
            ("Astra 1.25", "Astra 12.5", 1),
        ] {
            let text = fixtureText(from: from, places: places)
            #expect(TranscriptCorrection.guardReplacement(from, to, text: text) != nil,
                    "\(from) → \(to) should be refused")
        }
    }

    @Test func guardHoldsBareNumberChangesInScoreDateAndMoneyContexts() {
        for text in [
            "The final score was 6-2.",
            "On 6-2-2026 we talked.",
            "Ticket prices are $6-2 for students.",
            "Version 6-2 and a score of 6-2.",
        ] {
            #expect(TranscriptCorrection.guardReplacement("6-2", "6.2", text: text) != nil,
                    "numeric change should be held in: \(text)")
        }
        #expect(TranscriptCorrection.guardReplacement("63 seats", "6.3 seats", text: "We booked 63 seats.") != nil)
    }

    @Test func guardProtectsDatesMoneyAndScores() {
        for (from, to) in [
            ("2026-12-16", "2026.12.16"),
            ("12-25", "12.25"),
            ("04-15", "04.15"),
            ("March 12", "March 1.2"),
            ("Dec 25", "Dec 2.5"),
            ("12th build", "1.2th build"),
            ("2026 release", "20.26 release"),
            ("$10.50", "$105.0"),
            ("$10.50", "10.50"),
            ("$50 plan", "$5.0 plan"),
            ("100 dollars", "1.00 dollars"),
            ("1,200", "1.200"),
            ("3/4", "3.4"),
            ("21/17", "21.17"),
        ] {
            let text = ["12-25", "04-15"].contains(from)
                ? "The date \(from) was mentioned during the recap."
                : "The host mentioned \(from) during the recap."
            #expect(TranscriptCorrection.guardReplacement(from, to, text: text) != nil,
                    "unsafe date/money/score \(from) → \(to) should be refused")
        }
    }

    @Test func guardAcceptsClearSpokenURLRedundantSlashAndRefusesLiteralPaths() {
        for (from, to) in [
            ("example.com/slash offer", "example.com/offer"),
            ("example.com slash/offer", "example.com/offer"),
            ("https://www.example.com/slash deals", "https://www.example.com/deals"),
            ("acme.co.uk/podcast/slash start", "acme.co.uk/podcast/start"),
        ] {
            let text = "Visit \(from) for details."
            #expect(TranscriptCorrection.guardReplacement(from, to, text: text) == nil,
                    "spoken URL \(from) → \(to) should be accepted")
        }

        for (from, to) in [
            ("/slash", "/"),
            ("/slash", "slash"),
            ("/slash/commands", "/commands"),
            ("example.com/slash/offer", "example.com/offer"),
            ("site.example/slash/help", "site.example/help"),
            ("example.com/slash", "example.com"),
            ("example.com/slash", "example.com/"),
            ("https://example.com/slash/offer", "https://other.com/offer"),
        ] {
            let text = "Type \(from) in the terminal."
            #expect(TranscriptCorrection.guardReplacement(from, to, text: text) != nil,
                    "literal or mismatched path \(from) → \(to) should be refused")
        }
    }

    // MARK: Agreement

    @Test func aPairProposedByOneReplyOnlyIsHeld() {
        let pair = replacement("Amadei", "Amodei")
        let result = TranscriptCorrection.agreeingCandidates([pair], [])
        #expect(result.candidates.isEmpty)
        #expect(result.held == 1)
    }

    @Test func unequalScopesAndChangedSurnameExtensionsAreBothHeld() {
        let short = replacement("Nuvren", "Nuvrenna")
        let full = replacement("Nuvren Vell", "Nuvrenna Vell")
        #expect(!TranscriptCorrection.agrees(short, full))
        #expect(!TranscriptCorrection.agrees(full, short))
        let unequal = TranscriptCorrection.agreeingCandidates([short], [full])
        #expect(unequal.candidates.isEmpty)
        #expect(unequal.held == 2)

        let changedTargetScope = replacement("Nuvren", "Nuvrenna Vell")
        #expect(!TranscriptCorrection.agrees(short, changedTargetScope))
        let extended = TranscriptCorrection.agreeingCandidates([short], [changedTargetScope])
        #expect(extended.candidates.isEmpty)
        #expect(extended.held == 2)

        let caseMismatch = TranscriptCorrection.agreeingCandidates(
            [replacement("open I AI", "OpenAI")],
            [replacement("open I AI", "Openai")]
        )
        #expect(caseMismatch.candidates.isEmpty)
        #expect(caseMismatch.held == 2)
    }

    @Test func oneSpellingWithTwoDifferentCorrectionsIsHeld() {
        let singular = replacement("Gento Monsters", "Gentle Monster")
        let plural = replacement("Gento Monsters", "Gentle Monsters")
        let other = replacement("Amadei", "Amodei")
        let result = TranscriptCorrection.agreeingCandidates([singular, other], [plural, other])
        #expect(result.candidates == [other])
        #expect(result.held == 2)
    }

    @Test func sameSourceConflictWithinOneReplyIsRejectedEvenWithAMatchingAlternativeInBoth() {
        let matching = replacement("Gento Monsters", "Gentle Monsters")
        let conflicting = replacement("Gento Monsters", "Gentle Monster")
        let settledOther = replacement("Amadei", "Amodei")
        let result = TranscriptCorrection.agreeingCandidates(
            [conflicting, matching, settledOther],
            [matching, settledOther]
        )
        #expect(result.candidates == [settledOther])
        #expect(result.held == 3)
    }

    @Test func aCorrectionSlowerThanTheLimitReturnsWithoutWaitingForUncooperativeSenders() async {
        let attempt = TranscriptCorrectionAttempt()
        let pending = SuspendedCorrectionReplies()
        let metadata = TranscriptCorrectionAttempt.Metadata(
            destination: "provider", provider: "opencodeGoKey", modelID: "m", level: "low")
        let stages = OSAllocatedUnfairLock<[String]>(initialState: [])
        let first = await attempt.startCloud(cueTexts: ["retained cue"], metadata: metadata,
                                             first: { await pending.send(onStarted: $0) },
                                             second: { await pending.send(onStarted: $0) })
        #expect(first == .started)
        await pending.waitForStarts(2)
        let result = await attempt.wait(limit: .milliseconds(50)) { progress in
            stages.withLock { $0.append(progress.stage) }
        }
        #expect(result.end == .deadline)
        #expect(result.first == nil && result.second == nil)
        #expect(result.requestStarts == 2)

        await pending.releaseAll(with: .init(replacements: [], failureReason: nil))
        await pending.waitForReturns(2)
        let late = await attempt.wait(limit: .seconds(1)) { _ in }
        #expect(late.end == .deadline)
        #expect(late.first == nil && late.second == nil)
        #expect(await pending.returnedAfterCancellation == 2)
        #expect(stages.withLock { $0 } == ["transcript.correct.wait"])
    }

    @Test func aSilentCloudPairReportsProgressUntilBothRepliesArrive() async {
        let attempt = TranscriptCorrectionAttempt()
        let pending = SuspendedCorrectionReplies()
        let metadata = TranscriptCorrectionAttempt.Metadata(
            destination: "provider", provider: "opencodeGoKey", modelID: "m", level: "low")
        let updates = OSAllocatedUnfairLock<[String]>(initialState: [])
        _ = await attempt.startCloud(cueTexts: ["retained cue"], metadata: metadata,
                                     first: { await pending.send(onStarted: $0) },
                                     second: { await pending.send(onStarted: $0) })
        await pending.waitForStarts(2)
        let result = await attempt.wait(limit: .seconds(5), heartbeat: .milliseconds(10)) { progress in
            let second = updates.withLock { $0.append(progress.stage); return $0.count == 2 }
            if second { Task { await pending.releaseAll(with: .init(replacements: [], failureReason: nil)) } }
        }
        await pending.releaseAll(with: .init(replacements: [], failureReason: nil))
        #expect(result.end == .replies)
        #expect(result.requestStarts == 2)
        let stages = updates.withLock { $0 }
        #expect(stages.count >= 2)
        #expect(stages.allSatisfy { $0 == "transcript.correct.wait" })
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
        #expect(applied == 2)
        #expect(cues.count == 2)
        #expect(cues[0].startSeconds == 0 && cues[0].endSeconds == 2)
        #expect(cues[1].startSeconds == 2 && cues[1].endSeconds == 4)
        // Longest first without cascading: "Mark Kern" becomes "Mark Kurn" once,
        // overlapping "Mark" does not rewrite the result, and "Marketing" is untouched.
        #expect(cues[0].text == "Mark Kurn spoke about Marketing.")
        #expect(cues[1].text == "Amodei too.")
        #expect(text == "Mark Kurn spoke about Marketing. Amodei too.")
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

    @Test func parseEnforcesPairCountOperandLengthAndStructuralValidity() {
        let maxFrom = String(repeating: "A", count: 128)
        let maxTo = String(repeating: "B", count: 128)
        let atOperandCap = #"{"replace":[{"from":"\#(maxFrom)","to":"\#(maxTo)","rule":"c","why":"ok"}]}"#
        #expect(TranscriptCorrection.parse(reply: atOperandCap)?.count == 1)

        let overFrom = String(repeating: "A", count: 129)
        let overTo = String(repeating: "B", count: 129)
        #expect(TranscriptCorrection.parse(reply: #"{"replace":[{"from":"\#(overFrom)","to":"ok"}]}"#) == nil)
        #expect(TranscriptCorrection.parse(reply: #"{"replace":[{"from":"ok","to":"\#(overTo)"}]}"#) == nil)

        let entries128 = (0..<128).map { #"{"from":"Name\#($0)","to":"Fixed\#($0)"}"# }.joined(separator: ",")
        #expect(TranscriptCorrection.parse(reply: "{\"replace\":[\(entries128)]}")?.count == 128)

        let entries129 = (0..<129).map { #"{"from":"Name\#($0)","to":"Fixed\#($0)"}"# }.joined(separator: ",")
        #expect(TranscriptCorrection.parse(reply: "{\"replace\":[\(entries129)]}") == nil)

        #expect(TranscriptCorrection.parse(reply: #"{"replace":[{"from":"","to":""}]}"#) == nil)
        #expect(TranscriptCorrection.parse(reply: #"{"replace":[{"from":"   ","to":"Amodei"}]}"#) == nil)
        #expect(TranscriptCorrection.parse(reply: #"{"replace":[{"from":"Amadei"}]}"#) == nil)
        #expect(TranscriptCorrection.parse(reply: #"{"replace":[{"from":1,"to":"Amodei"}]}"#) == nil)
        #expect(TranscriptCorrection.parse(reply: #"{"replace":[{"from":"Amadei","to":"Amodei","rule":9}]}"#) == nil)
        #expect(TranscriptCorrection.parse(reply: #"{"replace":[{"from":"Ama\ndei","to":"Amodei"}]}"#) == nil)
        #expect(TranscriptCorrection.parse(reply: #"{"replace":[],"unsure":"bad"}"#) == nil)
        #expect(TranscriptCorrection.parse(reply: #"{"replace":[],"unsure":[{}]}"#) == nil)
        let sevenUnsure = (0..<7).map { #"{"name":"Invented\#($0)"}"# }.joined(separator: ",")
        #expect(TranscriptCorrection.parse(reply: "{\"replace\":[],\"unsure\":[\(sevenUnsure)]}") == nil)
        #expect(TranscriptCorrection.parse(reply: #"{"replace":[]} {"replace":[]}"#) == nil)

        #expect(TranscriptCorrection.guardReplacement(overFrom, "ok", text: overFrom) == "too long")
        #expect(TranscriptCorrection.wholeWordCount(overFrom, in: overFrom) == 0)
        #expect(TranscriptCorrection.replacingWholeWords(in: "ok", from: "ok", to: overTo) == nil)
        #expect(TranscriptCorrection.similarityRatio(overFrom, overTo) == 0)

        let scalarExplosion = "A" + String(repeating: "\u{0301}", count: 128)
        #expect(scalarExplosion.count <= TranscriptCorrection.maximumOperandCharacters)
        #expect(TranscriptCorrection.guardReplacement(scalarExplosion, "A", text: scalarExplosion) == "too long")
        #expect(TranscriptCorrection.parse(reply: #"{"replace":[{"from":"\#(scalarExplosion)","to":"A"}]}"#) == nil)
    }

    @Test func aReplyCannotVoteForItsOwnUnsureSourceOrTarget() throws {
        let sourceUnsure = try #require(TranscriptCorrection.parse(reply: #"{"replace":[{"from":"Kern","to":"Kurn"}],"unsure":[{"name":"Kern","line":1,"context":"invented","query":"Kern fictional host"}]}"#))
        let affirmative = try #require(TranscriptCorrection.parse(reply: #"{"replace":[{"from":"Kern","to":"Kurn"}]}"#))
        let sourceResult = TranscriptCorrection.agreeingCandidates(sourceUnsure, affirmative)
        #expect(sourceResult.candidates.isEmpty)
        #expect(sourceResult.held == 1)

        let targetUnsure = try #require(TranscriptCorrection.parse(reply: #"{"replace":[{"from":"Kern","to":"Kurn"}],"unsure":[{"name":"Kurn"}]}"#))
        #expect(targetUnsure.isEmpty)
    }

    // MARK: Prompt

    @Test func promptCarriesTitleBoundedNotesNumberedCuesAndSpokenURLRule() {
        let cues = [
            LabellerCue(id: 0, start: 0, end: 2, text: "First invented line."),
            LabellerCue(id: 1, start: 2, end: 4, text: "Second invented line."),
        ]
        let prompt = TranscriptCorrection.prompt(episodeTitle: "Invented Show", showNotes: nil, cues: cues)
        #expect(prompt.hasPrefix(TranscriptCorrection.instruction))
        #expect(prompt.contains("TITLE: Invented Show"))
        #expect(!prompt.contains("SHOW NOTES"))
        #expect(prompt.contains("TRANSCRIPT:\n1. First invented line.\n2. Second invented line."))
        #expect(TranscriptCorrection.instruction.contains("example.com/slash offer"))
        #expect(TranscriptCorrection.instruction.contains("Without that whitespace"))
        #expect(TranscriptCorrection.instruction.contains("/slash"))
        #expect(TranscriptCorrection.instruction.contains("dates and scores"))

        let noted = TranscriptCorrection.prompt(
            episodeTitle: "Invented Show",
            showNotes: "Host notes. " + String(repeating: "n", count: 5_000),
            cues: [])
        #expect(noted.contains("SHOW NOTES:\nHost notes."))
        #expect(!noted.contains(String(repeating: "n", count: TranscriptCorrection.maximumShowNotesCharacters + 1)))
    }
}

private actor SuspendedCorrectionReplies {
    private var continuations: [CheckedContinuation<TranscriptCorrectionAttempt.Reply, Never>] = []
    private var startWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var returnWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var starts = 0
    private var returns = 0
    private var cancelledReturns = 0

    var returnedAfterCancellation: Int { cancelledReturns }

    func send(onStarted: @escaping @Sendable () -> Int) async -> TranscriptCorrectionAttempt.Reply {
        _ = onStarted()
        let reply = await withCheckedContinuation { continuation in
            starts += 1
            continuations.append(continuation)
            resumeWaiters(&startWaiters, reached: starts)
        }
        returns += 1
        if Task.isCancelled { cancelledReturns += 1 }
        resumeWaiters(&returnWaiters, reached: returns)
        return reply
    }

    func waitForStarts(_ count: Int) async {
        guard starts < count else { return }
        await withCheckedContinuation { startWaiters.append((count, $0)) }
    }

    func waitForReturns(_ count: Int) async {
        guard returns < count else { return }
        await withCheckedContinuation { returnWaiters.append((count, $0)) }
    }

    func releaseAll(with reply: TranscriptCorrectionAttempt.Reply) {
        let waiting = continuations
        continuations.removeAll()
        waiting.forEach { $0.resume(returning: reply) }
    }

    private func resumeWaiters(_ waiters: inout [(Int, CheckedContinuation<Void, Never>)], reached count: Int) {
        let ready = waiters.filter { $0.0 <= count }
        waiters.removeAll { $0.0 <= count }
        ready.forEach { $0.1.resume() }
    }
}

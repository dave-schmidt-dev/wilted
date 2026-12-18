import Foundation
import Testing
import WiltedDomain
@testable import WiltedProducer

@Suite("Transcript correction review")
struct TranscriptCorrectionReviewTests {
    private func replacement(
        _ from: String, _ to: String, rule: String = "c", why: String = "invented fixture"
    ) -> TranscriptCorrection.Replacement {
        TranscriptCorrection.Replacement(from: from, to: to, rule: rule, why: why)
    }

    private func derivedCandidates(
        _ classification: TranscriptCorrection.Classification,
        first: [TranscriptCorrection.Replacement],
        second: [TranscriptCorrection.Replacement]
    ) -> (candidates: [TranscriptCorrection.Replacement], held: Int) {
        var candidates: [TranscriptCorrection.Replacement] = []
        var seen: Set<TranscriptCorrection.OperandPair> = []
        var held = 0
        func admit(
            _ pairs: [TranscriptCorrection.Replacement],
            _ outcomes: [TranscriptCorrection.EntryOutcome]
        ) {
            for (pair, outcome) in zip(pairs, outcomes) {
                guard outcome == .agreed,
                      let normalized = TranscriptCorrection.normalizedOperandPair(pair) else {
                    held += 1
                    continue
                }
                if seen.insert(normalized).inserted {
                    candidates.append(TranscriptCorrection.Replacement(
                        from: normalized.from, to: normalized.to, rule: pair.rule, why: pair.why))
                }
            }
        }
        admit(first, classification.first)
        admit(second, classification.second)
        return (candidates, held)
    }

    private func expectAgreement(
        _ first: [TranscriptCorrection.Replacement],
        _ second: [TranscriptCorrection.Replacement],
        _ expectedHeld: Int,
        _ expectedCandidates: [TranscriptCorrection.Replacement]
    ) {
        let classification = TranscriptCorrection.classify(first, second)
        let actual = TranscriptCorrection.agreeingCandidates(first, second)
        let derived = derivedCandidates(classification, first: first, second: second)
        #expect(actual.candidates == derived.candidates)
        #expect(actual.held == derived.held)
        #expect(actual.candidates == expectedCandidates)
        #expect(actual.held == expectedHeld)
    }

    @Test func classificationCoversEveryReasonAndAgreement() {
        let agreed = replacement("Amadei", "Amodei")
        let agreement = TranscriptCorrection.classify([agreed], [agreed])
        #expect(agreement.first == [.agreed])
        #expect(agreement.second == [.agreed])
        expectAgreement([agreed], [agreed], 0, [agreed])

        let duplicates = TranscriptCorrection.classify([agreed, agreed], [agreed])
        #expect(duplicates.first == [.agreed, .agreed])
        #expect(duplicates.second == [.agreed])
        expectAgreement([agreed, agreed], [agreed], 0, [agreed])

        let overLimitFirst = (0..<(TranscriptCorrection.maximumReplacementsPerReply + 1)).map {
            replacement("Name\($0)", "Fixed\($0)")
        }
        let overLimitOther = replacement("Other", "Anoter")
        let overLimit = TranscriptCorrection.classify(overLimitFirst, [overLimitOther])
        #expect(overLimit.first == Array(repeating: .held(.overLimit), count: overLimitFirst.count))
        #expect(overLimit.second == [.held(.overLimit)])
        expectAgreement(overLimitFirst, [overLimitOther], overLimitFirst.count + 1, [])

        let malformed = replacement(String(repeating: "A", count: 129), "Fixed")
        let malformedResult = TranscriptCorrection.classify([malformed], [])
        #expect(malformedResult.first == [.held(.malformed)])
        #expect(malformedResult.second.isEmpty)
        expectAgreement([malformed], [], 1, [])

        let taintedMalformed = replacement("Amadei", "Am\ndei")
        let tainted = TranscriptCorrection.classify([taintedMalformed, agreed], [agreed])
        #expect(tainted.first == [.held(.malformed), .held(.taintedSource)])
        #expect(tainted.second == [.held(.taintedSource)])
        expectAgreement([taintedMalformed, agreed], [agreed], 3, [])

        let singular = replacement("Gento Monsters", "Gentle Monster")
        let plural = replacement("Gento Monsters", "Gentle Monsters")
        let conflicting = TranscriptCorrection.classify([singular], [plural])
        #expect(conflicting.first == [.held(.conflictingTargets)])
        #expect(conflicting.second == [.held(.conflictingTargets)])
        expectAgreement([singular], [plural], 2, [])

        let withinReply = TranscriptCorrection.classify([singular, plural], [singular])
        #expect(withinReply.first == [.held(.conflictingTargets), .held(.conflictingTargets)])
        #expect(withinReply.second == [.held(.conflictingTargets)])
        expectAgreement([singular, plural], [singular], 3, [])

        let oneReply = TranscriptCorrection.classify([agreed], [])
        #expect(oneReply.first == [.held(.oneReplyOnly)])
        #expect(oneReply.second.isEmpty)
        expectAgreement([agreed], [], 1, [])
        let otherReply = TranscriptCorrection.classify([], [agreed])
        #expect(otherReply.first.isEmpty)
        #expect(otherReply.second == [.held(.oneReplyOnly)])
        expectAgreement([], [agreed], 1, [])
    }

    @Test func reviewContentDeduplicatesTruncatesAndRecordsOutcomes() {
        let longRule = String(repeating: "r", count: 250)
        let longWhy = String(repeating: "w", count: 250)
        let longMalformedFrom = String(repeating: "x", count: 200)
        let first = [
            replacement(" Amadei ", " Amodei ", rule: longRule, why: longWhy),
            replacement("Amadei", "Amodei", rule: "d", why: "duplicate"),
            replacement("  " + longMalformedFrom + "  ", "Target", rule: longRule, why: longWhy),
        ]
        let second = [replacement("Amadei", "Amodei", rule: "c", why: "second")]
        let content = TranscriptCorrectionReview.content(
            metadata: nil, first: first, second: second, text: "Amadei spoke.",
            applied: 1, held: 1, refused: 0)
        #expect(content.applied == 1)
        #expect(content.held == 1)
        #expect(content.refused == 0)
        #expect(content.suggestions.count == 2)

        let applied = content.suggestions[0]
        #expect(applied.from == "Amadei")
        #expect(applied.to == "Amodei")
        #expect(applied.rule == String(longRule.prefix(200)))
        #expect(applied.why == String(longWhy.prefix(200)))
        #expect(applied.firstReply)
        #expect(applied.secondReply)
        #expect(applied.outcome == .applied)
        #expect(applied.reason == nil)

        let malformed = content.suggestions[1]
        #expect(malformed.from == String(longMalformedFrom.prefix(128)))
        #expect(malformed.to == "Target")
        #expect(malformed.rule == String(longRule.prefix(200)))
        #expect(malformed.why == String(longWhy.prefix(200)))
        #expect(malformed.firstReply)
        #expect(!malformed.secondReply)
        #expect(malformed.outcome == .held)
        #expect(malformed.reason == "malformed")
    }

    @Test func recordEncodesNullsAndSortedKeys() throws {
        let at = try #require(utcDate("2026-01-05T10:00:00Z"))
        let suggestion = TranscriptCorrectionReview.Suggestion(
            from: "Amadei", to: "Amodei", rule: "c", why: "invented",
            firstReply: true, secondReply: false, outcome: .held, reason: nil)
        let content = TranscriptCorrectionReview.Content(
            metadata: nil, applied: 0, held: 1, refused: 0, suggestions: [suggestion])
        let review = TranscriptCorrectionReview(
            episodeID: "episode-1", episodeTitle: "Invented Show",
            content: content, recordedAt: at)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let text = String(decoding: try encoder.encode(review), as: UTF8.self)
        #expect(text.hasPrefix("{\"applied\":0,"))
        #expect(text.contains("\"correctionRevision\":null"))
        #expect(text.contains("\"level\":null"))
        #expect(text.contains("\"modelID\":null"))
        #expect(text.contains("\"provider\":null"))
        #expect(text.contains("\"reason\":null"))
        #expect(text.contains("\"recordedAt\":\"2026-01-05T10:00:00Z\""))
        #expect(try JSONDecoder().decode(TranscriptCorrectionReview.self, from: Data(text.utf8)) == review)
    }

    // MARK: Writer

    private func utcDate(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    private func inventedEpisode() throws -> PodcastEpisode {
        let feedURL = try #require(URL(string: "https://feeds.example.test/invented.xml"))
        let enclosureURL = try #require(URL(string: "https://cdn.example.test/invented.mp3"))
        return try PodcastEpisode(
            itemID: ItemID.derivePodcastEpisode(
                feedURL: feedURL, rssGUID: "invented", enclosureURL: enclosureURL),
            feedID: ItemID.derivePodcastFeed(from: feedURL),
            feedURL: feedURL, rssGUID: "invented", title: "Invented Show",
            enclosureURL: enclosureURL, enclosureMediaType: "audio/mpeg",
            createdAt: Timestamp(Date(timeIntervalSince1970: 1_700_000_000)))
    }

    private func reviewContent() -> TranscriptCorrectionReview.Content {
        TranscriptCorrectionReview.Content(
            metadata: nil, applied: 1, held: 0, refused: 0, suggestions: [])
    }

    private func permissionBits(at path: String) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    private func temporaryRoot(_ name: String) throws -> URL {
        let root = OwnedTestTemp.root.appendingPathComponent("wilted-review-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test func writerAppendsTwoRecordsToSameMonthFileWithOwnerOnlyPermissions() throws {
        let root = try temporaryRoot("append")
        defer { try? FileManager.default.removeItem(at: root) }
        let libraryURL = root.appendingPathComponent("library.sqlite")
        let log = TranscriptCorrectionReviewLog(libraryURL: libraryURL)
        let episode = try inventedEpisode()
        let firstDate = try #require(utcDate("2026-01-05T10:00:00Z"))
        let secondDate = try #require(utcDate("2026-01-20T11:30:00Z"))
        log.append(reviewContent(), episode: episode, at: firstDate)
        log.append(reviewContent(), episode: episode, at: secondDate)

        let directory = root.appendingPathComponent(
            "library.sqlite.transcript-corrections", isDirectory: true)
        #expect(try permissionBits(at: directory.path) == 0o700)
        let file = directory.appendingPathComponent("2026-01.jsonl")
        #expect(try permissionBits(at: file.path) == 0o600)
        let data = try Data(contentsOf: file)
        #expect(data.last == 0x0A)
        let lines = String(decoding: data, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true)
        #expect(lines.count == 2)
        let records = try lines.map { try JSONDecoder().decode(TranscriptCorrectionReview.self, from: Data($0.utf8)) }
        #expect(records.map(\.episodeID) == [episode.itemID.rawValue, episode.itemID.rawValue])
        #expect(records.map(\.episodeTitle) == ["Invented Show", "Invented Show"])
        #expect(records.map(\.recordedAt) == ["2026-01-05T10:00:00Z", "2026-01-20T11:30:00Z"])
        #expect(records.allSatisfy { $0.schema == 1 && $0.applied == 1 && $0.held == 0 && $0.refused == 0 })
    }

    @Test func writerKeepsTheSixNewestMonthFiles() throws {
        let root = try temporaryRoot("prune")
        defer { try? FileManager.default.removeItem(at: root) }
        let log = TranscriptCorrectionReviewLog(libraryURL: root.appendingPathComponent("library.sqlite"))
        let directory = log.directoryURL
        let episode = try inventedEpisode()
        let dates = [
            "2025-09-01T12:00:00Z", "2025-10-01T12:00:00Z", "2025-11-01T12:00:00Z",
            "2025-12-01T12:00:00Z", "2026-01-01T12:00:00Z", "2026-02-01T12:00:00Z",
            "2026-03-01T12:00:00Z",
        ]
        for text in dates.prefix(6) {
            let date = try #require(utcDate(text))
            log.append(reviewContent(), episode: episode, at: date)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".jsonl") }.count == 6)
        let seventh = try #require(utcDate(dates[6]))
        log.append(reviewContent(), episode: episode, at: seventh)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".jsonl") }
            .sorted()
        #expect(names == [
            "2025-10.jsonl", "2025-11.jsonl", "2025-12.jsonl",
            "2026-01.jsonl", "2026-02.jsonl", "2026-03.jsonl",
        ])
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("2025-09.jsonl").path))
    }

    @Test func writerUnwritableLocationDoesNotThrow() throws {
        let root = try temporaryRoot("unwritable")
        defer { try? FileManager.default.removeItem(at: root) }
        let blocker = root.appendingPathComponent("blocker")
        try Data("not a directory".utf8).write(to: blocker)
        let libraryURL = blocker.appendingPathComponent("library.sqlite")
        let log = TranscriptCorrectionReviewLog(libraryURL: libraryURL)
        let episode = try inventedEpisode()
        let date = try #require(utcDate("2026-02-01T12:00:00Z"))
        log.append(reviewContent(), episode: episode, at: date)
        log.append(TranscriptCorrectionReview(
            episodeID: episode.itemID.rawValue, episodeTitle: episode.title,
            content: reviewContent(), recordedAt: date), monthOf: date)
        #expect(!FileManager.default.fileExists(atPath: log.directoryURL.path))
    }
}

extension PodcastPreparationPipelineTests {
    private struct ReviewCorrectionRun {
        let fixture: Fixture
        let sender: CorrectionScriptSender
        let status: StatusLog
        let cues: [String]
    }

    private func runReviewCorrection(
        script: [CorrectionScriptSender.Script], defaults: UserDefaults
    ) async throws -> ReviewCorrectionRun {
        let fixture = try await Fixture()
        let sender = CorrectionScriptSender(correctionScript: script)
        let preferences = AdLabellerPreferences(preferences: defaults)
        preferences.isEnabled = true
        preferences.provider = .opencodeGoKey
        preferences.setConfirmed(feedID: Self.labelledFeedID.rawValue, true)
        let correctionPreferences = TranscriptCorrectionPreferences(preferences: defaults)
        correctionPreferences.destination = .provider(.opencodeGoKey)
        correctionPreferences.isEnabled = true
        let labelling = PodcastLabellingServices(
            preferences: preferences, counter: LabellerRequestCounter(preferences: defaults),
            keyStore: InMemoryLabellerKeyStore(key: Self.labelledKey), sender: sender)
        try await saveFeed(in: fixture.store)
        let cue = try writeCueFile(to: fixture.workDirectory)
        let worker = LabelledStageWorker { request, _ in
            if request["adStage"] as? String == "transcript" {
                return ([
                    "ok": true, "adStage": "transcript", "timing": "aligned",
                    "durationSeconds": 12, "labellerCuesPath": cue.path, "labellerCuesDigest": cue.digest,
                ], nil)
            }
            return ([
                "ok": true, "timing": "aligned", "audioPath": fixture.audioURL.path, "audioChanged": false,
                "durationSeconds": 12, "text": "Fizzbolt makes widgets. Fizzbolt again.",
                "report": ["outcome": "disabled", "rawNominations": [[String: Any]]()],
                "cues": [
                    ["startSeconds": 0.0, "endSeconds": 1.5, "text": "Fizzbolt makes widgets."],
                    ["startSeconds": 1.5, "endSeconds": 3.0, "text": "Fizzbolt again."],
                ],
            ], nil)
        }
        let pipeline = PodcastPreparationPipeline(
            store: fixture.store, workDirectory: fixture.workDirectory, runner: worker,
            now: { Date(timeIntervalSince1970: 1_700_000_200) }, appVersion: nil,
            labelling: labelling, transcriptCorrectionPreferences: correctionPreferences,
            transcriptCorrectionSenderFactory: { _ in sender })
        let status = StatusLog()
        let result = try await pipeline.prepare(
            episodeID: fixture.episodeID,
            policy: PodcastPreparationPolicySnapshot(transcriptPolicy: .bestAvailable, removeAds: false),
            onStatus: { status.append($0.stage) })
        let saved = try #require(try await fixture.store.transcripts(
            for: [fixture.episodeID: result.revision.revisionID])[fixture.episodeID])
        return ReviewCorrectionRun(
            fixture: fixture, sender: sender, status: status, cues: (saved.cues ?? []).map(\.text))
    }

    private func reviewRecords(in directory: URL) throws -> [TranscriptCorrectionReview] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".jsonl") }
            .sorted()
            .flatMap { name -> [TranscriptCorrectionReview] in
                let data = try Data(contentsOf: directory.appendingPathComponent(name))
                return try String(decoding: data, as: UTF8.self)
                    .split(separator: "\n", omittingEmptySubsequences: true)
                    .map { try JSONDecoder().decode(TranscriptCorrectionReview.self, from: Data($0.utf8)) }
            }
    }

    @Test func pipelineWritesOneReviewRecordForTwoRepliesAndNoneWhenSkipped() async throws {
        let firstReply = #"""
        {"replace":[
            {"from":"Fizzbolt","to":"Fizbolt","rule":"c","why":"invented"},
            {"from":"Zebra","to":"Zebrah","rule":"c","why":"invented"},
            {"from":"Amadei","to":"Amodei","rule":"c","why":"invented"}
        ]}
        """#
        let secondReply = #"""
        {"replace":[
            {"from":"Fizzbolt","to":"Fizbolt","rule":"c","why":"invented"},
            {"from":"Zebra","to":"Zebrah","rule":"c","why":"invented"}
        ]}
        """#
        let (defaults, defaultsName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let run = try await runReviewCorrection(
            script: [.reply(firstReply), .reply(secondReply)], defaults: defaults)
        defer { run.fixture.remove() }
        #expect(run.status.stages.contains("transcript.correct.complete"))
        #expect(run.sender.correctionCount == 2)
        #expect(run.cues == ["Fizbolt makes widgets.", "Fizbolt again."])

        let directory = run.fixture.root.appendingPathComponent(
            "library.sqlite.transcript-corrections", isDirectory: true)
        let records = try reviewRecords(in: directory)
        #expect(records.count == 1)
        let record = try #require(records.first)
        #expect(record.schema == 1)
        #expect(record.recordedAt.hasSuffix("Z"))
        #expect(record.episodeID == run.fixture.episodeID.rawValue)
        #expect(record.episodeTitle == "Episode")
        #expect(record.provider == AdLabellerProvider.opencodeGoKey.rawValue)
        #expect(record.modelID == TranscriptCorrectionPreferences.defaultOpenCodeModelID)
        #expect(record.level == TranscriptCorrectionPreferences.defaultOpenCodeLevel)
        #expect(record.correctionRevision == "transcript-correction-v1")
        #expect(record.applied == 1)
        #expect(record.held == 1)
        #expect(record.refused == 1)
        #expect(record.suggestions.count == 3)

        let applied = try #require(record.suggestions.first { $0.from == "Fizzbolt" })
        #expect(applied.to == "Fizbolt")
        #expect(applied.firstReply && applied.secondReply)
        #expect(applied.outcome == .applied)
        #expect(applied.reason == nil)

        let refused = try #require(record.suggestions.first { $0.from == "Zebra" })
        #expect(refused.to == "Zebrah")
        #expect(refused.firstReply && refused.secondReply)
        #expect(refused.outcome == .refused)
        #expect(refused.reason == "not in transcript")

        let held = try #require(record.suggestions.first { $0.from == "Amadei" })
        #expect(held.to == "Amodei")
        #expect(held.firstReply != held.secondReply)
        #expect(held.outcome == .held)
        #expect(held.reason == "oneReplyOnly")

        let (skippedDefaults, skippedDefaultsName) = makeDefaults()
        defer { skippedDefaults.removePersistentDomain(forName: skippedDefaultsName) }
        let skipped = try await runReviewCorrection(
            script: [.fail, .fail], defaults: skippedDefaults)
        defer { skipped.fixture.remove() }
        #expect(skipped.status.stages.contains("transcript.correct.skipped"))
        #expect(!skipped.status.stages.contains("transcript.correct.complete"))
        let skippedDirectory = skipped.fixture.root.appendingPathComponent(
            "library.sqlite.transcript-corrections", isDirectory: true)
        #expect(try reviewRecords(in: skippedDirectory).isEmpty)
    }
}

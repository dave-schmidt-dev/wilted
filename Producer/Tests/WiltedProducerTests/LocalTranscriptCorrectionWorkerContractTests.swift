import Foundation
import Testing
@testable import WiltedProducer

@Suite("Local transcript correction worker contract")
struct LocalTranscriptCorrectionWorkerContractTests {
    private struct Fixture: Decodable {
        let cases: [ConflictCase]
        let limits: [String: Int]
    }

    private struct ConflictCase: Decodable {
        let name: String
        let left: Proposal
        let right: Proposal
        let conflicts: Bool
    }

    private struct Proposal: Decodable {
        let from: String
        let to: String
        let rule: String
        let why: String

        var replacement: TranscriptCorrection.Replacement {
            TranscriptCorrection.Replacement(from: from, to: to, rule: rule, why: why)
        }
    }

    private func fixture() throws -> Fixture {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/local-correction-contract.json")
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    @Test func unicodeConflictTableMatchesSwiftGuard() throws {
        let cases = try fixture().cases
        try #require(!cases.isEmpty)
        for item in cases {
            #expect(
                LocalTranscriptCorrection.proposalsConflict(item.left.replacement, item.right.replacement)
                    == item.conflicts,
                "\(item.name)"
            )
        }
    }

    /// Compare both runtimes to one numeric contract without parsing Python source.
    @Test func localLimitsMatchTheWorkerContract() throws {
        typealias Local = LocalTranscriptCorrection
        let limits = [
            "MAX_MODEL_BYTES": Int(Local.maximumModelBytes),
            "MAX_INSTRUCTION_UTF8_BYTES": Local.maximumInstructionUTF8Bytes,
            "MAX_EPISODE_TITLE_UTF8_BYTES": Local.maximumEpisodeTitleUTF8Bytes,
            "MAX_SHOW_NOTES_CHARS": TranscriptCorrection.maximumShowNotesCharacters,
            "MAX_SHOW_NOTES_UTF8_BYTES": Local.maximumShowNotesUTF8Bytes,
            "SWIFT_TRANSCRIPT_MAX_CUE_COUNT": Local.maximumCueCount,
            "SWIFT_CUE_TEXT_MAX_UTF8_BYTES": Local.maximumCueUTF8Bytes,
            "SWIFT_TRANSCRIPT_TEXT_MAX_UTF8_BYTES": Local.maximumTranscriptUTF8Bytes,
            "MAX_SERIALIZED_RESPONSE_UTF8_BYTES": Local.maximumResponseBytes,
            "MAX_LOGICAL_REPLY_REPLACEMENTS": Local.maximumReplacementsPerReply,
            "MAX_OPERAND_CHARS": Local.maximumOperandCharacters,
            "MAX_WHY_CHARS": Local.maximumWhyCharacters,
            "OUTPUT_RESERVE_TOKENS": Local.outputReservePerBatch,
        ]
        let expected = try fixture().limits
        #expect(limits == expected)
    }
}

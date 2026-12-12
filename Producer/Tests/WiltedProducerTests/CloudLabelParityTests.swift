import Foundation
import Testing
@testable import WiltedProducer

@Suite("Shared cloud label parser vectors")
struct CloudLabelParityTests {
    @Test func everySharedVectorMatchesEpisodeLabeller() throws {
        let fixture = try sharedFixture()
        let input = try object(fixture["input"])
        #expect(input["labelPromptVersion"] as? String == EpisodeLabeller.promptVersion)
        let vectors = try #require(input["labelVectors"] as? [[String: Any]])
        #expect(!vectors.isEmpty)

        for vector in vectors {
            let name = vector["name"] as? String ?? "unnamed"
            let cues = try (vector["cues"] as? [[String: Any]] ?? []).map { row in
                LabellerCue(
                    id: try integer(row["id"]), start: try number(row["start"]),
                    end: try number(row["end"]), text: try string(row["text"])
                )
            }
            let reply = try string(vector["reply"])
            let duration = try number(vector["durationSeconds"])
            let expected = try object(vector["expected"])
            let result = EpisodeLabeller.parse(reply: reply, cues: cues, duration: duration)
            if expected["unusable"] as? Bool == true {
                guard case .failure(let failure) = result else {
                    Issue.record("\(name): malformed envelope was accepted")
                    continue
                }
                #expect(failure == .unusableAnswer, "\(name)")
                continue
            }

            guard case .success(let parsed) = result else {
                Issue.record("\(name): valid vector was rejected")
                continue
            }
            let accepted = try #require(expected["accepted"] as? [[String: Any]])
            let rejected = try #require(expected["rejected"] as? [[String: Any]])
            #expect(parsed.breaks.count == accepted.count, "\(name) accepted count")
            #expect(parsed.rejected.count == rejected.count, "\(name) rejected count")
            for (actual, wanted) in zip(parsed.breaks, accepted) {
                #expect(actual.startCue == (try integer(wanted["startSegment"])), "\(name) start cue")
                #expect(actual.endCue == (try integer(wanted["endSegment"])), "\(name) end cue")
                #expect(actual.kind.rawValue == (try string(wanted["kind"])), "\(name) kind")
                #expect(actual.label.rawValue == (try string(wanted["label"])), "\(name) label")
                #expect(actual.advertisers == (try strings(wanted["advertisers"])), "\(name) advertisers")
                #expect(actual.startSeconds == (try number(wanted["startSeconds"])), "\(name) start")
                #expect(actual.endSeconds == (try number(wanted["endSeconds"])), "\(name) end")
            }
            for (actual, wanted) in zip(parsed.rejected, rejected) {
                #expect(actual.startSegment == (try integer(wanted["startSegment"])), "\(name) rejected start")
                #expect(actual.endSegment == (try integer(wanted["endSegment"])), "\(name) rejected end")
                #expect(actual.kind == (try string(wanted["kind"])), "\(name) rejected kind")
                #expect(actual.label == (try string(wanted["label"])), "\(name) rejected label")
                #expect(actual.advertisers == (try strings(wanted["advertisers"])), "\(name) rejected advertisers")
                #expect(actual.reason.rawValue == (try string(wanted["reason"])), "\(name) rejected reason")
            }
        }
    }

    private func sharedFixture() throws -> [String: Any] {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { root.deleteLastPathComponent() }
        let url = root.appendingPathComponent("contracts/fixtures/cloud-parity.json")
        return try object(JSONSerialization.jsonObject(with: Data(contentsOf: url)))
    }

    private func object(_ value: Any?) throws -> [String: Any] {
        try #require(value as? [String: Any])
    }

    private func string(_ value: Any?) throws -> String {
        try #require(value as? String)
    }

    private func integer(_ value: Any?) throws -> Int {
        try #require(value as? Int)
    }

    private func number(_ value: Any?) throws -> Double {
        try #require(value as? Double)
    }

    private func strings(_ value: Any?) throws -> [String] {
        try #require(value as? [String])
    }
}

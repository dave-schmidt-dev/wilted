import Foundation
import Testing
@testable import WiltedProducer

@Suite("Labelled attempt outcome recording and decoding")
struct LabelledAttemptOutcomeInfoTests {
    /// One decode case: a stored input and the provider, model and level it must read back as.
    struct DecodeCase: Sendable, CustomTestStringConvertible {
        let name: String
        let input: [String: String]
        let provider: String
        let modelID: String
        let level: String

        var testDescription: String { name }
    }

    @Test(arguments: [
        DecodeCase(
            name: "all values present",
            input: [
                "provider": "openCodeCLI",
                "modelID": "deepseek-v4.1-flash",
                "level": "low",
                "breaks": "2",
                "rejected": "0",
            ],
            provider: "openCodeCLI", modelID: "deepseek-v4.1-flash", level: "low"),
        DecodeCase(
            name: "older journal record without a provider",
            input: [
                "modelID": "deepseek-v4.1-flash",
                "level": "low",
                "breaks": "1",
            ],
            provider: "unknown", modelID: "deepseek-v4.1-flash", level: "low"),
        DecodeCase(
            name: "older record with no fields",
            input: [:],
            provider: "unknown", modelID: "unknown", level: "unknown"),
    ])
    func decodesFromJournalEvidenceFieldsWithAllValuesPresent(_ testCase: DecodeCase) {
        let info = LabelledAttemptOutcomeInfo.decode(from: testCase.input)
        #expect(info.provider == testCase.provider, Comment(rawValue: testCase.name))
        #expect(info.modelID == testCase.modelID, Comment(rawValue: testCase.name))
        #expect(info.level == testCase.level, Comment(rawValue: testCase.name))
    }

    @Test(arguments: [
        DecodeCase(
            name: "dictionary with every key",
            input: [
                "labellerProvider": "openCodeCLI",
                "labellerModelID": "deepseek-v4.1-flash",
                "labellerLevel": "high",
            ],
            provider: "openCodeCLI", modelID: "deepseek-v4.1-flash", level: "high"),
        DecodeCase(
            name: "legacy dictionary without a provider",
            input: [
                "labellerModelID": "deepseek-v4.1-flash",
                "labellerLevel": "high",
            ],
            provider: "unknown", modelID: "deepseek-v4.1-flash", level: "high"),
    ])
    func decodesFromDictionary(_ testCase: DecodeCase) {
        let dict: [String: Any] = testCase.input
        let info = LabelledAttemptOutcomeInfo.decode(from: dict)
        #expect(info.provider == testCase.provider, Comment(rawValue: testCase.name))
        #expect(info.modelID == testCase.modelID, Comment(rawValue: testCase.name))
        #expect(info.level == testCase.level, Comment(rawValue: testCase.name))
    }
}

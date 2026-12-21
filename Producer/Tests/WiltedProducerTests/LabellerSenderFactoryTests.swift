import Foundation
import Testing
@testable import WiltedProducer

@Suite("Labeller sender factory")
struct LabellerSenderFactoryTests {
    @Test func factoryReturnsRightSenderTypeForEveryProvider() throws {
        let keyStore = InMemoryLabellerKeyStore(key: "test-key")
        let tempHome = URL(fileURLWithPath: "/tmp/wilted-test-home")

        let alwaysAvailable: @Sendable (AdLabellerProvider) -> Bool = { _ in true }

        // Key providers
        let openCodeGo = try LabellerSenderFactory.make(
            provider: .opencodeGoKey,
            keyStore: keyStore
        )
        #expect(openCodeGo is LabellerClient)

        let openRouter = try LabellerSenderFactory.make(
            provider: .openRouterKey,
            keyStore: keyStore
        )
        let openRouterSender = try #require(openRouter as? OpenAIStyleLabellerSender)
        #expect(openRouterSender.target == .openRouter)

        let openAI = try LabellerSenderFactory.make(
            provider: .openAIKey,
            keyStore: keyStore
        )
        let openAISender = try #require(openAI as? OpenAIStyleLabellerSender)
        #expect(openAISender.target == .openAI)

        let anthropic = try LabellerSenderFactory.make(
            provider: .anthropicKey,
            keyStore: keyStore
        )
        #expect(anthropic is AnthropicMessagesLabellerSender)

        // CLI providers when available
        let openCodeCLI = try LabellerSenderFactory.make(
            provider: .openCodeCLI,
            homeDirectory: tempHome,
            isExecutableAvailable: alwaysAvailable
        )
        #expect(openCodeCLI is OpenCodeCLILabellerSender)

        let claudeCLI = try LabellerSenderFactory.make(
            provider: .claudeCodeCLI,
            homeDirectory: tempHome,
            isExecutableAvailable: alwaysAvailable
        )
        #expect(claudeCLI is ClaudeCodeCLILabellerSender)

        // Codex is withheld: see `codexIsWithheldBeforeAnySenderExists`.
    }

    @Test func factoryNeverFallsBackWhenCommandLineToolIsMissing() {
        let neverAvailable: @Sendable (AdLabellerProvider) -> Bool = { _ in false }

        #expect(throws: LabellerCommandLineRefusal(provider: .openCodeCLI)) {
            try LabellerSenderFactory.make(
                provider: .openCodeCLI,
                isExecutableAvailable: neverAvailable
            )
        }

        #expect(throws: LabellerCommandLineRefusal(provider: .claudeCodeCLI)) {
            try LabellerSenderFactory.make(
                provider: .claudeCodeCLI,
                isExecutableAvailable: neverAvailable
            )
        }

        // Codex is refused for its tools, even when the binary is missing too.
        #expect(throws: LabellerCommandLineRefusal.toolsNotDisableable(provider: .codexCLI)) {
            try LabellerSenderFactory.make(
                provider: .codexCLI,
                isExecutableAvailable: neverAvailable
            )
        }
    }

    @Test func codexIsWithheldBeforeAnySenderExists() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("wilted-codex-withheld-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let marker = folder.appendingPathComponent("ran")
        let fixture = folder.appendingPathComponent("codex")
        try "#!/bin/sh\ncat > /dev/null\ntouch '\(marker.path)'\n".write(to: fixture, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.path)

        // The binary is present and executable, yet the factory refuses.
        #expect(CodexCLILabellerSender.isAvailable(executableURL: fixture))
        #expect(throws: LabellerCommandLineRefusal.toolsNotDisableable(provider: .codexCLI)) {
            try LabellerSenderFactory.make(
                provider: .codexCLI,
                homeDirectory: folder,
                isExecutableAvailable: { _ in true }
            )
        }
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        let refusal = LabellerCommandLineRefusal.toolsNotDisableable(provider: .codexCLI)
        #expect(refusal.reasonSentence == "Codex can't be limited to text only, so Wilted won't send transcripts to it.")
        #expect(refusal != LabellerCommandLineRefusal.executableNotUsable(provider: .codexCLI))
    }

    @Test func commandLineCheckReturnsTheRefusalNotNotFound() async {
        let status = await LabellerCommandLineCheck.check(provider: .codexCLI)
        #expect(status == .toolsNotDisableable)
        #expect(status != .notFound)
    }

    @Test func configuredSenderCarriesTheRefusalWithoutSending() async throws {
        let defaults = try #require(UserDefaults(suiteName: "wilted-codex-withheld-\(UUID().uuidString)"))
        let preferences = AdLabellerPreferences(preferences: defaults)
        preferences.provider = .codexCLI
        let sender = ConfiguredLabellerSender(preferences: preferences)
        let request = LabellerRequest(prompt: "x", modelID: "m", reasoningLevel: "low")
        await #expect(throws: LabellerFailure.toolsNotDisableable(provider: .codexCLI)) {
            try await sender.send(request, onRequestStarted: {}, onProgress: { _ in })
        }
        #expect(LabellerFailure.toolsNotDisableable(provider: .codexCLI).reasonSentence
            == LabellerCommandLineRefusal.toolsNotDisableableSentence)
    }
}

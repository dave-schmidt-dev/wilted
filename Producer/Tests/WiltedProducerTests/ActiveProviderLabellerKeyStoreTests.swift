import Foundation
import Testing
import WiltedDomain
@testable import WiltedProducer

@Suite("Labeller active provider key store")
struct ActiveProviderLabellerKeyStoreTests {
    private func makePreferences() -> (String, UserDefaults, AdLabellerPreferences) {
        let suite = "test-active-keystore-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (suite, defaults, AdLabellerPreferences(preferences: defaults))
    }

    @Test func truthTableAcrossProvidersWithInMemorySlots() throws {
        let (suite, defaults, preferences) = makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }

        // Start with empty in-memory slots
        let keyStore = ActiveProviderKeyStore.inMemory(preferences: preferences)

        for provider in AdLabellerProvider.allCases {
            preferences.provider = provider
            if provider == .openRouterKey || provider == .openAIKey {
                preferences.setModelID("some-model", for: provider)
            }

            #expect(keyStore.hasKey() == !provider.requiresSavedKey)
            #expect(keyStore.isReady(provider: provider) == !provider.requiresSavedKey)
            #expect(!keyStore.savedKeyPresent())

            if provider.requiresSavedKey {
                // Save a key for this provider
                try keyStore.save("key-for-\(provider.rawValue)")
                #expect(keyStore.savedKeyPresent(), "\(provider) should report saved key present after save")
                #expect(try keyStore.read() == "key-for-\(provider.rawValue)")

                #expect(keyStore.hasKey())
                #expect(keyStore.isReady(provider: provider))

                // Remove the key
                try keyStore.remove()
                #expect(!keyStore.hasKey(), "\(provider) should not be ready after key removal")
                #expect(!keyStore.isReady(provider: provider))
                #expect(!keyStore.savedKeyPresent())
                #expect(try keyStore.read() == nil)
            }
        }
    }

    @Test func slotIsolationAcrossProviders() throws {
        let (suite, defaults, preferences) = makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }

        preferences.setModelID("gpt-4o", for: .openAIKey)

        let keyStore = ActiveProviderKeyStore.inMemory(preferences: preferences)

        // Save key for OpenAI
        preferences.provider = .openAIKey
        try keyStore.save("sk-openai-12345")
        #expect(keyStore.hasKey())
        #expect(keyStore.isReady(provider: .openAIKey))
        #expect(try keyStore.read() == "sk-openai-12345")

        // Switch to Anthropic: slot should be empty
        preferences.provider = .anthropicKey
        #expect(!keyStore.hasKey())
        #expect(!keyStore.isReady(provider: .anthropicKey))
        #expect(try keyStore.read() == nil)

        // Save key for Anthropic
        try keyStore.save("sk-ant-67890")
        #expect(keyStore.hasKey())
        #expect(keyStore.isReady(provider: .anthropicKey))
        #expect(try keyStore.read() == "sk-ant-67890")

        // Switch back to OpenAI: slot is intact
        preferences.provider = .openAIKey
        #expect(keyStore.hasKey())
        #expect(keyStore.isReady(provider: .openAIKey))
        #expect(try keyStore.read() == "sk-openai-12345")

        // Switch to OpenCode CLI: hasKey is true (no key required), read is nil
        preferences.provider = .openCodeCLI
        #expect(keyStore.hasKey())
        #expect(keyStore.isReady(provider: .openCodeCLI))
        #expect(try keyStore.read() == nil)

        // Remove key from OpenAI
        preferences.provider = .openAIKey
        try keyStore.remove()
        #expect(!keyStore.hasKey())
        #expect(!keyStore.isReady(provider: .openAIKey))
        #expect(try keyStore.read() == nil)

        // Anthropic still has its key
        preferences.provider = .anthropicKey
        #expect(keyStore.hasKey())
        #expect(keyStore.isReady(provider: .anthropicKey))
        #expect(try keyStore.read() == "sk-ant-67890")
    }

    @Test func preloadedInMemorySlotsTruthTable() throws {
        let (suite, defaults, preferences) = makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }

        let initialKeys: [AdLabellerProvider: String] = [
            .opencodeGoKey: "opencode-key",
            .openRouterKey: "router-key",
        ]
        preferences.setModelID("openrouter-model", for: .openRouterKey)
        let keyStore = ActiveProviderKeyStore(preferences: preferences, inMemoryKeys: initialKeys)

        preferences.provider = .opencodeGoKey
        #expect(keyStore.hasKey())
        #expect(keyStore.isReady(provider: .opencodeGoKey))
        #expect(try keyStore.read() == "opencode-key")

        preferences.provider = .openRouterKey
        #expect(keyStore.hasKey())
        #expect(keyStore.isReady(provider: .openRouterKey))
        #expect(try keyStore.read() == "router-key")

        preferences.provider = .openAIKey
        #expect(!keyStore.hasKey())
        #expect(!keyStore.isReady(provider: .openAIKey))
        #expect(try keyStore.read() == nil)

        preferences.provider = .anthropicKey
        #expect(!keyStore.hasKey())
        #expect(!keyStore.isReady(provider: .anthropicKey))
        #expect(try keyStore.read() == nil)

        preferences.provider = .openCodeCLI
        #expect(keyStore.hasKey())
        #expect(keyStore.isReady(provider: .openCodeCLI))

        preferences.provider = .claudeCodeCLI
        #expect(keyStore.hasKey())
        #expect(keyStore.isReady(provider: .claudeCodeCLI))

        preferences.provider = .codexCLI
        #expect(keyStore.hasKey())
        #expect(keyStore.isReady(provider: .codexCLI))
    }
}


private final class ProviderSelectionRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [AdLabellerProvider] = []
    func record(_ provider: AdLabellerProvider) { lock.withLock { values.append(provider) } }
    var providers: [AdLabellerProvider] { lock.withLock { values } }
}

private final class CorrectionSlotHTTPState: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func reset() { lock.withLock { values.removeAll() } }
    func record(_ request: URLRequest) {
        lock.withLock { values.append(request.value(forHTTPHeaderField: "Authorization") ?? "") }
    }
    var authorizationHeaders: [String] { lock.withLock { values } }
}

private final class CorrectionSlotURLProtocol: URLProtocol, @unchecked Sendable {
    static let state = CorrectionSlotHTTPState()

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.scheme == "https"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        Self.state.record(request)
        let body = Data(#"{"choices":[{"message":{"content":"{\"replace\":[]}"},"finish_reason":"stop"}]}"#.utf8)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

extension PodcastPreparationPipelineTests {
    private struct ProviderCorrectionRun {
        let factoryProviders: [AdLabellerProvider]
        let authorizationHeaders: [String]
        let stages: [String]
        let adRequestCount: Int
        let text: String?
    }

    private func runProviderCorrectionWithActiveSlots(hasCorrectionKey: Bool) async throws -> ProviderCorrectionRun {
        let fixture = try await Fixture(labelled: true)
        defer { fixture.remove() }
        let originalServices = try #require(fixture.labelling)
        let adPreferences = originalServices.preferences
        adPreferences.provider = .anthropicKey
        adPreferences.setModelID(
            try #require(AdLabellerModelCatalog.modelsByProvider[.anthropicKey]?.first?.id), for: .anthropicKey)
        adPreferences.setLevel("low", for: .anthropicKey)
        let correctionPreferences = TranscriptCorrectionPreferences(preferences: adPreferences.preferences)
        correctionPreferences.destination = .provider(.openRouterKey)
        correctionPreferences.setModelID("synthetic/router-model", for: .openRouterKey)
        correctionPreferences.setLevel("low", for: .openRouterKey)
        correctionPreferences.isEnabled = true
        #expect(correctionPreferences.isEnabled)

        let initialKeys: [AdLabellerProvider: String] = hasCorrectionKey
            ? [.anthropicKey: "synthetic-ad-slot", .openRouterKey: "synthetic-correction-slot"]
            : [.anthropicKey: "synthetic-ad-slot"]
        let keyStore = ActiveProviderKeyStore(preferences: adPreferences, inMemoryKeys: initialKeys)
        let services = PodcastLabellingServices(
            preferences: adPreferences, counter: originalServices.counter,
            keyStore: keyStore, sender: originalServices.sender)
        let cue = try writeCueFile(to: fixture.workDirectory)
        let worker = LabelledStageWorker { request, _ in
            if request["adStage"] as? String == "transcript" {
                return ([
                    "ok": true, "adStage": "transcript", "timing": "aligned",
                    "durationSeconds": 12, "labellerCuesPath": cue.path, "labellerCuesDigest": cue.digest,
                ], nil)
            }
            return (Self.cutResponse(audioPath: request["outputPath"] as? String ?? ""), Fixture.cuttingAudio)
        }
        let selectedProviders = ProviderSelectionRecorder()
        CorrectionSlotURLProtocol.state.reset()
        let senderFactory: PodcastTranscriptCorrectionSenderFactory = { provider in
            selectedProviders.record(provider)
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [CorrectionSlotURLProtocol.self]
            return try LabellerSenderFactory.make(
                provider: provider, keyStore: keyStore.slot(for: provider), configuration: configuration)
        }
        let status = StatusLog()
        let pipeline = PodcastPreparationPipeline(
            store: fixture.store, workDirectory: fixture.workDirectory, runner: worker,
            now: { Date(timeIntervalSince1970: 1_700_000_200) }, appVersion: nil,
            labelling: services, transcriptCorrectionPreferences: correctionPreferences,
            transcriptCorrectionSenderFactory: senderFactory)
        let result = try await pipeline.prepare(episodeID: fixture.episodeID, onStatus: { status.append($0.stage, detail: $0.detail) })
        return ProviderCorrectionRun(
            factoryProviders: selectedProviders.providers,
            authorizationHeaders: CorrectionSlotURLProtocol.state.authorizationHeaders,
            stages: status.stages, adRequestCount: services.counter.count, text: result.transcript.text)
    }

    @Test func productionCorrectionUsesItsProviderSlotAndFailsClosedWhenThatKeyIsMissing() async throws {
        let ready = try await runProviderCorrectionWithActiveSlots(hasCorrectionKey: true)
        #expect(ready.factoryProviders == [.openRouterKey], "the saved correction provider is independent of ads")
        #expect(ready.authorizationHeaders == [
            "Bearer synthetic-correction-slot", "Bearer synthetic-correction-slot",
        ])
        #expect(ready.adRequestCount == 1)
        #expect(ready.stages.contains("transcript.correct.complete"))

        let missing = try await runProviderCorrectionWithActiveSlots(hasCorrectionKey: false)
        #expect(missing.factoryProviders.isEmpty, "a missing correction slot never builds or falls back")
        #expect(missing.authorizationHeaders.isEmpty)
        #expect(missing.adRequestCount == 1)
        #expect(missing.stages.contains("transcript.correct.skipped"))
    }
}

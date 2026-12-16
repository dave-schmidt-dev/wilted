import Foundation
import Testing
@testable import WiltedProducer

@Suite("Configured labeller sender")
struct ConfiguredLabellerSenderTests {
    private final class ProviderRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var providers: [AdLabellerProvider] = []

        func record(_ provider: AdLabellerProvider) {
            lock.withLock { providers.append(provider) }
        }

        var recorded: [AdLabellerProvider] {
            lock.withLock { providers }
        }
    }

    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: T

        init(_ value: T) { self._value = value }

        var value: T {
            get { lock.withLock { _value } }
            set { lock.withLock { _value = newValue } }
        }
    }

    private final class MockSender: LabellerSending, @unchecked Sendable {
        let provider: AdLabellerProvider
        var sendCount = 0
        var lastRequest: LabellerRequest?

        init(provider: AdLabellerProvider) {
            self.provider = provider
        }

        func send(
            _ request: LabellerRequest,
            onRequestStarted: @escaping @Sendable () -> Void,
            onProgress: @escaping @Sendable (LabellerProgress) -> Void
        ) async throws -> LabellerResponse {
            sendCount += 1
            lastRequest = request
            onRequestStarted()
            return LabellerResponse(text: "mock-response-\(provider.rawValue)", usage: LabellerUsage())
        }
    }

    private func makePreferences() -> (String, UserDefaults, AdLabellerPreferences) {
        let suite = "test-configured-sender-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (suite, defaults, AdLabellerPreferences(preferences: defaults))
    }

    @Test func picksSenderFromPreferencesPerCall() async throws {
        let (suite, defaults, preferences) = makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }

        let recorder = ProviderRecorder()
        let sender = ConfiguredLabellerSender(preferences: preferences) { provider in
            recorder.record(provider)
            return MockSender(provider: provider)
        }

        // Call 1: opencodeGoKey
        preferences.provider = .opencodeGoKey
        let started1 = Box(false)
        let response1 = try await sender.send(
            LabellerRequest(prompt: "find ads", modelID: "m1", reasoningLevel: "low"),
            onRequestStarted: { started1.value = true },
            onProgress: { _ in }
        )
        #expect(started1.value)
        #expect(response1.text == "mock-response-opencodeGoKey")

        // Call 2: change to anthropicKey
        preferences.provider = .anthropicKey
        let started2 = Box(false)
        let response2 = try await sender.send(
            LabellerRequest(prompt: "find ads", modelID: "claude-sonnet-5-5", reasoningLevel: "medium"),
            onRequestStarted: { started2.value = true },
            onProgress: { _ in }
        )
        #expect(started2.value)
        #expect(response2.text == "mock-response-anthropicKey")

        // Call 3: change to openRouterKey
        preferences.provider = .openRouterKey
        let started3 = Box(false)
        let response3 = try await sender.send(
            LabellerRequest(prompt: "find ads", modelID: "meta-llama", reasoningLevel: "low"),
            onRequestStarted: { started3.value = true },
            onProgress: { _ in }
        )
        #expect(started3.value)
        #expect(response3.text == "mock-response-openRouterKey")

        #expect(recorder.recorded == [.opencodeGoKey, .anthropicKey, .openRouterKey])
    }


    @Test func keyBasedHTTPProvidersStopTheirRequestWhenTheSenderIsCancelled() async throws {
        for provider in [AdLabellerProvider.openAIKey, .openRouterKey, .anthropicKey] {
            await CancellationProtocolEvents.shared.reset()
            let (suite, defaults, preferences) = makePreferences()
            defer { defaults.removePersistentDomain(forName: suite) }
            preferences.provider = provider
            let keyStore = InMemoryLabellerKeyStore(key: "synthetic-test-key", provider: provider)
            let sender = ConfiguredLabellerSender(preferences: preferences, keyStore: keyStore) { selected in
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [CancellationURLProtocol.self]
                return try LabellerSenderFactory.make(
                    provider: selected, keyStore: keyStore, configuration: configuration)
            }
            let starts = Counter()
            let request = Task {
                try await sender.send(
                    LabellerRequest(prompt: "synthetic request", modelID: "synthetic-model", reasoningLevel: "low"),
                    onRequestStarted: { starts.increment() },
                    onProgress: { _ in })
            }
            await CancellationProtocolEvents.shared.waitForStarts(1)
            request.cancel()
            do {
                _ = try await request.value
                Issue.record("Expected \(provider) request to cancel")
            } catch is CancellationError {
                // Expected: the sender cancels the stalled URLSession task.
            } catch {
                Issue.record("Unexpected \(provider) cancellation error: \(error)")
            }
            await CancellationProtocolEvents.shared.waitForStops(1)
            #expect(starts.value == 1)
        }
    }

    @Test func throwsCommandLineToolUnavailableForMissingToolWithNothingSent() async {
        let (suite, defaults, preferences) = makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }

        preferences.provider = .openCodeCLI

        let requestStarted = Box(false)
        let sender = ConfiguredLabellerSender(preferences: preferences) { provider in
            throw LabellerCommandLineRefusal.executableNotUsable(provider: provider)
        }

        do {
            _ = try await sender.send(
                LabellerRequest(prompt: "find ads", modelID: "deepseek-v4.1-flash", reasoningLevel: "low"),
                onRequestStarted: { requestStarted.value = true },
                onProgress: { _ in }
            )
            Issue.record("Expected commandLineToolUnavailable failure to be thrown")
        } catch let failure as LabellerFailure {
            #expect(failure == .commandLineToolUnavailable(provider: .openCodeCLI))
            #expect(!requestStarted.value, "onRequestStarted must never be called when tool is missing")
        } catch {
            Issue.record("Unexpected error thrown: \(error)")
        }
    }

    @Test func neverFallsBackToAnotherProviderWhenToolIsMissing() async {
        let (suite, defaults, preferences) = makePreferences()
        defer { defaults.removePersistentDomain(forName: suite) }

        for cliProvider in [AdLabellerProvider.openCodeCLI, .claudeCodeCLI, .codexCLI] {
            preferences.provider = cliProvider

            let recorder = ProviderRecorder()
            let sender = ConfiguredLabellerSender(preferences: preferences) { provider in
                recorder.record(provider)
                throw LabellerCommandLineRefusal.executableNotUsable(provider: provider)
            }

            do {
                _ = try await sender.send(
                    LabellerRequest(prompt: "find ads", modelID: "m", reasoningLevel: "l"),
                    onRequestStarted: {},
                    onProgress: { _ in }
                )
                Issue.record("Expected failure for \(cliProvider)")
            } catch let failure as LabellerFailure {
                #expect(failure == .commandLineToolUnavailable(provider: cliProvider))
            } catch {
                Issue.record("Unexpected error: \(error)")
            }

            #expect(recorder.recorded == [cliProvider], "Must only attempt the chosen provider without fallback")
        }
    }
}


private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0
    func increment() { lock.withLock { storage += 1 } }
    var value: Int { lock.withLock { storage } }
}

private actor CancellationProtocolEvents {
    static let shared = CancellationProtocolEvents()
    private var starts = 0
    private var stops = 0
    private var startWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var stopWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func reset() {
        starts = 0
        stops = 0
        startWaiters.removeAll()
        stopWaiters.removeAll()
    }

    func recordStart() {
        starts += 1
        resumeReady(&startWaiters, reached: starts)
    }

    func recordStop() {
        stops += 1
        resumeReady(&stopWaiters, reached: stops)
    }

    func waitForStarts(_ count: Int) async {
        guard starts < count else { return }
        await withCheckedContinuation { startWaiters.append((count, $0)) }
    }

    func waitForStops(_ count: Int) async {
        guard stops < count else { return }
        await withCheckedContinuation { stopWaiters.append((count, $0)) }
    }

    private func resumeReady(_ waiters: inout [(Int, CheckedContinuation<Void, Never>)], reached count: Int) {
        let ready = waiters.filter { $0.0 <= count }
        waiters.removeAll { $0.0 <= count }
        ready.forEach { $0.1.resume() }
    }
}

private final class CancellationURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        ["api.openai.com", "openrouter.ai", "api.anthropic.com"].contains(request.url?.host ?? "")
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Task { await CancellationProtocolEvents.shared.recordStart() }
    }

    override func stopLoading() {
        Task { await CancellationProtocolEvents.shared.recordStop() }
    }
}

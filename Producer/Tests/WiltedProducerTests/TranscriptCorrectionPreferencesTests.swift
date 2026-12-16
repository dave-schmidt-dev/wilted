import Foundation
import Testing
@testable import WiltedProducer

struct TranscriptCorrectionPreferencesTests {
    private func isolated(_ body: (UserDefaults, AdLabellerPreferences, TranscriptCorrectionPreferences) throws -> Void) rethrows {
        let name = "TranscriptCorrectionPreferencesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        try body(defaults, AdLabellerPreferences(preferences: defaults), TranscriptCorrectionPreferences(preferences: defaults))
    }

    @Test func aMissingEnabledValueReadsTrueAndCanBeSwitchedOff() {
        isolated { defaults, _, correction in
            #expect(correction.isEnabled)
            correction.isEnabled = false
            #expect(!correction.isEnabled)
            #expect(defaults.object(forKey: "wilted.transcriptCorrection.enabled") as? Bool == false)
        }
    }

    @Test func openCodeProvidersDefaultToDeepSeekFlashAtLow() {
        isolated { _, adLabeller, correction in
            for provider in [AdLabellerProvider.opencodeGoKey, .openCodeCLI] {
                adLabeller.provider = provider
                // The ad-finding model does not change the correction default.
                adLabeller.setModelID("deepseek-v4-pro", for: provider)
                #expect(correction.resolved(adLabeller: adLabeller)
                    == .init(provider: provider, modelID: "deepseek-v4.1-flash", level: "low"))
            }
        }
    }

    @Test func otherProvidersDefaultToTheirAdFindingModelAndLevel() {
        isolated { _, adLabeller, correction in
            adLabeller.provider = .anthropicKey
            adLabeller.setModelID("claude-opus-5-5", for: .anthropicKey)
            adLabeller.setLevel("high", for: .anthropicKey)
            #expect(correction.resolved(adLabeller: adLabeller)
                == .init(provider: .anthropicKey, modelID: "claude-opus-5-5", level: "high"))
            adLabeller.provider = .openAIKey
            #expect(correction.resolved(adLabeller: adLabeller) == nil, "no typed model id yet")
            adLabeller.setModelID("my-typed-model", for: .openAIKey)
            #expect(correction.resolved(adLabeller: adLabeller)
                == .init(provider: .openAIKey, modelID: "my-typed-model", level: "low"))
        }
    }

    @Test func savedValuesPerProviderWinWhenValid() {
        isolated { _, adLabeller, correction in
            correction.setModelID("deepseek-v4-pro", for: .opencodeGoKey)
            correction.setLevel("max", for: .opencodeGoKey)
            correction.setModelID("claude-haiku-5-5", for: .anthropicKey)
            correction.setLevel("medium", for: .anthropicKey)
            adLabeller.provider = .opencodeGoKey
            #expect(correction.resolved(adLabeller: adLabeller)?.modelID == "deepseek-v4-pro")
            #expect(correction.resolved(adLabeller: adLabeller)?.level == "max")
            adLabeller.provider = .anthropicKey
            #expect(correction.resolved(adLabeller: adLabeller)
                == .init(provider: .anthropicKey, modelID: "claude-haiku-5-5", level: "medium"))
            adLabeller.provider = .openRouterKey
            correction.setModelID("any/typed-id", for: .openRouterKey)
            correction.setLevel("anything", for: .openRouterKey)
            #expect(correction.resolved(adLabeller: adLabeller)
                == .init(provider: .openRouterKey, modelID: "any/typed-id", level: "anything"))
        }
    }

    @Test func anInvalidSavedModelOrLevelFallsBackToTheDefault() {
        isolated { _, adLabeller, correction in
            adLabeller.provider = .opencodeGoKey
            correction.setModelID("not-a-model", for: .opencodeGoKey)
            correction.setLevel("xhigh", for: .opencodeGoKey)
            #expect(correction.resolved(adLabeller: adLabeller)
                == .init(provider: .opencodeGoKey, modelID: "deepseek-v4.1-flash", level: "low"))
            // A saved level the saved model does not support falls back too.
            adLabeller.provider = .anthropicKey
            correction.setModelID("claude-haiku-5-5", for: .anthropicKey)
            correction.setLevel("max", for: .anthropicKey)
            #expect(correction.resolved(adLabeller: adLabeller)?.level == "low")
            correction.setModelID(nil, for: .anthropicKey)
            #expect(correction.modelID(for: .anthropicKey) == nil)
        }
    }

    @Test func supportedLevelsComeFromTheCatalogAndUnlistedModelsAcceptAny() {
        isolated { _, _, _ in
            #expect(TranscriptCorrectionPreferences.supportedLevels(of: "deepseek-v4-pro", for: .opencodeGoKey)
                == ["default", "low", "high", "max"])
            #expect(TranscriptCorrectionPreferences.supportedLevels(of: "claude-haiku-5-5", for: .anthropicKey)
                == ["low", "medium", "high"])
            // A model the catalog does not list is typed in and accepts any level.
            #expect(TranscriptCorrectionPreferences.supportedLevels(of: "any/typed-id", for: .openRouterKey) == nil)
            #expect(TranscriptCorrectionPreferences.supportedLevels(of: "not-a-model", for: .opencodeGoKey) == nil)
        }
    }

    @Test func switchedOffResolvesToNothing() {
        isolated { _, adLabeller, correction in
            correction.isEnabled = false
            #expect(correction.resolved(adLabeller: adLabeller) == nil)
        }
    }
}

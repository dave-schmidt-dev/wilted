import Foundation
import Testing
@testable import WiltedProducer

struct TranscriptCorrectionPreferencesTests {
    private func isolated(
        _ body: (UserDefaults, AdLabellerPreferences, TranscriptCorrectionPreferences) throws -> Void
    ) rethrows {
        let name = "TranscriptCorrectionPreferencesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        try body(
            defaults,
            AdLabellerPreferences(preferences: defaults),
            TranscriptCorrectionPreferences(preferences: defaults)
        )
    }

    @Test func freshSetupStartsOffAndUnavailableAndIgnoresAdLabellerProvider() {
        isolated { defaults, adLabeller, correction in
            #expect(!correction.isEnabled)
            #expect(correction.destination == .unavailable)
            #expect(!correction.hasUnsupportedSavedDestination)
            #expect(correction.resolved(adLabeller: adLabeller) == nil)

            adLabeller.provider = .anthropicKey
            adLabeller.isEnabled = true
            #expect(correction.destination == .unavailable)
            #expect(!correction.isEnabled)
            #expect(correction.resolved(adLabeller: adLabeller) == nil)

            // Enabling without a chosen destination fails closed.
            correction.isEnabled = true
            #expect(!correction.isEnabled)
            #expect(correction.resolved(adLabeller: adLabeller) == nil)
            #expect(defaults.object(forKey: "wilted.transcriptCorrection.enabled") as? Bool == false)
        }
    }

    @Test func localDestinationPersistsIndependentOfAdProviderAndResolvesCloudToNil() {
        isolated { defaults, adLabeller, correction in
            correction.destination = .local
            #expect(correction.destination == .local)
            #expect(!correction.isEnabled)
            #expect(defaults.object(forKey: "wilted.transcriptCorrection.enabled") as? Bool == false)

            correction.isEnabled = true
            #expect(correction.isEnabled)
            #expect(correction.destination == .local)
            #expect(correction.resolved(adLabeller: adLabeller) == nil)

            adLabeller.provider = .openAIKey
            adLabeller.setModelID("gpt-4o", for: .openAIKey)
            let reopened = TranscriptCorrectionPreferences(preferences: defaults)
            #expect(reopened.destination == .local)
            #expect(reopened.isEnabled)
            #expect(reopened.resolved(adLabeller: adLabeller) == nil)
            #expect(defaults.object(forKey: "wilted.transcriptCorrection.enabled") as? Bool == false)
        }
    }

    @Test func cloudDestinationBindsOnceWritesLegacyFalseAndRevokesOnUnapprovedChange() {
        isolated { defaults, adLabeller, correction in
            adLabeller.provider = .claudeCodeCLI
            correction.destination = .provider(.opencodeGoKey)
            #expect(!correction.isEnabled, "setting a destination alone must not activate sends")
            #expect(defaults.object(forKey: "wilted.transcriptCorrection.enabled") as? Bool == false)

            correction.isEnabled = true
            #expect(correction.isEnabled)
            #expect(correction.resolved(adLabeller: adLabeller)
                == .init(provider: .opencodeGoKey, modelID: "deepseek-v4.1-flash", level: "low"))
            #expect(defaults.object(forKey: "wilted.transcriptCorrection.enabled") as? Bool == false)

            // Switching the ad-finding provider never moves the bound correction destination.
            adLabeller.provider = .anthropicKey
            #expect(correction.destination == .provider(.opencodeGoKey))
            #expect(correction.resolved(adLabeller: adLabeller)?.provider == .opencodeGoKey)

            // Changing the correction destination disables sends until re-enabled.
            correction.destination = .provider(.anthropicKey)
            #expect(correction.destination == .provider(.anthropicKey))
            #expect(!correction.isEnabled)
            #expect(correction.resolved(adLabeller: adLabeller) == nil)

            correction.isEnabled = true
            #expect(correction.isEnabled)
            #expect(correction.resolved(adLabeller: adLabeller)?.provider == .anthropicKey)

            // Raw destination mutation without matching approval fails closed.
            defaults.set("openCodeCLI", forKey: "wilted.transcriptCorrection.destination")
            #expect(correction.destination == .provider(.openCodeCLI))
            #expect(!correction.isEnabled)
            #expect(correction.resolved(adLabeller: adLabeller) == nil)
        }
    }

    @Test func malformedAndUnknownRawValuesNeverResolveToCloud() {
        isolated { defaults, adLabeller, correction in
            correction.destination = .provider(.opencodeGoKey)
            correction.isEnabled = true
            #expect(correction.isEnabled)

            for badValue: Any in ["future-provider", "openai", "", " opencodeGoKey ", 42, ["opencodeGoKey"]] {
                defaults.set(badValue, forKey: "wilted.transcriptCorrection.destination")
                #expect(correction.destination == .unavailable)
                #expect(correction.hasUnsupportedSavedDestination)
                #expect(!correction.isEnabled)
                #expect(correction.resolved(adLabeller: adLabeller) == nil)
            }

            // Non-boolean modern enabled values fail closed too.
            correction.destination = .provider(.opencodeGoKey)
            defaults.set("opencodeGoKey", forKey: "wilted.transcriptCorrection.approvedDestination")
            for badEnabled: Any in ["true", 1, ["true"]] {
                defaults.set(badEnabled, forKey: "wilted.transcriptCorrection.independentEnabled")
                #expect(!correction.isEnabled)
                #expect(correction.resolved(adLabeller: adLabeller) == nil)
            }
        }
    }

    @Test func legacyMigrationPinsAuthorizedOpenCodeOncePreservesExplicitOffAndBlocksRollback() {
        // 1. Explicit .provider = opencodeGoKey, default enabled (missing legacy key) -> enabled on Go, legacy false.
        isolated { defaults, adLabeller, correction in
            defaults.set("opencodeGoKey", forKey: "wilted.adLabeller.provider")
            correction.setModelID("deepseek-v4-pro", for: .opencodeGoKey)
            correction.setLevel("high", for: .opencodeGoKey)
            correction.migrateLegacyOpenCodeIfNeeded()

            #expect(correction.destination == .provider(.opencodeGoKey))
            #expect(correction.isEnabled)
            #expect(defaults.object(forKey: "wilted.transcriptCorrection.enabled") as? Bool == false)
            #expect(correction.resolved(adLabeller: adLabeller)
                == .init(provider: .opencodeGoKey, modelID: "deepseek-v4-pro", level: "high"))

            // Later ad-provider change and second migration call leave correction pinned to Go.
            adLabeller.provider = .anthropicKey
            correction.migrateLegacyOpenCodeIfNeeded()
            #expect(correction.destination == .provider(.opencodeGoKey))
            #expect(correction.isEnabled)
            #expect(correction.resolved(adLabeller: adLabeller)?.provider == .opencodeGoKey)
        }

        // 2. Absent .provider + useOpenCodeCLI = true, both default-on and explicit legacy off.
        for legacyOff in [false, true] {
            isolated { defaults, adLabeller, correction in
                defaults.set(true, forKey: "wilted.adLabeller.useOpenCodeCLI")
                if legacyOff {
                    defaults.set(false, forKey: "wilted.transcriptCorrection.enabled")
                }
                correction.migrateLegacyOpenCodeIfNeeded()

                #expect(correction.destination == .provider(.openCodeCLI))
                #expect(correction.isEnabled == !legacyOff)
                #expect(defaults.object(forKey: "wilted.transcriptCorrection.enabled") as? Bool == false)
                #expect(defaults.object(forKey: "wilted.adLabeller.provider") == nil,
                    "correction migration must never write ad-finding keys")
                if legacyOff {
                    #expect(correction.resolved(adLabeller: adLabeller) == nil)
                } else {
                    #expect(correction.resolved(adLabeller: adLabeller)?.provider == .openCodeCLI)
                }
            }
        }

        // 3. Explicit legacy correction enabled=true with clear historical Go configuration and absent .provider.
        isolated { defaults, adLabeller, correction in
            defaults.set(true, forKey: "wilted.transcriptCorrection.enabled")
            defaults.set(false, forKey: "wilted.adLabeller.useOpenCodeCLI")
            defaults.set(1, forKey: "wilted.adLabeller.providerKeyGeneration.opencodeGoKey")
            correction.migrateLegacyOpenCodeIfNeeded()

            #expect(correction.destination == .provider(.opencodeGoKey))
            #expect(correction.isEnabled)
            #expect(correction.resolved(adLabeller: adLabeller)?.provider == .opencodeGoKey)
            #expect(defaults.object(forKey: "wilted.transcriptCorrection.enabled") as? Bool == false)
        }
    }

    @Test func implicitLegacyGoWithAdSettingsAloneCannotAuthorizeCloudCorrection() {
        isolated { defaults, adLabeller, correction in
            defaults.set(1, forKey: "wilted.adLabeller.providerKeyGeneration.opencodeGoKey")
            adLabeller.setModelID("deepseek-v4.1-flash", for: .opencodeGoKey)
            #expect(defaults.object(forKey: "wilted.adLabeller.provider") == nil)
            #expect(defaults.object(forKey: "wilted.transcriptCorrection.enabled") == nil)
            correction.migrateLegacyOpenCodeIfNeeded()
            #expect(!correction.isEnabled)
            #expect(correction.destination == .unavailable)
            #expect(correction.resolved(adLabeller: adLabeller) == nil)
            adLabeller.provider = .openCodeCLI
            correction.migrateLegacyOpenCodeIfNeeded()
            #expect(correction.resolved(adLabeller: adLabeller) == nil)
        }
    }

    @Test func legacyMigrationRefusesFreshFalseCLIUnknownMalformedAndNonOpenCodeSuites() {
        // Fresh suite: stays off and unavailable.
        isolated { defaults, adLabeller, correction in
            correction.migrateLegacyOpenCodeIfNeeded()
            #expect(correction.destination == .unavailable)
            #expect(!correction.isEnabled)
            #expect(correction.resolved(adLabeller: adLabeller) == nil)
            #expect(defaults.object(forKey: "wilted.transcriptCorrection.enabled") as? Bool == false)
        }

        // Explicit useOpenCodeCLI=false alone (even with legacy correction true) is not configured Go.
        for legacyFlag in [nil, false, true] as [Bool?] {
            isolated { defaults, _, correction in
                defaults.set(false, forKey: "wilted.adLabeller.useOpenCodeCLI")
                if let legacyFlag {
                    defaults.set(legacyFlag, forKey: "wilted.transcriptCorrection.enabled")
                }
                correction.migrateLegacyOpenCodeIfNeeded()
                #expect(correction.destination == .unavailable)
                #expect(!correction.isEnabled)
            }
        }

        // Non-OpenCode providers never auto-activate for correction.
        for provider in [AdLabellerProvider.claudeCodeCLI, .codexCLI, .openRouterKey, .openAIKey, .anthropicKey] {
            isolated { defaults, _, correction in
                defaults.set(provider.rawValue, forKey: "wilted.adLabeller.provider")
                defaults.set(true, forKey: "wilted.transcriptCorrection.enabled")
                correction.migrateLegacyOpenCodeIfNeeded()
                #expect(correction.destination == .unavailable)
                #expect(!correction.isEnabled)
            }
        }

        // Unknown or malformed .provider must never fall through, even when useOpenCodeCLI=true.
        for malformed: Any in ["mistyped-provider", "", 99] {
            isolated { defaults, _, correction in
                defaults.set(malformed, forKey: "wilted.adLabeller.provider")
                defaults.set(true, forKey: "wilted.adLabeller.useOpenCodeCLI")
                defaults.set(true, forKey: "wilted.transcriptCorrection.enabled")
                correction.migrateLegacyOpenCodeIfNeeded()
                #expect(correction.destination == .unavailable)
                #expect(!correction.isEnabled)
            }
        }

        // Malformed non-boolean useOpenCodeCLI or legacy enabled fails closed.
        isolated { defaults, _, correction in
            defaults.set("true", forKey: "wilted.adLabeller.useOpenCodeCLI")
            defaults.set(1, forKey: "wilted.adLabeller.providerKeyGeneration.opencodeGoKey")
            defaults.set(true, forKey: "wilted.transcriptCorrection.enabled")
            correction.migrateLegacyOpenCodeIfNeeded()
            #expect(correction.destination == .unavailable)
            #expect(!correction.isEnabled)
        }
    }

    @Test func openCodeProvidersDefaultToDeepSeekFlashAtLow() {
        isolated { _, adLabeller, correction in
            for provider in [AdLabellerProvider.opencodeGoKey, .openCodeCLI] {
                adLabeller.provider = .anthropicKey
                adLabeller.setModelID("deepseek-v4-pro", for: provider)
                correction.destination = .provider(provider)
                correction.isEnabled = true
                #expect(correction.resolved(adLabeller: adLabeller)
                    == .init(provider: provider, modelID: "deepseek-v4.1-flash", level: "low"))
            }
        }
    }

    @Test func confirmingAProviderPinsItsInitialModelAndNeverFollowsLaterAdEdits() {
        isolated { _, adLabeller, correction in
            adLabeller.setModelID("claude-opus-5-5", for: .anthropicKey)
            adLabeller.setLevel("high", for: .anthropicKey)
            correction.destination = .provider(.anthropicKey)
            correction.isEnabled = true
            #expect(correction.resolved(adLabeller: adLabeller)
                == .init(provider: .anthropicKey, modelID: "claude-opus-5-5", level: "high"))

            adLabeller.setModelID("claude-haiku-5-5", for: .anthropicKey)
            adLabeller.setLevel("low", for: .anthropicKey)
            #expect(correction.resolved(adLabeller: adLabeller)
                == .init(provider: .anthropicKey, modelID: "claude-opus-5-5", level: "high"))

            correction.destination = .provider(.openAIKey)
            correction.isEnabled = true
            #expect(!correction.isEnabled)
            #expect(correction.resolved(adLabeller: adLabeller) == nil, "no typed model id yet")
            adLabeller.setModelID("ad-only", for: .openAIKey)
            #expect(correction.resolvedConfiguration(for: .openAIKey, adLabeller: adLabeller) == nil)
            #expect(correction.resolved(adLabeller: adLabeller) == nil)
            correction.setModelID("my-typed-model", for: .openAIKey)
            #expect(!correction.isEnabled, "saving a model does not grant permission")
            correction.isEnabled = true
            #expect(correction.resolved(adLabeller: adLabeller)
                == .init(provider: .openAIKey, modelID: "my-typed-model", level: "low"))

            // An explicitly empty correction override must not silently fall back to ad-finding's typed model.
            correction.setModelID("", for: .openAIKey)
            #expect(correction.resolved(adLabeller: adLabeller) == nil)
        }
    }

    @Test func savedValuesPerProviderWinWhenValid() {
        isolated { _, adLabeller, correction in
            correction.setModelID("deepseek-v4-pro", for: .opencodeGoKey)
            correction.setLevel("max", for: .opencodeGoKey)
            correction.setModelID("claude-haiku-5-5", for: .anthropicKey)
            correction.setLevel("medium", for: .anthropicKey)

            correction.destination = .provider(.opencodeGoKey)
            correction.isEnabled = true
            #expect(correction.resolved(adLabeller: adLabeller)?.modelID == "deepseek-v4-pro")
            #expect(correction.resolved(adLabeller: adLabeller)?.level == "max")

            correction.destination = .provider(.anthropicKey)
            correction.isEnabled = true
            #expect(correction.resolved(adLabeller: adLabeller)
                == .init(provider: .anthropicKey, modelID: "claude-haiku-5-5", level: "medium"))

            correction.destination = .provider(.openRouterKey)
            correction.setModelID("any/typed-id", for: .openRouterKey)
            correction.setLevel("anything", for: .openRouterKey)
            correction.isEnabled = true
            #expect(correction.resolved(adLabeller: adLabeller)
                == .init(provider: .openRouterKey, modelID: "any/typed-id", level: "anything"))
        }
    }

    @Test func invalidSavedCatalogModelsFailClosedAndInvalidLevelsStaySupported() {
        isolated { defaults, adLabeller, correction in
            correction.destination = .provider(.opencodeGoKey)
            correction.isEnabled = true
            adLabeller.setModelID("deepseek-v4-pro", for: .opencodeGoKey)

            let modelKey = "wilted.transcriptCorrection.providerModel.opencodeGoKey"
            for invalid: Any in ["retired-model", "", "  ", 42, ["deepseek-v4-pro"]] {
                defaults.set(invalid, forKey: modelKey)
                #expect(correction.resolvedConfiguration(for: .opencodeGoKey, adLabeller: adLabeller) == nil)
                #expect(correction.resolved(adLabeller: adLabeller) == nil)
            }

            correction.destination = .provider(.anthropicKey)
            correction.isEnabled = true
            adLabeller.setModelID("retired-ad-model", for: .anthropicKey)
            #expect(correction.resolved(adLabeller: adLabeller)?.modelID == "claude-sonnet-5-5")

            correction.setModelID("claude-haiku-5-5", for: .anthropicKey)
            correction.setLevel("max", for: .anthropicKey)
            #expect(correction.resolved(adLabeller: adLabeller)?.level == "low")
            correction.setModelID(nil, for: .anthropicKey)
            #expect(correction.modelID(for: .anthropicKey) == nil)
            #expect(correction.resolvedConfiguration(for: .anthropicKey, adLabeller: adLabeller) == nil)
            #expect(correction.resolved(adLabeller: adLabeller) == nil)
        }
    }

    @Test func supportedLevelsComeFromTheCatalogAndUnlistedModelsAcceptAny() {
        isolated { _, _, _ in
            #expect(TranscriptCorrectionPreferences.supportedLevels(of: "deepseek-v4-pro", for: .opencodeGoKey)
                == ["default", "low", "high", "max"])
            #expect(TranscriptCorrectionPreferences.supportedLevels(of: "claude-haiku-5-5", for: .anthropicKey)
                == ["low", "medium", "high"])
            #expect(TranscriptCorrectionPreferences.supportedLevels(of: "any/typed-id", for: .openRouterKey) == nil)
            #expect(TranscriptCorrectionPreferences.supportedLevels(of: "not-a-model", for: .opencodeGoKey) == nil)
        }
    }

    @Test func switchedOffResolvesToNothingWhileRetainingInspectableProviderConfiguration() {
        isolated { _, adLabeller, correction in
            correction.destination = .provider(.anthropicKey)
            correction.setModelID("claude-haiku-5-5", for: .anthropicKey)
            correction.isEnabled = false
            #expect(correction.resolved(adLabeller: adLabeller) == nil)
            #expect(correction.resolvedConfiguration(for: .anthropicKey, adLabeller: adLabeller)
                == .init(provider: .anthropicKey, modelID: "claude-haiku-5-5", level: "low"))
        }
    }
}

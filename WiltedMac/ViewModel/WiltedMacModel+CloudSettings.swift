import Foundation
import WiltedDomain
import WiltedLibrary
import WiltedProducer

/// Explicitly injected authority setup used by synthetic Settings journeys.
/// Shipping builds leave this nil until a supported connection is available.
struct WiltedMacCloudSettingsInjection: Sendable {
    let id = UUID()
    let feedID: ItemID
    let feedName: String
    let scope: PreparationAuthorityScope
    let consent: PreparationAuthorityFeedConsent
    let transport: any PreparationAuthorityTransport

    init(feedID: ItemID, feedName: String, scope: PreparationAuthorityScope,
         consent: PreparationAuthorityFeedConsent, transport: any PreparationAuthorityTransport) {
        self.feedID = feedID
        self.feedName = feedName
        self.scope = scope
        self.consent = consent
        self.transport = transport
    }
}

extension WiltedMacModel {
    var cloudPreparationSettingsSummary: CloudPreparationSettingsSummary {
        get { cloudState.preparationSettingsSummary }
        set { cloudState.preparationSettingsSummary = newValue }
    }

    var cloudPreparationSettingsIsChecking: Bool {
        get { cloudState.preparationSettingsIsChecking }
        set { cloudState.preparationSettingsIsChecking = newValue }
    }

    var cloudPreparationSettingsInjection: WiltedMacCloudSettingsInjection? {
        get { cloudState.preparationSettingsInjection }
        set {
            if cloudState.preparationSettingsInjection?.feedID != newValue?.feedID {
                cloudState.preparationSettingsFailure = nil
            }
            cloudState.preparationSettingsInjection = newValue
        }
    }

    var cloudPreparationSettingsFailure: String? {
        get { cloudState.preparationSettingsFailure }
        set { cloudState.preparationSettingsFailure = newValue }
    }

    var canRetryCloudPreparationConnection: Bool {
        guard let scope = cloudState.preparationSettingsCurrentScope else { return false }
        return cloudDeliveryFactory != nil || cloudDelivery?.scope == scope
    }

    var canRetryCloudPreparationTransfer: Bool {
        guard [.activationPending, .cloudUnverified, .cloudConnected, .returnPending, .applyingLocal]
                .contains(cloudPreparationSettingsSummary.phase),
              let injection = cloudPreparationSettingsInjection,
              cloudState.preparationSettingsCurrentFeedID == injection.feedID,
              let scope = cloudState.preparationSettingsCurrentScope else { return false }
        return cloudPreparationSettingsInjectionMatches(injection, scope: scope, includingEpoch: false)
    }

    var canVerifyCloudPreparationAuthority: Bool { canRetryCloudPreparationTransfer }

    var canStartCloudPreparationFromSettings: Bool {
        guard !cloudPreparationSettingsIsChecking,
              cloudPreparationSettingsSummary.phase == .local,
              let injection = cloudPreparationSettingsInjection,
              cloudState.preparationSettingsCurrentFeedID == injection.feedID,
              injection.consent.feedID == injection.feedID,
              injection.scope.feedID == injection.feedID.rawValue,
              injection.scope.protocolVersion == PreparationAuthorityScope.currentProtocolVersion else { return false }
        if let scope = cloudState.preparationSettingsCurrentScope {
            return cloudPreparationSettingsInjectionMatches(injection, scope: scope, includingEpoch: true)
        }
        return injection.scope.epoch == 0
    }

    /// Reads only the bound Local store and its durable authority journals.
    /// No service, account, credential, or delivery is initialized here.
    func refreshCloudPreparationSettings(actionFailure: String? = nil) async {
        guard !cloudPreparationSettingsIsChecking else { return }
        cloudPreparationSettingsFailure = actionFailure
        cloudPreparationSettingsIsChecking = true
        cloudState.preparationSettingsCurrentFeedID = nil
        cloudState.preparationSettingsCurrentScope = nil
        defer { cloudPreparationSettingsIsChecking = false }
        guard let store, store === self.store else {
            cloudPreparationSettingsSummary = CloudPreparationSettingsSummary(
                phase: .blocked, reason: "The library is not ready to verify preparation ownership."
            )
            return
        }

        do {
            let feeds = try await store.podcastFeeds()
            guard self.store === store else {
                cloudPreparationSettingsSummary = CloudPreparationSettingsSummary(
                    phase: .blocked, reason: "The library changed while checking. Reopen Settings to verify preparation."
                )
                return
            }
            var journals: [(feed: PodcastFeed, journal: PreparationAuthorityJournal)] = []
            var confirmedLocalByFeed: [ItemID: PreparationAuthorityScope] = [:]
            for feed in feeds {
                let journalStore = try await store.preparationAuthorityJournalStore(for: feed.itemID)
                guard self.store === store else {
                    cloudPreparationSettingsSummary = CloudPreparationSettingsSummary(
                        phase: .blocked, reason: "The library changed while checking. Reopen Settings to verify preparation."
                    )
                    return
                }
                if let journal = try journalStore.load() {
                    journals.append((feed, journal))
                } else if let scope = try journalStore.confirmedLocalScope(), scope.epoch > 0 {
                    confirmedLocalByFeed[feed.itemID] = scope
                }
            }
            guard self.store === store else {
                cloudPreparationSettingsSummary = CloudPreparationSettingsSummary(
                    phase: .blocked, reason: "The library changed while checking. Reopen Settings to verify preparation."
                )
                return
            }
            guard journals.count <= 1 else {
                cloudPreparationSettingsSummary = CloudPreparationSettingsSummary(
                    phase: .blocked,
                    reason: "More than one feed is waiting for an ownership decision. Local preparation stays paused."
                )
                return
            }
            if let (feed, journal) = journals.first {
                cloudState.preparationSettingsCurrentFeedID = feed.itemID
                cloudState.preparationSettingsCurrentScope = journal.scope
                if journal.phase != .activeCloud
                    || cloudState.preparationSettingsVerifiedAuthority != WiltedMacCloudPreparationSettingsProof(
                        scope: journal.scope, journalID: journal.journalID, generation: journal.generation
                    ) {
                    cloudState.preparationSettingsVerifiedAuthority = nil
                }
                let name = settingsFeedName(feed)
                guard journal.scope.feedID == feed.itemID.rawValue else {
                    cloudPreparationSettingsSummary = CloudPreparationSettingsSummary(
                        phase: .blocked, feedName: name,
                        reason: "Cloud status could not be matched to this feed. Local preparation stays paused."
                    )
                    return
                }
                let phase: CloudPreparationSettingsSummary.Phase
                switch journal.phase {
                case .drainingLocal, .preparingCloud:
                    phase = .activationPending
                case .activeCloud:
                    let connected = cloudDelivery?.scope == journal.scope
                        && cloudAuthorityScope == journal.scope
                        && cloudCatalogSnapshot?.scope == journal.scope
                        && cloudCatalogMessage == nil
                    let verified = cloudState.preparationSettingsVerifiedAuthority ==
                        WiltedMacCloudPreparationSettingsProof(
                            scope: journal.scope, journalID: journal.journalID, generation: journal.generation
                        )
                    phase = connected || verified ? .cloudConnected : .cloudUnverified
                case .returningLocal:
                    phase = .returnPending
                case .applyingLocal:
                    phase = .applyingLocal
                }
                let matchingInjection = cloudPreparationSettingsInjection.map {
                    cloudPreparationSettingsInjectionMatches($0, scope: journal.scope, includingEpoch: false)
                } ?? false
                let reason = cloudPreparationSettingsFailure ?? (phase == .cloudUnverified
                    ? (canRetryCloudPreparationConnection
                        ? "Cloud owns this feed, but this Mac has not confirmed its connection. Check the cloud connection before retrying."
                        : "Cloud owns this feed. Restore the cloud connection on this Mac to continue; Local preparation stays paused.")
                    : (phase == .cloudConnected && !matchingInjection
                        ? "To return this feed safely, restore the cloud connection that started it."
                    : ([.activationPending, .returnPending, .applyingLocal].contains(phase) && !matchingInjection
                        ? "Cloud ownership is still changing. Restore the cloud connection that started it to retry; Local stays paused."
                        : nil)))
                cloudPreparationSettingsSummary = CloudPreparationSettingsSummary(
                    phase: phase, feedName: name, reason: reason
                )
                return
            }
            let selected = cloudPreparationSettingsInjection
            let confirmedFeed = selected.flatMap { injection in
                feeds.first { $0.itemID == injection.feedID }
            }
            let confirmedLocalScope = selected.flatMap { confirmedLocalByFeed[$0.feedID] }
            let localFeed = confirmedFeed
            cloudState.preparationSettingsCurrentFeedID = localFeed?.itemID
            cloudState.preparationSettingsCurrentScope = confirmedLocalScope
            let localName = localFeed.map(settingsFeedName)
            let hasPriorCloudEpoch = (confirmedLocalScope?.epoch ?? 0) > 0
            let phase: CloudPreparationSettingsSummary.Phase = selected == nil ? .unavailable : .local
            let setupMatchesLocal: Bool = {
                guard let selected, confirmedFeed?.itemID == selected.feedID,
                      selected.consent.feedID == selected.feedID,
                      selected.scope.feedID == selected.feedID.rawValue,
                      selected.scope.protocolVersion == PreparationAuthorityScope.currentProtocolVersion else {
                    return false
                }
                if let confirmedLocalScope {
                    return cloudPreparationSettingsInjectionMatches(
                        selected, scope: confirmedLocalScope, includingEpoch: true
                    )
                }
                return selected.scope.epoch == 0
            }()
            let localReason: String? = {
                guard let selected else { return "Per-feed handoff isn't set up. For Google Cloud transcription, use Preparing → Transcription." }
                guard confirmedFeed?.itemID == selected.feedID else {
                    return "Select this feed from the library again before confirming cloud setup."
                }
                guard setupMatchesLocal else {
                    return "This feed is Local, but its cloud setup is out of date. Create fresh consent before another handoff."
                }
                return hasPriorCloudEpoch ? "Cloud confirmed the return to this Mac." : nil
            }()
            cloudPreparationSettingsSummary = CloudPreparationSettingsSummary(
                phase: phase, feedName: localName,
                reason: cloudPreparationSettingsFailure ?? localReason
            )
        } catch {
            guard self.store === store else {
                cloudPreparationSettingsSummary = CloudPreparationSettingsSummary(
                    phase: .blocked, reason: "The library changed while checking. Reopen Settings to verify preparation."
                )
                return
            }
            cloudPreparationSettingsSummary = CloudPreparationSettingsSummary(
                phase: .blocked,
                feedName: cloudPreparationSettingsInjection?.feedName,
                reason: cloudPreparationSettingsFailure
                    ?? "Saved preparation ownership could not be verified. Local and cloud work stay paused."
            )
        }
    }

    func beginCloudPreparationFromSettings(
        consentingTo injection: WiltedMacCloudSettingsInjection,
        confirmedPublicFeed: Bool,
        confirmedBaselineMetadata: Bool,
        confirmedSyntheticFixtureLabels: Bool = false
    ) async {
        guard confirmedPublicFeed, confirmedBaselineMetadata,
              confirmedSyntheticFixtureLabels == injection.consent.syntheticFixtureLabelsApproved,
              !cloudPreparationSettingsIsChecking else { return }
        guard let current = cloudPreparationSettingsInjection, current.id == injection.id else {
            await refreshCloudPreparationSettings(
                actionFailure: "The selected feed changed. Review consent again before continuing."
            )
            return
        }
        guard injection.feedID == injection.consent.feedID,
              injection.scope.feedID == injection.feedID.rawValue else { return }
        guard canStartCloudPreparationFromSettings else {
            await refreshCloudPreparationSettings(
                actionFailure: "This feed's setup is out of date. Create fresh consent before another handoff."
            )
            return
        }
        cloudPreparationSettingsFailure = nil
        cloudPreparationSettingsSummary = CloudPreparationSettingsSummary(
            phase: .activationPending, feedName: injection.feedName,
            reason: "Waiting for the activation to be acknowledged."
        )
        cloudPreparationSettingsIsChecking = true
        var actionFailure: String?
        do {
            _ = try await beginCloudPreparationAuthority(
                scope: injection.scope, consent: injection.consent, transport: injection.transport
            )
        } catch let error as PreparationAuthorityError {
            actionFailure = cloudPreparationSettingsRecoveryMessage(for: error)
        } catch {
            actionFailure = "The cloud handoff reply was not confirmed. Retry to finish safely."
        }
        cloudPreparationSettingsIsChecking = false
        await refreshCloudPreparationSettings(actionFailure: actionFailure)
    }

    func retryCloudPreparationFromSettings() async {
        guard !cloudPreparationSettingsIsChecking else { return }
        if cloudPreparationSettingsSummary.phase == .cloudUnverified {
            guard canRetryCloudPreparationConnection else { return }
            cloudPreparationSettingsFailure = nil
            cloudPreparationSettingsIsChecking = true
            await restoreCloudLarderIfOwned()
            cloudPreparationSettingsIsChecking = false
            await refreshCloudPreparationSettings()
            return
        }
        guard let injection = cloudPreparationSettingsInjection,
              cloudState.preparationSettingsCurrentFeedID == injection.feedID,
              canRetryCloudPreparationTransfer else { return }
        cloudPreparationSettingsFailure = nil
        cloudPreparationSettingsIsChecking = true
        var actionFailure: String?
        switch cloudPreparationSettingsSummary.phase {
        case .activationPending:
            do {
                try await validatePendingCloudOptInRetry(for: injection)
            } catch let error as PreparationAuthorityError {
                actionFailure = cloudPreparationSettingsRecoveryMessage(for: error)
            } catch {
                actionFailure = "The saved handoff could not be verified. Reopen Settings before continuing."
            }
            if actionFailure == nil {
                do {
                    _ = try await resumeCloudPreparationAuthorityOptIn(
                        consent: injection.consent, transport: injection.transport
                    )
                } catch let error as PreparationAuthorityError {
                    actionFailure = cloudPreparationSettingsRecoveryMessage(for: error)
                } catch {
                    actionFailure = "The cloud reply was not confirmed. Retry to check it again."
                }
            }
        case .returnPending, .applyingLocal:
            do {
                _ = try await resumeCloudPreparationAuthorityHandback(
                    feedID: injection.feedID, transport: injection.transport
                )
            } catch let error as PreparationAuthorityError {
                actionFailure = cloudPreparationSettingsRecoveryMessage(for: error)
            } catch {
                actionFailure = "The return reply was not confirmed. Retry to finish returning this feed to the Mac."
            }
        default:
            break
        }
        cloudPreparationSettingsIsChecking = false
        await refreshCloudPreparationSettings(actionFailure: actionFailure)
    }

    func verifyCloudPreparationAuthorityFromSettings() async {
        guard canVerifyCloudPreparationAuthority,
              !cloudPreparationSettingsIsChecking,
              let injection = cloudPreparationSettingsInjection,
              let store, cloudState.preparationSettingsCurrentFeedID == injection.feedID else { return }
        cloudPreparationSettingsFailure = nil
        cloudPreparationSettingsIsChecking = true
        cloudPreparationSettingsSummary = CloudPreparationSettingsSummary(
            phase: .checking, feedName: injection.feedName
        )
        var actionFailure: String?
        do {
            let journalStore = try await store.preparationAuthorityJournalStore(for: injection.feedID)
            guard self.store === store,
                  let journal = try journalStore.load(), journal.phase == .activeCloud,
                  cloudPreparationSettingsInjectionMatches(injection, scope: journal.scope, includingEpoch: false) else {
                throw PreparationAuthorityError.staleJournal
            }
            let coordinator = PreparationAuthorityCoordinator(journal: journalStore, transport: injection.transport)
            let authority = try await coordinator.confirmCloudAuthority()
            guard self.store === store,
                  authority.scope == journal.scope,
                  authority.journalID == journal.journalID,
                  authority.journalGeneration == journal.generation else {
                throw PreparationAuthorityError.staleJournal
            }
            cloudState.preparationSettingsVerifiedAuthority = WiltedMacCloudPreparationSettingsProof(
                scope: journal.scope, journalID: journal.journalID, generation: journal.generation
            )
        } catch let error as PreparationAuthorityError {
            actionFailure = cloudPreparationSettingsRecoveryMessage(for: error)
        } catch {
            actionFailure = "The cloud ownership reply was not confirmed. Check the connection and retry."
        }
        cloudPreparationSettingsIsChecking = false
        await refreshCloudPreparationSettings(actionFailure: actionFailure)
    }

    func returnCloudPreparationToLocalFromSettings(for selected: WiltedMacCloudSettingsInjection) async {
        guard !cloudPreparationSettingsIsChecking,
              let injection = cloudPreparationSettingsInjection,
              injection.id == selected.id,
              cloudState.preparationSettingsCurrentFeedID == injection.feedID,
              canRetryCloudPreparationTransfer else {
            await refreshCloudPreparationSettings(
                actionFailure: "The selected feed changed. Review the return before continuing."
            )
            return
        }
        cloudPreparationSettingsFailure = nil
        cloudPreparationSettingsSummary = CloudPreparationSettingsSummary(
            phase: .returnPending, feedName: injection.feedName,
            reason: "Waiting for cloud preparation to acknowledge the return."
        )
        cloudPreparationSettingsIsChecking = true
        var actionFailure: String?
        do {
            _ = try await returnCloudPreparationAuthorityToLocal(
                feedID: injection.feedID, transport: injection.transport
            )
        } catch let error as PreparationAuthorityError {
            actionFailure = cloudPreparationSettingsRecoveryMessage(for: error)
        } catch {
            actionFailure = "The return reply was not confirmed. Retry to finish returning this feed to the Mac."
        }
        cloudPreparationSettingsIsChecking = false
        await refreshCloudPreparationSettings(actionFailure: actionFailure)
    }

    private func settingsFeedName(_ feed: PodcastFeed) -> String {
        subscriptions.first(where: { $0.id == feed.itemID.rawValue })?.title ?? feed.title
    }

    private func cloudPreparationSettingsInjectionMatches(
        _ injection: WiltedMacCloudSettingsInjection,
        scope: PreparationAuthorityScope,
        includingEpoch: Bool
    ) -> Bool {
        injection.scope.ownerID == scope.ownerID
            && injection.scope.projectID == scope.projectID
            && injection.scope.producerID == scope.producerID
            && injection.scope.feedID == scope.feedID
            && injection.scope.protocolVersion == scope.protocolVersion
            && (!includingEpoch || injection.scope.epoch == scope.epoch)
    }

    private func cloudPreparationSettingsRecoveryMessage(for error: PreparationAuthorityError) -> String {
        switch error {
        case .snapshotMismatch, .invalidSnapshot:
            return "The saved handoff uses different consent. Restore the original setup and consent before continuing."
        case .wrongScope, .staleEpoch:
            return "The saved handoff belongs to a different feed setup. Restore the original feed setup before continuing."
        case .staleJournal, .localWorkFrozen, .transferConflict:
            return "The saved ownership record changed. Reopen Settings to verify this feed before continuing."
        case .serverRejected:
            return "The cloud service rejected the saved setup. Review the feed and consent before continuing."
        default:
            return "The saved handoff could not be verified. Reopen Settings before continuing."
        }
    }

    private func validatePendingCloudOptInRetry(
        for injection: WiltedMacCloudSettingsInjection
    ) async throws {
        guard let store else { throw PreparationAuthorityError.activeAuthorityUnavailable }
        let journalStore = try await store.preparationAuthorityJournalStore(for: injection.feedID)
        guard self.store === store,
              let pending = try journalStore.load(),
              pending.phase == .drainingLocal || pending.phase == .preparingCloud else {
            throw PreparationAuthorityError.staleJournal
        }
        guard cloudPreparationSettingsInjection?.id == injection.id,
              injection.consent.feedID == injection.feedID,
              cloudPreparationSettingsInjectionMatches(injection, scope: pending.scope, includingEpoch: true),
              pending.snapshot.scope == pending.scope,
              cloudState.preparationSettingsCurrentFeedID == injection.feedID,
              cloudState.preparationSettingsCurrentScope == pending.scope else {
            throw PreparationAuthorityError.wrongScope
        }

        let storedPolicy = pending.snapshot.records.first(where: { $0.kind == .policy })?.policy
        let consent = injection.consent
        let labelPolicyMatches = consent.syntheticFixtureLabelsApproved
            ? storedPolicy?.adFree == false
                && storedPolicy?.removeSelfPromotion == false
                && storedPolicy?.cloudLabellingApproved == true
                && storedPolicy?.cloudLabelProvider == "fixture"
            : storedPolicy?.adFree == nil
                && storedPolicy?.removeSelfPromotion == nil
                && storedPolicy?.cloudLabellingApproved == nil
                && storedPolicy?.cloudLabelProvider == nil
        guard let storedPolicy,
              storedPolicy.removeAds == consent.removeAds,
              storedPolicy.timezone == consent.timezone,
              storedPolicy.offPeakStartMinute == consent.offPeakStartMinute,
              storedPolicy.offPeakEndMinute == consent.offPeakEndMinute,
              labelPolicyMatches,
              self.store === store,
              cloudPreparationSettingsInjection?.id == injection.id,
              try journalStore.load() == pending else {
            throw PreparationAuthorityError.snapshotMismatch
        }
    }
}

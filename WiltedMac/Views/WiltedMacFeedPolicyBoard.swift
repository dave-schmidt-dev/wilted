import Foundation
import Observation
import os
import WiltedDomain
import WiltedLibrary
import WiltedProducer

/// Per-feed automation policies as the Feeds page needs them, read and written
/// through the library store.
///
/// The model keeps no copy of a feed's policy, so this board holds the loaded
/// values for the views. A choice shows at once and is written in order; the
/// board never edits a value it has not loaded, so a failed read cannot be
/// overwritten with defaults. Reload publishes each feed only after its policy,
/// rules, article and news state are all read, so a slow later feed never hides
/// settings that are already known or makes them unavailable. `reload()` and
/// `settle()` are awaitable so callers do not race reads or writes.
@MainActor @Observable
final class WiltedMacFeedPolicyBoard {
    private static let log = Logger(subsystem: "com.zerodelta.wilted.mac", category: "FeedPolicy")

    let model: WiltedMacModel
    /// Whether a labeller provider key is saved, injected so no test needs the Keychain.
    let hasProviderKey: @MainActor () -> Bool
    private(set) var policies: [String: FeedAutomationPolicy] = [:]
    private(set) var failedFeedIDs: Set<String> = []
    private(set) var loadState: LoadState = .idle
    /// The feeds that list posts rather than audio, and which of them the reader treats as news.
    private(set) var articleFeedIDs: Set<String> = []
    /// Article feeds marked News. Mirrored on the model, which keeps their posts out of the Feeds inbox.
    private(set) var newsFeedIDs: Set<String> = [] {
        didSet { if model.newsFeedIDs != newsFeedIDs { model.newsFeedIDs = newsFeedIDs } }
    }
    /// The podcast feeds whose preparation also removes the show's own promotion.
    private(set) var selfPromotionFeedIDs: Set<String> = []
    private(set) var loudnessFeedIDs: Set<String> = []
    private(set) var loudnessOffFeedIDs: Set<String> = []
    /// The podcast feeds the owner has marked as already ad-free (preparation leaves audio uncut).
    private(set) var adFreeFeedIDs: Set<String> = []
    /// The podcast feeds confirmed to send transcripts to the online ad labeller.
    private(set) var confirmedAdFeedIDs: Set<String> = []
    private(set) var showStartOffsets: [String: LibraryShowStartOffset] = [:]
    private(set) var showPlaybackSpeeds: [String: LibraryShowPlaybackSpeed] = [:]
    private(set) var showStartOffsetConflictFeedIDs: Set<String> = []
    private(set) var showPlaybackSpeedConflictFeedIDs: Set<String> = []
    private var showStartOffsetOwner: String?
    private var showStartOffsetsWritable = false
    private var showPlaybackSpeedsWritable = false
    var showStartOffsetResetRevisions: [String: Int64] = [:]
    var showPlaybackSpeedResetRevisions: [String: Int64] = [:]
    @ObservationIgnored var showStartOffsetEditTasks: [String: Task<LibraryShowStartOffset?, Never>] = [:]
    @ObservationIgnored var showPlaybackSpeedEditTasks: [String: Task<LibraryShowPlaybackSpeed?, Never>] = [:]
    /// Test seam: runs after a show-setting edit captured its fence and before it writes.
    @ObservationIgnored var beforeShowSettingWrite: (@MainActor () async -> Void)?
    @ObservationIgnored private var rules: [String: EpisodeMatchRules] = [:]
    @ObservationIgnored private var editors: [String: WiltedMacFeedRulesEditor] = [:]
    @ObservationIgnored private var writeChain: Task<Void, Never>?
    @ObservationIgnored private var activeReloadID: UUID?
    @ObservationIgnored private var mutationRevision: UInt64 = 0
    /// Each feed's latest policy, rules, and news edit. A failed save restores what is
    /// stored only while its edit is the latest: an edit queued behind it keeps
    /// its value on the board, and its own save decides.
    @ObservationIgnored private var policyEdits: [String: UInt64] = [:]
    @ObservationIgnored private var ruleEdits: [String: UInt64] = [:]
    @ObservationIgnored private var newsEdits: [String: UInt64] = [:]
    /// The reload a control command's change started; tests await it.
    @ObservationIgnored var controlReloadTask: Task<Void, Never>?
    @ObservationIgnored let observesControlChanges: Bool
    @ObservationIgnored var isObservingControlChanges = false
    @ObservationIgnored var reloadReadHookForTesting: (@MainActor () async -> Void)?
    @ObservationIgnored var afterFeedPolicyReadHookForTesting: (@MainActor (String) async throws -> Void)?
    @ObservationIgnored var beforeFeedPolicySaveHookForTesting: (@MainActor (String) async throws -> Void)?
    @ObservationIgnored var beforeRulesSaveHookForTesting: (@MainActor (String) async throws -> Void)?
    @ObservationIgnored var beforeNewsSaveHookForTesting: (@MainActor (String) async throws -> Void)?

    enum LoadState: Equatable {
        case idle, loading, loaded, failed(String)
    }

    var isLoading: Bool {
        if case .loading = loadState { return true }
        return false
    }

    var canRetry: Bool {
        guard !isLoading else { return false }
        if model.store != nil { return true }
        if case let .failed(failure) = model.startupState { return failure.canRetry }
        return true
    }

    /// `hasProviderKey` is for tests; the app reads the presence Settings already holds.
    /// A board the control socket makes for one command passes `observesControlChanges: false`.
    init(
        model: WiltedMacModel, hasProviderKey: (@MainActor () -> Bool)? = nil,
        observesControlChanges: Bool = true
    ) {
        self.model = model
        self.observesControlChanges = observesControlChanges
        self.hasProviderKey = hasProviderKey ?? { [weak model] in model?.adFinding.hasKey ?? false }
        refreshAdPreferences()
    }

    /// Refreshes the page and Settings summary after consent changes in the global confirmation sheet.
    func refreshAdPreferences() {
        selfPromotionFeedIDs = Set(WiltedMacSelfPromotionPreference(preferences: model.preferences).feedIDs)
        loudnessFeedIDs = Set(WiltedMacLoudnessPreference(preferences: model.preferences).feedIDs)
        loudnessOffFeedIDs = Set(WiltedMacLoudnessPreference(preferences: model.preferences).offFeedIDs)
        adFreeFeedIDs = Set(WiltedMacAdFreeFeedPreference(preferences: model.preferences).feedIDs)
        confirmedAdFeedIDs = Set(AdLabellerPreferences(preferences: model.preferences).confirmedFeedIDs)
    }

    var loadFailureMessage: String? {
        guard case let .failed(message) = loadState else { return nil }
        return message
    }

    func isLoaded(_ feedID: String) -> Bool { policies[feedID] != nil }

    func policy(for feedID: String) -> FeedAutomationPolicy { policies[feedID] ?? FeedAutomationPolicy() }

    func startOffsetSeconds(for feedID: String) -> Double { showStartOffsets[feedID]?.seconds ?? 0 }

    func isStartOffsetCustomized(_ feedID: String) -> Bool { startOffsetSeconds(for: feedID) > 0 }

    func showPlaybackSpeed(for feedID: String) -> Double? { showPlaybackSpeeds[feedID]?.speed }

    func globalPlaybackSpeed() -> Double {
        guard model.preferences.object(forKey: WiltedMacModel.playbackRatePreferenceKey) != nil else {
            return WiltedMacModel.initialPlaybackRate
        }
        return PlaybackSpeeds.nearest(
            model.preferences.double(forKey: WiltedMacModel.playbackRatePreferenceKey),
            fallback: WiltedMacModel.initialPlaybackRate)
    }

    func isShowPlaybackSpeedCustomized(_ feedID: String) -> Bool { showPlaybackSpeed(for: feedID) != nil }

    func canEditShowPlaybackSpeed(_ feedID: String) -> Bool {
        isLoaded(feedID) && !isArticleFeed(feedID) && showPlaybackSpeedsWritable
    }

    @discardableResult
    func setShowPlaybackSpeed(_ speed: Double?, for feedID: String) async -> LibraryShowPlaybackSpeed? {
        guard showPlaybackSpeedsWritable, let owner = showStartOffsetOwner, let store = model.store,
              let id = try? ItemID(rawValue: feedID), !isArticleFeed(feedID),
              speed.map(PlaybackSpeeds.contains) ?? true else { return nil }
        let current = showPlaybackSpeeds[feedID]
            ?? (try? LibraryShowPlaybackSpeed(feedID: id, speed: nil, revision: 0))
        guard let current else { return nil }
        if current.speed == speed { return current }
        let result: WiltedMacShowPlaybackSpeedApplyResult
        do {
            let fence = try await model.showSettingFence(owner: owner)
            await beforeShowSettingWrite?()
            result = try await WiltedMacShowPlaybackSpeedStore(store: store).apply(
                commandID: UUID().uuidString, owner: owner, feedID: id,
                speed: speed, basedOnRevision: current.revision, fence: fence)
        } catch {
            Self.log.error("show playback speed save failed: \(LogSafeError.describe(error), privacy: .public)")
            return nil
        }
        switch result {
        case let .applied(updated):
            showPlaybackSpeeds[feedID] = updated
            showPlaybackSpeedConflictFeedIDs.remove(feedID)
            model.librarySyncController?.requestPublish()
            return updated
        case let .conflict(authoritative):
            showPlaybackSpeeds[feedID] = authoritative
            showPlaybackSpeedConflictFeedIDs.insert(feedID)
            return nil
        }
    }

    func scheduleShowPlaybackSpeedEdit(_ speed: Double?, for feedID: String, reset: Bool = false) {
        if reset { showPlaybackSpeedResetRevisions[feedID] = nil }
        showPlaybackSpeedEditTasks[feedID] = Task { @MainActor in
            let updated = await self.setShowPlaybackSpeed(speed, for: feedID)
            if reset, let updated { self.showPlaybackSpeedResetRevisions[feedID] = updated.revision }
            return updated
        }
    }

    func canEditStartOffset(_ feedID: String) -> Bool {
        isLoaded(feedID) && !isArticleFeed(feedID) && showStartOffsetsWritable
    }

    /// A settings edit changes only the stored policy; it never seeks a loaded episode.
    @discardableResult
    func setStartOffsetSeconds(_ seconds: Double, for feedID: String) async -> LibraryShowStartOffset? {
        guard showStartOffsetsWritable, let owner = showStartOffsetOwner, let store = model.store,
              let id = try? ItemID(rawValue: feedID),
              seconds.isFinite, (0...LibraryShowStartOffset.maximumSeconds).contains(seconds) else { return nil }
        let current = showStartOffsets[feedID] ?? (try? LibraryShowStartOffset(feedID: id, seconds: 0, revision: 0))
        guard let current else { return nil }
        let result: WiltedMacShowStartOffsetApplyResult
        do {
            let fence = try await model.showSettingFence(owner: owner)
            await beforeShowSettingWrite?()
            result = try await WiltedMacShowStartOffsetStore(store: store).apply(
                commandID: UUID().uuidString, owner: owner, feedID: id,
                seconds: seconds, basedOnRevision: current.revision, fence: fence)
        } catch {
            Self.log.error("show start offset save failed: \(LogSafeError.describe(error), privacy: .public)")
            return nil
        }
        switch result {
        case let .applied(updated):
            showStartOffsets[feedID] = updated
            showStartOffsetConflictFeedIDs.remove(feedID)
            model.librarySyncController?.requestPublish()
            return updated
        case let .conflict(authoritative):
            showStartOffsets[feedID] = authoritative
            showStartOffsetConflictFeedIDs.insert(feedID)
            return nil
        }
    }

    func clearStartOffsetConflict(_ feedID: String) { showStartOffsetConflictFeedIDs.remove(feedID) }

    func scheduleStartOffsetEdit(_ seconds: Double, for feedID: String, reset: Bool = false) {
        if reset { showStartOffsetResetRevisions[feedID] = nil }
        let task = Task { @MainActor in
            let updated = await self.setStartOffsetSeconds(seconds, for: feedID)
            if reset, let updated { self.showStartOffsetResetRevisions[feedID] = updated.revision }
            return updated
        }
        showStartOffsetEditTasks[feedID] = task
    }

    /// Reads every subscription's policy and match rules from the store.
    /// Each feed becomes editable only once its whole read succeeds, and is
    /// published then rather than after every later feed. A failed or
    /// unavailable read remains visible so no default can look like saved capacity.
    func reload() async {
        let reloadID = UUID()
        activeReloadID = reloadID
        startObservingControlChanges()
        loadState = .loading
        refreshAdPreferences()
        await settle()
        do {
            guard isActiveReload(reloadID) else { return }
            let store = try await availableStore()
            await settle()
            let binding = try await store.libraryAccountBinding()
            let offsetOwner = binding?.ownerToken ?? (binding == nil ? "local-library" : nil)
            if let offsetOwner {
                showStartOffsets = try await WiltedMacShowStartOffsetStore(store: store).offsets(owner: offsetOwner)
                showPlaybackSpeeds = try await WiltedMacShowPlaybackSpeedStore(store: store).speeds(owner: offsetOwner)
                showStartOffsetOwner = offsetOwner
                showStartOffsetsWritable = binding == nil
                    || (binding?.state == .bound && (model.libraryAccountStatus?.allowsSync ?? false))
                showPlaybackSpeedsWritable = showStartOffsetsWritable
            } else {
                showStartOffsets = [:]
                showPlaybackSpeeds = [:]
                showStartOffsetOwner = nil
                showStartOffsetsWritable = false
                showPlaybackSpeedsWritable = false
            }
            showStartOffsetConflictFeedIDs = []
            showPlaybackSpeedConflictFeedIDs = []
            let readRevision = mutationRevision
            let readNewsRevision = model.newsWriteRevision
            await reloadReadHookForTesting?()
            guard isActiveReload(reloadID) else { return }
            let articleFeeds: [ArticleFeed]
            do {
                articleFeeds = try await store.articleFeeds()
            } catch let error as CancellationError {
                throw error
            } catch {
                if Task.isCancelled { throw CancellationError() }
                Self.log.error("feed settings read failed: \(LogSafeError.describe(error), privacy: .public)")
                throw LoadError.articleRead
            }
            var news: Set<String> = []
            for feed in articleFeeds {
                guard isActiveReload(reloadID) else { return }
                do {
                    if try await store.isNews(feedID: feed.itemID) { news.insert(feed.itemID.rawValue) }
                } catch let error as CancellationError {
                    throw error
                } catch {
                    if Task.isCancelled { throw CancellationError() }
                    Self.log.error("feed settings read failed: \(LogSafeError.describe(error), privacy: .public)")
                    throw LoadError.articleRead
                }
            }
            let loadedArticleFeedIDs = Set(articleFeeds.map(\.itemID.rawValue))
            var publishedFeed = false
            for subscription in model.subscriptions {
                guard isActiveReload(reloadID) else { return }
                let feedID: ItemID
                do {
                    feedID = try ItemID(rawValue: subscription.id)
                } catch {
                    throw LoadError.invalidFeedIdentifier(subscription.title)
                }
                let policy: FeedAutomationPolicy
                let feedRules: EpisodeMatchRules
                do {
                    policy = try await store.feedAutomationPolicy(for: feedID)
                    try await afterFeedPolicyReadHookForTesting?(subscription.id)
                    feedRules = try await store.episodeMatchRules(for: feedID)
                } catch let error as CancellationError {
                    throw error
                } catch {
                    if Task.isCancelled { throw CancellationError() }
                    Self.log.error("feed settings read failed: \(LogSafeError.describe(error), privacy: .public)")
                    throw LoadError.feedRead(subscription.title)
                }
                guard isActiveReload(reloadID) else { return }
                guard mutationRevision == readRevision,
                      model.newsWriteRevision == readNewsRevision else {
                    // A write landed during this read. Its optimistic value and durable write win;
                    // start a fresh read after the write settles instead of publishing stale data.
                    await reload()
                    return
                }
                // Article and news state were read completely above, so this
                // feed's controls now have every value they show.
                policies[subscription.id] = policy
                rules[subscription.id] = feedRules
                articleFeedIDs = loadedArticleFeedIDs
                newsFeedIDs = news
                publishedFeed = true
            }
            await settle()
            guard isActiveReload(reloadID) else { return }
            guard mutationRevision == readRevision,
                  model.newsWriteRevision == readNewsRevision else {
                await reload()
                return
            }
            if !publishedFeed {
                articleFeedIDs = loadedArticleFeedIDs
                newsFeedIDs = news
            }
            // The previous reload replaced the whole snapshot, so a removed
            // subscription must not leave its last policy behind.
            let currentFeedIDs = Set(model.subscriptions.map(\.id))
            policies = policies.filter { currentFeedIDs.contains($0.key) }
            rules = rules.filter { currentFeedIDs.contains($0.key) }
            loadState = .loaded
        } catch is CancellationError {
            guard activeReloadID == reloadID else { return }
            activeReloadID = nil
            loadState = .idle
        } catch {
            guard activeReloadID == reloadID else { return }
            if let failure = (error as? LoadError)?.errorDescription {
                loadState = .failed(failure)
            } else {
                Self.log.error("feed settings read failed: \(LogSafeError.describe(error), privacy: .public)")
                loadState = .failed("Could not load feed settings. Try again.")
            }
        }
    }

    private func isActiveReload(_ reloadID: UUID) -> Bool {
        guard activeReloadID == reloadID else { return false }
        guard !Task.isCancelled else {
            activeReloadID = nil
            loadState = .idle
            return false
        }
        return true
    }

    /// Retries store bootstrap when it failed, then reloads the board.
    func retryReload() async {
        if case .failed = model.startupState {
            model.retryStoreBootstrap()
            await model.waitForStoreBootstrap()
        }
        await reload()
    }

    private func availableStore() async throws -> LocalLibraryStore {
        if model.store == nil {
            switch model.startupState {
            case .loading:
                model.startStoreBootstrap()
                await model.waitForStoreBootstrap()
            case let .failed(failure):
                throw LoadError.startup(failure.message)
            case .ready:
                throw LoadError.storeUnavailable
            }
        }
        guard let store = model.store else {
            if case let .failed(failure) = model.startupState { throw LoadError.startup(failure.message) }
            throw LoadError.storeUnavailable
        }
        return store
    }

    private enum LoadError: LocalizedError {
        case storeUnavailable
        case startup(String)
        case invalidFeedIdentifier(String)
        case feedRead(String)
        case articleRead

        var errorDescription: String? {
            switch self {
            case .storeUnavailable:
                "The saved library is not open yet. Try again."
            case let .startup(message):
                "\(message) Try again when the library is ready."
            case let .invalidFeedIdentifier(title):
                "Could not load settings for \(title)."
            case let .feedRead(title):
                "Could not load settings for \(title). Try again."
            case .articleRead:
                "Could not load article feed settings. Try again."
            }
        }
    }

    // MARK: News flag

    func isArticleFeed(_ feedID: String) -> Bool { articleFeedIDs.contains(feedID) }

    func isNews(_ feedID: String) -> Bool { newsFeedIDs.contains(feedID) }

    /// Marks an article feed as news (or not). Returns false, changing nothing, for a feed that is
    /// not loaded or does not list articles.
    @discardableResult
    func setNews(_ value: Bool, for feedID: String) -> Bool {
        guard isLoaded(feedID), isArticleFeed(feedID) else { return false }
        mutationRevision &+= 1
        newsEdits[feedID, default: 0] &+= 1
        let edit = newsEdits[feedID, default: 0]
        if value { newsFeedIDs.insert(feedID) } else { newsFeedIDs.remove(feedID) }
        failedFeedIDs.remove(feedID)
        let previous = writeChain
        writeChain = Task { [weak self] in
            await previous?.value
            await self?.persist(isNews: value, feedID, edit: edit)
        }
        return true
    }

    private func persist(isNews value: Bool, _ feedID: String, edit: UInt64) async {
        guard let store = model.store, !model.isClosingTemporaryState,
              let id = try? ItemID(rawValue: feedID) else { return }
        do {
            try await beforeNewsSaveHookForTesting?(feedID)
            try await store.save(isNews: value, feedID: id)
        } catch {
            guard newsEdits[feedID] == edit else { return }
            failedFeedIDs.insert(feedID)
            let stored = try? await store.isNews(feedID: id)
            if newsEdits[feedID] == edit {
                if stored == true { newsFeedIDs.insert(feedID) } else { newsFeedIDs.remove(feedID) }
            }
        }
        guard newsEdits[feedID] == edit else { return }
        await model.bulletinHub.refreshNewsSourceReadiness()
    }

    // MARK: Own promotion

    func removesSelfPromotion(_ feedID: String) -> Bool { selfPromotionFeedIDs.contains(feedID) }

    func loudnessOverride(_ feedID: String) -> WiltedMacLoudnessOverride {
        WiltedMacLoudnessPreference(preferences: model.preferences).override(feedID: feedID)
    }

    func evensOutLoudness(_ feedID: String) -> Bool {
        WiltedMacLoudnessPreference(preferences: model.preferences).isEnabled(
            feedID: feedID, globalDefault: model.automationSettings.levelVoices)
    }

    @discardableResult
    func setLoudnessOverride(_ value: WiltedMacLoudnessOverride, for feedID: String) -> Bool {
        guard isLoaded(feedID), !isArticleFeed(feedID) else { return false }
        WiltedMacLoudnessPreference(preferences: model.preferences).set(feedID: feedID, override: value)
        loudnessFeedIDs = Set(WiltedMacLoudnessPreference(preferences: model.preferences).feedIDs)
        loudnessOffFeedIDs = Set(WiltedMacLoudnessPreference(preferences: model.preferences).offFeedIDs)
        model.loudnessFeedsDidChange()
        return true
    }

    /// Saves whether preparation also removes this podcast feed's own promotion, in the
    /// Mac's preferences. Returns false, changing nothing, for a feed that is not loaded or
    /// lists articles.
    @discardableResult
    func setRemoveSelfPromotion(_ value: Bool, for feedID: String) -> Bool {
        guard isLoaded(feedID), !isArticleFeed(feedID) else { return false }
        WiltedMacSelfPromotionPreference(preferences: model.preferences).set(feedID: feedID, enabled: value)
        if value { selfPromotionFeedIDs.insert(feedID) } else { selfPromotionFeedIDs.remove(feedID) }
        model.selfPromotionFeedsDidChange()
        return true
    }

    // MARK: Ad-free show

    func isAdFree(_ feedID: String) -> Bool { adFreeFeedIDs.contains(feedID) }

    /// Saves whether this podcast feed is already ad-free, so preparation leaves its audio
    /// uncut, in the Mac's preferences. Returns false, changing nothing, for a feed that is
    /// not loaded or lists articles.
    @discardableResult
    func setAdFree(_ value: Bool, for feedID: String) -> Bool {
        guard isLoaded(feedID), !isArticleFeed(feedID) else { return false }
        WiltedMacAdFreeFeedPreference(preferences: model.preferences).set(feedID: feedID, adFree: value)
        if value { adFreeFeedIDs.insert(feedID) } else { adFreeFeedIDs.remove(feedID) }
        model.adFreeFeedsDidChange()
        return true
    }

    /// The exact cut episodes offered for confirmation on this feed.
    func restorableCutEpisodeIDs(_ feedID: String) -> [String] {
        model.episodesToRestore(feedID: feedID).map(\.id)
    }

    /// Starts a restore only while the offered set still matches the person's confirmation.
    func restoreCuts(for feedID: String, candidateIDs: [String]) -> Bool {
        guard isLoaded(feedID) else { return false }
        return model.restoreCutEpisodes(feedID: feedID, candidateIDs: candidateIDs)
    }

    // MARK: Ad finding switch

    func sendsForAdFinding(_ feedID: String) -> Bool { confirmedAdFeedIDs.contains(feedID) }

    /// Saves whether this podcast feed is confirmed for online ad finding,
    /// in the owner's ad labeller preferences. Returns false, changing nothing,
    /// for a feed that is not loaded or lists articles.
    @discardableResult
    func setSendForAdFinding(_ value: Bool, for feedID: String) -> Bool {
        guard isLoaded(feedID), !isArticleFeed(feedID) else { return false }
        let labeller = AdLabellerPreferences(preferences: model.preferences)
        // Off is the owner's own choice, so it is remembered: no confirm sheet offers it as sent.
        if value { labeller.setConfirmed(feedID: feedID, true) } else { labeller.keepBack(feedID: feedID) }
        if value { confirmedAdFeedIDs.insert(feedID) } else { confirmedAdFeedIDs.remove(feedID) }
        return true
    }

    /// Return to the default without changing an existing refusal or writing a new one.
    func resetAdFinding(for feedID: String) {
        guard isLoaded(feedID), !isArticleFeed(feedID) else { return }
        let preferences = AdLabellerPreferences(preferences: model.preferences)
        if preferences.isConfirmed(feedID: feedID) {
            preferences.setConfirmed(feedID: feedID, false)
        }
        confirmedAdFeedIDs.remove(feedID)
    }

    /// Fills the board without a store, so a preview or snapshot can render a given state.
    func loadForPreview(feedID: String, policy: FeedAutomationPolicy = FeedAutomationPolicy(),
                        isArticleFeed: Bool, isNews: Bool) {
        policies[feedID] = policy
        loadState = .loaded
        if isArticleFeed { articleFeedIDs.insert(feedID) }
        if isNews { newsFeedIDs.insert(feedID) }
    }

    // MARK: Match rules

    /// The feed's saved rules, in order.
    func rules(for feedID: String) -> EpisodeMatchRules { rules[feedID] ?? EpisodeMatchRules() }

    /// The feed's rules editor, kept so a draft survives closing Show settings.
    func rulesEditor(for feedID: String) -> WiltedMacFeedRulesEditor {
        if let editor = editors[feedID] { return editor }
        let editor = WiltedMacFeedRulesEditor(board: self, feedID: feedID)
        editors[feedID] = editor
        return editor
    }

    /// Saves a feed's whole ordered rule set. Returns false, changing nothing,
    /// when the feed is not loaded or a pattern is invalid.
    @discardableResult
    func replaceRules(_ next: EpisodeMatchRules, for feedID: String) -> Bool {
        guard isLoaded(feedID), (try? next.validate()) != nil else { return false }
        mutationRevision &+= 1
        ruleEdits[feedID, default: 0] &+= 1
        let edit = ruleEdits[feedID, default: 0]
        rules[feedID] = next
        failedFeedIDs.remove(feedID)
        let previous = writeChain
        writeChain = Task { [weak self] in
            await previous?.value
            await self?.persist(rules: next, feedID, edit: edit)
        }
        return true
    }

    private func persist(rules next: EpisodeMatchRules, _ feedID: String, edit: UInt64) async {
        guard let store = model.store, !model.isClosingTemporaryState,
              let id = try? ItemID(rawValue: feedID) else { return }
        do {
            try await beforeRulesSaveHookForTesting?(feedID)
            try await store.replaceEpisodeMatchRules(next, for: id)
        } catch {
            // A later edit holds the whole rule set and saves it next.
            guard ruleEdits[feedID] == edit else { return }
            failedFeedIDs.insert(feedID)
            let stored = try? await store.episodeMatchRules(for: id)
            if let stored, ruleEdits[feedID] == edit { rules[feedID] = stored }
        }
    }

    /// Waits for every accepted choice to reach the store.
    func settle() async {
        while let pending = writeChain {
            await pending.value
            if writeChain == pending { writeChain = nil }
        }
    }

    /// Applies one or more choices to a feed. Returns false, changing nothing,
    /// when the feed is not loaded or a kept limit is below one.
    @discardableResult
    func update(
        _ feedID: String,
        autoKeep: FeedAutomationOverride? = nil,
        autoDownload: FeedAutomationOverride? = nil,
        autoPrepare: FeedAutomationOverride? = nil,
        keptLimit: FeedKeptLimitOverride? = nil
    ) -> Bool {
        guard let current = policies[feedID] else { return false }
        if case let .explicit(count)? = keptLimit, count < 1 { return false }
        let next = FeedAutomationPolicy(
            autoKeep: autoKeep ?? current.autoKeep, autoDownload: autoDownload ?? current.autoDownload,
            autoPrepare: autoPrepare ?? current.autoPrepare, keptLimit: keptLimit ?? current.keptLimit
        )
        guard next != current else { return true }
        mutationRevision &+= 1
        policyEdits[feedID, default: 0] &+= 1
        let edit = policyEdits[feedID, default: 0]
        policies[feedID] = next
        failedFeedIDs.remove(feedID)
        // Only a change to what may be kept can open or close places.
        let changesCapacity = next.autoKeep != current.autoKeep || next.keptLimit != current.keptLimit
        let previous = writeChain
        writeChain = Task { [weak self] in
            await previous?.value
            await self?.persist(feedID, edit: edit, from: current, to: next, releasing: changesCapacity)
        }
        return true
    }

    private func persist(
        _ feedID: String, edit: UInt64, from prior: FeedAutomationPolicy, to policy: FeedAutomationPolicy,
        releasing: Bool
    ) async {
        guard let store = model.store, !model.isClosingTemporaryState,
              let id = try? ItemID(rawValue: feedID) else { return }
        // What this save changes is measured from the last saved policy, not the
        // optimistic value the edit saw: an earlier queued save may have failed.
        // Writes are serialized, so this read is the last saved state.
        let saved = (try? await store.feedAutomationPolicy(for: id)) ?? prior
        do {
            try await beforeFeedPolicySaveHookForTesting?(feedID)
            try await store.save(feedAutomationPolicy: policy, for: id)
        } catch {
            // A later edit was built on this value and saves it again, so the
            // board keeps showing it. Restoring here would revert the user's
            // choice, and their next edit would save the revert.
            guard policyEdits[feedID] == edit else { return }
            failedFeedIDs.insert(feedID)
            let stored = try? await store.feedAutomationPolicy(for: id)
            if let stored, policyEdits[feedID] == edit { policies[feedID] = stored }
            return
        }
        // A raised limit, or Auto keep switched on, fills open places now,
        // through the same admission a refresh uses. Nothing is ever removed.
        if releasing { await model.releaseWaitingEpisodes(feedIDs: [feedID]) }
        // Auto download or Auto prepare switched on acts on the episodes the
        // feed already keeps, after any release so newly kept ones are not
        // started twice. Switching either off leaves issued work alone.
        model.startKeptEpisodeWork(feedID: feedID, from: saved, to: policy)
    }

}

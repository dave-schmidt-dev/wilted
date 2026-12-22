import Foundation
import os

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedProducer
#endif

/// Executes local control-socket feed commands serially on the main actor through `WiltedMacModel`.
@MainActor
final class WiltedMacControlCommands {
    private static let log = Logger(subsystem: "com.zerodelta.wilted.mac", category: "Control")

    let model: WiltedMacModel
    private var tail: Task<Void, Never>?

    /// Test seams for deterministic failure/race coverage (`replace`, settings commands). Nil in production.
    var configureBoardForTesting: (@MainActor (WiltedMacFeedPolicyBoard) -> Void)?
    var managedAssetsForTesting: WiltedManagedAssets?
    var beforeReplaceDestinationConfirmForTesting: (@MainActor () async throws -> Void)?
    var beforeReplaceFinalUnfollowForTesting: (@MainActor () async throws -> Void)?

    /// How long `play` and `pause` wait for playback to reach the requested state.
    var playbackWaitTimeout: TimeInterval = 5

    init(model: WiltedMacModel) {
        self.model = model
    }

    func execute(_ request: WiltedMacControlRequest) async -> WiltedMacControlResponse {
        let previous = tail
        var result: WiltedMacControlResponse?
        // Unstructured task ensures client disconnects cannot cancel a started command.
        let current = Task { @MainActor in
            await previous?.value
            let response = await self.run(request)
            let code = response.ok ? "ok" : (response.code?.rawValue ?? "failed")
            Self.log.info(
                "control command=\(request.command.rawValue, privacy: .public) code=\(code, privacy: .public)"
            )
            result = response
        }
        tail = current
        await current.value
        if tail == current { tail = nil }
        return result ?? .error(.failed, "Command did not complete.")
    }

    private func run(_ request: WiltedMacControlRequest) async -> WiltedMacControlResponse {
#if canImport(WiltedProducer)
        guard case .ready = model.startupState,
              let store = model.store,
              !model.isClosingTemporaryState else {
            return .error(.unavailable, "Library is not loaded yet.")
        }

        switch request {
        case .list:
            return await runList(store: store)
        case let .follow(url, headlinesOnly):
            return await runFollow(url: url, headlinesOnly: headlinesOnly, store: store)
        case let .unfollow(feed, confirm):
            return await runUnfollow(feed: feed, confirm: confirm, store: store)
        case let .rename(feed, name):
            return await runRename(feed: feed, name: name, store: store)
        case let .headlines(feed, on):
            return await runHeadlines(feed: feed, on: on)
        case let .replace(feed, newURL, confirm):
            return await runReplace(feed: feed, newURL: newURL, confirm: confirm, store: store)
        case .refresh:
            return await runRefresh()
        case .status, .episodes, .download, .prepare, .prepareAgain, .cancel, .remove,
             .play, .pause, .rewind, .forward, .next, .previous, .seek:
            return await runEpisodeOrPlayback(request, store: store)
        case .show, .showSet, .settings, .set:
            return await runSettingsCommand(request)
        }
#else
        return .error(.unavailable, "Library is not available.")
#endif
    }

#if canImport(WiltedProducer)
    private func runList(store: LocalLibraryStore) async -> WiltedMacControlResponse {
        let articleFeeds: [ArticleFeed]
        do {
            articleFeeds = try await store.articleFeeds()
        } catch {
            return .error(.failed, "Could not read feeds.")
        }
        let articleFeedIDs = Set(articleFeeds.map(\.itemID.rawValue))
        var newsIDs: Set<String> = []
        for feed in articleFeeds {
            do {
                if try await store.isNews(feedID: feed.itemID) {
                    newsIDs.insert(feed.itemID.rawValue)
                }
            } catch {
                return .error(.failed, "Could not read feed settings.")
            }
        }
        let rows = model.subscriptions.map { subscription in
            let isArticle = articleFeedIDs.contains(subscription.id)
            return WiltedMacControlFeedRow(
                id: subscription.id,
                title: subscription.title,
                url: subscription.feedURL.absoluteString,
                kind: isArticle ? .article : .podcast,
                headlinesOnly: isArticle && newsIDs.contains(subscription.id),
                shown: subscription.enabled,
                episodes: subscription.episodeCount
            )
        }
        return .ok(rows.count == 1 ? "1 feed." : "\(rows.count) feeds.", feeds: rows)
    }

    private func runFollow(
        url: URL,
        headlinesOnly: Bool,
        store: LocalLibraryStore
    ) async -> WiltedMacControlResponse {
        guard let canonicalURL = try? ItemID.canonicalURL(url) else {
            return .error(.badRequest, "Enter a complete HTTPS feed URL.")
        }
        guard model.podcastRefreshTask == nil else {
            return .error(.busy, "A feed refresh or subscription is already running.")
        }

        if headlinesOnly {
            guard let feedID = try? ItemID.articleFeed(canonicalFeedURL: canonicalURL) else {
                return .error(.badRequest, "Enter a complete HTTPS feed URL.")
            }
            let alreadyFollowed = await isSavedHeadlineFeed(feedID, store: store)
            guard await model.subscribeToHeadlineFeed(canonicalURL) else {
                if !alreadyFollowed, await isSavedHeadlineFeed(feedID, store: store) {
                    return .error(.failed, "The feed was saved, but following it was interrupted. List feeds to check.")
                }
                return .error(.failed, model.podcastFeedDraftStatus ?? "Could not follow headline feed.")
            }
            do {
                guard (try await store.articleFeed(for: feedID)) != nil,
                      (try await store.subscription(for: feedID)) != nil,
                      try await store.isNews(feedID: feedID),
                      model.subscriptions.contains(where: { $0.id == feedID.rawValue }) else {
                    return .error(.failed, "Could not confirm followed headline feed.")
                }
            } catch {
                return .error(.failed, "Could not confirm followed headline feed.")
            }
            model.newsFeedIDs.insert(feedID.rawValue)
            model.newsWriteRevision &+= 1
            let title = model.subscriptions.first(where: { $0.id == feedID.rawValue })?.title ?? "Feed"
            return .ok("\(alreadyFollowed ? "Already following" : "Followed") \(title) (headlines only).")
        }

        var refreshedResult: WiltedMacModel.PodcastRefreshResult?
        let started = model.startPodcastSubscriptionIntake(canonicalURL) { result in
            refreshedResult = result
        }
        guard started, let refresh = model.podcastRefreshTask else {
            return .error(
                model.podcastRefreshTask != nil ? .busy : .failed,
                model.podcastFeedDraftStatus ?? "Could not start following feed."
            )
        }
        await refresh.value
        guard let result = refreshedResult else {
            return .error(.failed, model.podcastFeedDraftStatus ?? "Could not follow feed.")
        }
        let feedID: ItemID
        let isArticle: Bool
        do {
            let articleID = try ItemID.articleFeed(canonicalFeedURL: canonicalURL)
            if result.articleFeedIDs.contains(articleID) {
                feedID = articleID
                isArticle = true
            } else {
                feedID = try ItemID.derivePodcastFeed(from: canonicalURL)
                isArticle = false
            }
            let hasFeed: Bool
            if isArticle {
                hasFeed = (try await store.articleFeed(for: feedID)) != nil
            } else {
                hasFeed = (try await store.podcastFeed(for: feedID)) != nil
            }
            guard hasFeed,
                  (try await store.subscription(for: feedID)) != nil,
                  model.subscriptions.contains(where: { $0.id == feedID.rawValue }) else {
                return .error(.failed, "Could not confirm followed feed.")
            }
        } catch {
            return .error(.failed, "Could not confirm followed feed.")
        }
        let title = model.subscriptions.first(where: { $0.id == feedID.rawValue })?.title
            ?? result.successfulFeedTitles.first ?? "Feed"
        if result.duplicateSubscription != nil {
            return .ok("Already following \(title).")
        }
        return .ok("Followed \(title).")
    }

    /// An interrupted follow can save the feed and still report failure, so failures are checked against the store.
    private func isSavedHeadlineFeed(_ feedID: ItemID, store: LocalLibraryStore) async -> Bool {
        guard (try? await store.subscription(for: feedID)) != nil else { return false }
        return (try? await store.isNews(feedID: feedID)) == true
    }

    private func runUnfollow(
        feed: String,
        confirm: Bool,
        store: LocalLibraryStore
    ) async -> WiltedMacControlResponse {
        guard let subscription = resolveFeed(feed) else {
            return .error(.notFound, "Feed not found.")
        }
        guard confirm else {
            let count = subscription.episodeCount
            let noun = count == 1 ? "episode" : "episodes"
            return .error(.needsConfirm, "Confirm unfollowing \(subscription.title) (\(count) \(noun)).")
        }
        guard model.pendingFeedWrites[subscription.id] == nil else {
            return .error(.busy, "\(subscription.title) has a save in progress.")
        }
        guard !model.isClosingTemporaryState else {
            return .error(.unavailable, "Library is closing.")
        }
        if await runTrackedUnsubscribe(subscription) != nil {
            return .error(.failed, "Could not unfollow \(subscription.title).")
        }

        do {
            let feedID = try ItemID(rawValue: subscription.id)
            guard (try await store.subscription(for: feedID)) == nil,
                  !model.subscriptions.contains(where: { $0.id == subscription.id }) else {
                return .error(.failed, "Could not confirm unfollowing \(subscription.title).")
            }
        } catch {
            return .error(.failed, "Could not confirm unfollowing \(subscription.title).")
        }
        return .ok("Unfollowed \(subscription.title).")
    }

    private func runRename(
        feed: String,
        name: String,
        store: LocalLibraryStore
    ) async -> WiltedMacControlResponse {
        guard let subscription = resolveFeed(feed) else {
            return .error(.notFound, "Feed not found.")
        }
        guard model.pendingFeedWrites[subscription.id] == nil else {
            return .error(.busy, "\(subscription.title) has a save in progress.")
        }
        do {
            try await model.renameSubscription(subscription, to: name)
        } catch {
            return .error(.failed, "Could not rename \(subscription.title).")
        }

        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let expectedDisplayName: String? = trimmed.isEmpty ? nil : trimmed
        do {
            let feedID = try ItemID(rawValue: subscription.id)
            guard let saved = try await store.subscription(for: feedID),
                  saved.displayName == expectedDisplayName else {
                return .error(.failed, "Could not confirm rename for \(subscription.title).")
            }
        } catch {
            return .error(.failed, "Could not confirm rename for \(subscription.title).")
        }

        let updatedTitle = model.subscriptions.first(where: { $0.id == subscription.id })?.title
            ?? expectedDisplayName ?? subscription.publisherTitle ?? subscription.title
        if expectedDisplayName == nil {
            return .ok("Restored feed name to \(updatedTitle).")
        }
        return .ok("Renamed feed to \(updatedTitle).")
    }

    private func runHeadlines(feed: String, on: Bool) async -> WiltedMacControlResponse {
        guard let subscription = resolveFeed(feed) else {
            return .error(.notFound, "Feed not found.")
        }
        do {
            try await model.saveHeadlinesOnly(on, feedID: subscription.id)
        } catch WiltedMacHeadlinesOnlyError.notArticleFeed {
            return .error(
                .badRequest,
                "\(subscription.title) is a podcast feed. Headlines only applies to article feeds."
            )
        } catch WiltedMacHeadlinesOnlyError.unavailable {
            return .error(.unavailable, "Library is not loaded yet.")
        } catch {
            return .error(.failed, "Could not update Headlines only for \(subscription.title).")
        }
        guard model.newsFeedIDs.contains(subscription.id) == on else {
            return .error(.failed, "Could not confirm Headlines only for \(subscription.title).")
        }
        return .ok("Headlines only turned \(on ? "on" : "off") for \(subscription.title).")
    }

    private func runReplace(
        feed: String,
        newURL: URL,
        confirm: Bool,
        store: LocalLibraryStore
    ) async -> WiltedMacControlResponse {
        guard let canonicalNewURL = try? ItemID.canonicalURL(newURL),
              let destinationArticleID = try? ItemID.articleFeed(canonicalFeedURL: canonicalNewURL) else {
            return .error(.badRequest, "Enter a complete HTTPS destination feed URL.")
        }
        let destinationPodcastID = try? ItemID.derivePodcastFeed(from: canonicalNewURL)

        guard let oldSubscription = resolveFeed(feed) else {
            return .error(.notFound, "Feed not found.")
        }
        guard let oldFeedID = try? ItemID(rawValue: oldSubscription.id) else {
            return .error(.failed, "Invalid feed identifier.")
        }

        let oldArticleFeed: ArticleFeed?
        let oldIsNews: Bool
        do {
            oldArticleFeed = try await store.articleFeed(for: oldFeedID)
            oldIsNews = try await store.isNews(feedID: oldFeedID)
        } catch {
            return .error(.failed, "Could not inspect \(oldSubscription.title).")
        }
        guard oldArticleFeed != nil else {
            return .error(
                .badRequest,
                "\(oldSubscription.title) is a podcast feed. Replace only supports Headlines only article feeds."
            )
        }
        guard oldIsNews else {
            return .error(
                .badRequest,
                "\(oldSubscription.title) is not Headlines only. Replace only supports Headlines only article feeds."
            )
        }
        guard destinationArticleID != oldFeedID else {
            return .error(.badRequest, "Destination address points to the same feed.")
        }

        let destinationIDs = Set([destinationArticleID.rawValue, destinationPodcastID?.rawValue].compactMap { $0 })
        let alreadyInModel = model.subscriptions.contains { destinationIDs.contains($0.id) }
        let alreadyInStore: Bool
        do {
            let existingArticle = try await store.subscription(for: destinationArticleID)
            let existingPodcast: PodcastSubscription?
            if let destinationPodcastID {
                existingPodcast = try await store.subscription(for: destinationPodcastID)
            } else {
                existingPodcast = nil
            }
            alreadyInStore = existingArticle != nil || existingPodcast != nil
        } catch {
            return .error(.failed, "Could not check destination feed.")
        }
        guard !alreadyInModel && !alreadyInStore else {
            return .error(.badRequest, "Destination feed is already followed.")
        }

        guard confirm else {
            let count = oldSubscription.episodeCount
            let noun = count == 1 ? "episode" : "episodes"
            return .error(
                .needsConfirm,
                "Confirm replacing \(oldSubscription.title) (\(count) \(noun))."
            )
        }
        guard model.podcastRefreshTask == nil else {
            return .error(.busy, "A feed refresh or subscription is already running.")
        }
        guard model.pendingFeedWrites[oldSubscription.id] == nil else {
            return .error(.busy, "\(oldSubscription.title) has a save in progress.")
        }

        let customDisplayName = oldSubscription.displayName
        let followed = await model.subscribeToHeadlineFeed(canonicalNewURL)
        guard followed else {
            if await isSavedHeadlineFeed(destinationArticleID, store: store) {
                return .error(.failed, "The new feed was saved, but following it was interrupted. Both feeds were kept.")
            }
            return .error(.failed, "Could not follow the new feed. \(oldSubscription.title) was left unchanged.")
        }

        // Hold `.updating` on the destination synchronously before any suspension so a
        // concurrent removal cannot delete it before the old feed is unfollowed.
        let newID = destinationArticleID.rawValue
        guard let newSubscription = model.subscriptions.first(where: { $0.id == newID }),
              model.pendingFeedWrites[newID] == nil else {
            return .error(.failed, "Could not confirm the new feed. Both feeds were kept.")
        }
        model.pendingFeedWrites[newID] = .updating(enabled: newSubscription.enabled)
        // A board read already in flight must not publish the set from before this follow.
        model.newsWriteRevision &+= 1
        defer {
            model.pendingFeedWrites[newID] = nil
            if let queued = model.queuedFeedEnabled.removeValue(forKey: newID),
               let latest = model.subscriptions.first(where: { $0.id == newID }) {
                model.setSubscription(latest, enabled: queued)
            } else {
                model.feedEnabledProjections[newID] = nil
            }
        }

        do {
            try await beforeReplaceDestinationConfirmForTesting?()
            guard (try await store.articleFeed(for: destinationArticleID)) != nil,
                  (try await store.subscription(for: destinationArticleID)) != nil,
                  try await store.isNews(feedID: destinationArticleID) else {
                return .error(.failed, "Could not confirm the new feed. Both feeds were kept.")
            }
        } catch {
            return .error(.failed, "Could not confirm the new feed. Both feeds were kept.")
        }

        if let customDisplayName, !customDisplayName.isEmpty {
            do {
                try await model.renameSubscription(newSubscription, to: customDisplayName, preservingPendingWrite: true)
                guard let savedNew = try await store.subscription(for: destinationArticleID),
                      savedNew.displayName == customDisplayName else {
                    return .error(.failed, "Followed the new feed, but could not carry over its name. Both feeds were kept.")
                }
            } catch {
                return .error(.failed, "Followed the new feed, but could not carry over its name. Both feeds were kept.")
            }
        }

        let keepBothMessage = "Followed the new feed, but could not remove \(oldSubscription.title). Both feeds were kept."
        guard !model.isClosingTemporaryState,
              await runTrackedUnsubscribe(oldSubscription, beforeCommit: beforeReplaceFinalUnfollowForTesting) == nil else {
            return .error(.failed, keepBothMessage)
        }
        do {
            guard (try await store.subscription(for: oldFeedID)) == nil,
                  !model.subscriptions.contains(where: { $0.id == oldSubscription.id }) else {
                return .error(.failed, "Followed the new feed, but could not confirm removing \(oldSubscription.title). Both feeds were kept.")
            }
        } catch {
            return .error(.failed, "Followed the new feed, but could not confirm removing \(oldSubscription.title). Both feeds were kept.")
        }

        let finalTitle = model.subscriptions.first(where: { $0.id == newID })?.title ?? newSubscription.title
        return .ok("Replaced \(oldSubscription.title) with \(finalTitle) (headlines only).")
    }

    private func runRefresh() async -> WiltedMacControlResponse {
        let outcome = await withCheckedContinuation { continuation in
            model.refreshPodcastFeeds { outcome in
                continuation.resume(returning: outcome)
            }
        }
        switch outcome {
        case .busy:
            return .error(.busy, "A feed refresh or subscription is already running.")
        case .unavailable:
            return .error(.unavailable, "Library is not loaded yet.")
        case .cancelled:
            return .error(.failed, "Feed refresh cancelled.")
        case .failed:
            return .error(.failed, "Feeds could not be refreshed.")
        case let .finished(refreshed, failed, newEpisodes):
            let feedNoun = refreshed == 1 ? "feed" : "feeds"
            let episodeNoun = newEpisodes == 1 ? "episode" : "episodes"
            if failed > 0 {
                return .error(
                    .failed,
                    "Refreshed \(refreshed) \(feedNoun), \(failed) failed, \(newEpisodes) new \(episodeNoun)."
                )
            }
            return .ok("Refreshed \(refreshed) \(feedNoun), \(newEpisodes) new \(episodeNoun).")
        }
    }

    private func runTrackedUnsubscribe(
        _ subscription: WiltedMacSubscription,
        beforeCommit: (@MainActor () async throws -> Void)? = nil
    ) async -> Error? {
        await withCheckedContinuation { continuation in
            model.trackSubscriptionWrite { [weak model] in
                guard let model else {
                    continuation.resume(returning: WiltedMacRemovalUnavailable())
                    return
                }
                do {
                    try await beforeCommit?()
                    _ = try await model.commitUnsubscribe(subscription)
                    continuation.resume(returning: nil)
                } catch {
                    continuation.resume(returning: error)
                }
            }
        }
    }
#endif
}

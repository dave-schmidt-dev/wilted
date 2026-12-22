import Foundation

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedProducer
#endif

/// Why saving a feed's Headlines only flag was refused or could not be confirmed.
enum WiltedMacHeadlinesOnlyError: Error, Equatable {
    case unavailable
    case notArticleFeed
    case saveMismatch
}

extension WiltedMacModel {
#if canImport(WiltedProducer)
    /// Saves Headlines only for a followed article feed, reads back to confirm, updates
    /// in-memory state and revision in one synchronous step, then refreshes news readiness.
    func saveHeadlinesOnly(_ enabled: Bool, feedID: String) async throws {
        guard let store, !isClosingTemporaryState else {
            throw WiltedMacHeadlinesOnlyError.unavailable
        }
        let id: ItemID
        do {
            id = try ItemID(rawValue: feedID)
        } catch {
            throw WiltedMacHeadlinesOnlyError.notArticleFeed
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            trackSubscriptionWrite { [weak self] in
                guard let self else {
                    continuation.resume(throwing: WiltedMacHeadlinesOnlyError.unavailable)
                    return
                }
                do {
                    guard (try await store.articleFeed(for: id)) != nil,
                          (try await store.subscription(for: id)) != nil else {
                        throw WiltedMacHeadlinesOnlyError.notArticleFeed
                    }
                    try await self.subscriptionWriteHookForTesting?()
                    guard !self.isClosingTemporaryState, !Task.isCancelled else {
                        throw WiltedMacHeadlinesOnlyError.unavailable
                    }
                    try await store.save(isNews: enabled, feedID: id)
                    let confirmed = try await store.isNews(feedID: id)
                    guard confirmed == enabled else {
                        throw WiltedMacHeadlinesOnlyError.saveMismatch
                    }
                    // Keep the set and revision in lockstep before any suspension so an
                    // in-flight policy board reload sees the bump and starts a fresh read.
                    if enabled {
                        self.newsFeedIDs.insert(feedID)
                    } else {
                        self.newsFeedIDs.remove(feedID)
                    }
                    self.newsWriteRevision &+= 1
                    await self.bulletinHub.refreshNewsSourceReadiness()
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
#endif
}

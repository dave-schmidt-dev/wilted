import Foundation
import WiltedDomain
import WiltedLibrary
import WiltedProducer

extension WiltedMacModel {
    /// Persists the action before projecting the row away. Delivery and receipt
    /// refresh are retries over that durable outbox, never prerequisites to hide.
    @discardableResult
    func queueCloudListenerAction(_ episode: WiltedMacEpisode, kind: CloudListenerIntent.Kind) async -> Bool {
        guard !isClosingTemporaryState, isCloudLarderEpisode(episode.id),
              let store, let delivery = cloudDelivery,
              let scope = cloudAuthorityScope, scope == delivery.scope,
              let feedID = try? ItemID(rawValue: delivery.scope.feedID),
              let entryID = try? ItemID(rawValue: episode.id),
              let descriptor = cloudCatalogSnapshot?.entries.first(where: {
                  $0.entryID == entryID && $0.state == .ready && !$0.isTombstone
              })?.revision else { return false }
        do {
            let journal = try await store.preparationAuthorityJournalStore(for: feedID)
            guard let current = try journal.load(), current.phase == .activeCloud,
                  current.scope == scope else { return false }
            podcastOperationMessage = nil
            let intent = try CloudListenerIntent(
                scope: scope, entryID: entryID, revisionID: descriptor.revisionID, kind: kind,
                expectedEpoch: scope.epoch
            )
            _ = try await delivery.queueIntent(intent)
            guard cloudDelivery === delivery else { return true }
            if kind == .completed || kind == .removed { cloudHiddenEpisodeIDs.insert(episode.id) }
            cloudOperationMessage = kind == .completed
                ? "Saved as completed."
                : kind == .removed ? "Removed from Cloud Larder." : "Cloud Larder updated."
            do {
                _ = try await delivery.deliverPendingIntents()
                let receipts = try await delivery.refreshReceipts()
                guard cloudDelivery === delivery else { return true }
                cloudReceiptSnapshot = receipts
                let pending = try await delivery.pendingIntents()
                applyCloudVisibility(receipts: receipts.receipts, pending: pending)
            } catch {
                // The intent is already durable and remains hidden in the outbox.
                cloudOperationMessage = "Saved on this Mac. Wilted will send it when connected."
            }
            return true
        } catch {
            cloudOperationMessage = "Could not save this Cloud Larder action. Try again."
            return false
        }
    }

    func removeCloudLarderEpisode(_ episodeID: String) {
        guard let episode = cloudLarderRows[episodeID] else { return }
        trackSubscriptionWrite { [weak self] in
            _ = await self?.queueCloudListenerAction(episode, kind: .removed)
        }
    }

    func applyCloudVisibility(receipts: [CloudIntentReceipt], pending: [CloudListenerIntent]) {
        guard let snapshot = cloudCatalogSnapshot else {
            cloudHiddenEpisodeIDs.removeAll()
            return
        }
        cloudHiddenEpisodeIDs = Set(snapshot.hiddenEntryIDs(
            receipts: receipts, pending: pending
        ).map(\.rawValue))
    }
}

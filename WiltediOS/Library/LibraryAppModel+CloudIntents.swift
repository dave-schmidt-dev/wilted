import Foundation
import WiltedDomain
import WiltedLibrary

extension LibraryAppModel {
    var completionRestoreTarget: ItemID? {
        let cloudOnly = undoableCompletion.map { entryID in
            cloudCatalogIsCurrent && cloudState.managedItem(entryID) != nil
                && decisionContent.entries[entryID] == nil
        } ?? false
        return LibraryCloudState.localCompletionRestoreTarget(undoableCompletion, cloudOnly: cloudOnly)
    }

    func decideCloud(_ action: LibraryDecisionAction, entryID: ItemID,
                     requiresOffer: Bool = true, silent: Bool = false,
                     origin: LibraryDecisionOrigin = .unknown) async {
        guard let item = cloudItemForSupplementalEntry(entryID), let revision = item.revisionID,
              let delivery = cloudState.delivery, let binding = cloudState.ownerBinding,
              !cloudDecisionIsPending(entryID),
              let context = await cloudHostContext(), context.ownerToken == binding.libraryOwnerToken,
              cloudItemForSupplementalEntry(entryID) == item else { return }

        let kind: CloudListenerIntent.Kind
        switch action {
        case .markDone: kind = .completed
        case .removeFromLarder: kind = .removed
        default: return
        }
        if requiresOffer {
            guard let row = queued.first(where: { $0.id == entryID }),
                  LibraryRowActions.actions(for: row, onPhone: media[entryID] == .onPhone).contains(action) else { return }
        }
        let intent: CloudListenerIntent
        do {
            intent = try CloudListenerIntent(scope: binding.scope, operationID: CloudOperationID(),
                entryID: entryID, revisionID: revision, kind: kind, expectedEpoch: binding.scope.epoch)
        } catch { return }

        do {
            let operationID = try await delivery.queueIntent(intent)
            guard operationID == intent.operationID,
                  await cloudHostContextIsCurrent(context), cloudItemForSupplementalEntry(entryID) == item else { return }
            cloudState.appendPendingIntent(intent)
            let name = kind == .completed ? "markDone" : "removeFromLarder"
            journal?.note("decision-begun action=\(name) entry=\(entryID.rawValue) method=\(origin.rawValue) silent=\(silent)")
            cloudState.decisionNotices[entryID] = nil
            if !silent && (action == .markDone || action == .removeFromLarder) {
                withdrawQueuePlayback(entryID)
                rememberFinishedHere(entryID)
            }
            rebuildRows()
            await deliverCloudIntentsIfOnline(context: context)
        } catch {
            cloudState.decisionNotices[entryID] = "The cloud decision could not be saved. The episode stays in the Larder."
        }
    }

    /// Sends durable listener intents only after the active CloudKit owner still matches pairing.
    func deliverCloudIntentsIfOnline(context: LibraryMediaContext? = nil) async {
        guard let delivery = cloudState.delivery,
              let current = await cloudHostContext(requireVerifiedOwner: true),
              context.map({ $0.ownerToken == current.ownerToken }) ?? true,
              await cloudHostContextIsCurrent(current, requireVerifiedOwner: true) else { return }
        do {
            let receipts = try await delivery.deliverPendingIntents()
            guard await cloudHostContextIsCurrent(current, requireVerifiedOwner: true) else { return }
            applyCloudReceipts(receipts)
            let remaining = try await delivery.pendingIntents()
            guard await cloudHostContextIsCurrent(current, requireVerifiedOwner: true) else { return }
            cloudState.replacePendingIntents(remaining)
            applyCloudReceipts(Array(cloudState.receipts.values))
            let snapshot = try await delivery.refreshReceipts()
            guard snapshot.scope == delivery.scope,
                  await cloudHostContextIsCurrent(current, requireVerifiedOwner: true) else { return }
            applyCloudReceipts(snapshot.receipts)
            cloudState.notice = nil
            rebuildRows()
        } catch {
            // Durable local intents remain queued and hidden until a receipt or explicit denial arrives.
            cloudState.notice = "Cloud decisions are saved and waiting for a connection."
            rebuildRows()
        }
    }

    func isCloudDecisionDurablyQueued(entryID: ItemID, kind: CloudListenerIntent.Kind) -> Bool {
        guard let revision = cloudState.managedItem(entryID)?.revisionID else { return false }
        if let pending = cloudState.pendingIntents[entryID],
           pending.revisionID == revision, pending.kind == kind { return true }
        return cloudState.receipts.values.contains { receipt in
            receipt.entryID == entryID && receipt.revisionID == revision && receipt.kind == kind
                && (receipt.isAccepted || receipt.resultCode == "already_completed")
        }
    }

    func cloudDecisionIsPending(_ entryID: ItemID) -> Bool {
        guard let revision = cloudState.managedItem(entryID)?.revisionID else { return false }
        if cloudState.pendingIntents[entryID]?.revisionID == revision { return true }
        return cloudState.receipts.values.contains {
            $0.entryID == entryID && $0.revisionID == revision && $0.isPending
        }
    }

    func cloudDecisionWasAccepted(entryID: ItemID, kind: CloudListenerIntent.Kind) -> Bool {
        guard let revision = cloudState.managedItem(entryID)?.revisionID else { return false }
        return cloudState.receipts.values.contains { receipt in
            receipt.entryID == entryID && receipt.revisionID == revision && receipt.kind == kind
                && (receipt.resultCode == "accepted" || receipt.resultCode == "already_completed")
        }
    }
}

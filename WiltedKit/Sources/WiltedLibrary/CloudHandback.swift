import Foundation

/// Local evidence that can be adopted by the successor producer without dropping offline actions.
public struct CloudHandbackSnapshot: Codable, Equatable, Sendable {
    public let scope: PreparationAuthorityScope
    public let catalog: CloudCatalogSnapshot
    public let receiptHighWater: Int64
    public let receipts: [CloudIntentReceipt]
    public let pendingIntents: [CloudListenerIntent]
    public let playbackProgress: [CloudPlaybackProgress]

    public init(scope: PreparationAuthorityScope, catalog: CloudCatalogSnapshot,
                receiptHighWater: Int64, receipts: [CloudIntentReceipt],
                pendingIntents: [CloudListenerIntent], playbackProgress: [CloudPlaybackProgress]) throws {
        guard catalog.scope == scope, receiptHighWater >= 0,
              pendingIntents.allSatisfy({ $0.scope == scope }),
              playbackProgress.allSatisfy({ $0.scope == scope }),
              Set(receipts.map(\.operationID)).count == receipts.count,
              Set(pendingIntents.map(\.operationID)).count == pendingIntents.count else {
            throw CloudSessionError.rejectedOperation
        }
        self.scope = scope
        self.catalog = catalog
        self.receiptHighWater = receiptHighWater
        self.receipts = receipts.sorted { $0.serverSequence < $1.serverSequence }
        self.pendingIntents = pendingIntents
        self.playbackProgress = playbackProgress
    }
}

/// Durable receipt history after replaying every page through a sequence.
public struct CloudReceiptSnapshot: Codable, Equatable, Sendable {
    public let scope: PreparationAuthorityScope
    public let highWaterSequence: Int64
    public let receipts: [CloudIntentReceipt]

    public init(scope: PreparationAuthorityScope, highWaterSequence: Int64,
                receipts: [CloudIntentReceipt]) {
        self.scope = scope
        self.highWaterSequence = highWaterSequence
        self.receipts = receipts.sorted { $0.serverSequence < $1.serverSequence }
    }
}

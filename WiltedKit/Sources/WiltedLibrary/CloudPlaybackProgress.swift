import Foundation
import WiltedDomain

/// Durable, cloud-scope-bound checkpoint that can be replayed through the existing device handoff.
public struct CloudPlaybackProgress: Codable, Equatable, Sendable {
    public let scope: PreparationAuthorityScope
    public let position: DevicePlaybackPosition

    public var entryID: ItemID { position.entryID }
    public var revisionID: RevisionID { position.revision }

    public init(scope: PreparationAuthorityScope, position: DevicePlaybackPosition) throws {
        guard position.epoch >= 0,
              position.positionSeconds.isFinite, position.positionSeconds >= 0,
              position.rate.isFinite, position.rate > 0 else {
            throw CloudSessionError.rejectedOperation
        }
        self.scope = scope
        self.position = position
    }

    func forwarded(to successor: PreparationAuthorityScope) throws -> Self {
        guard scope.ownerID == successor.ownerID, scope.projectID == successor.projectID,
              scope.producerID == successor.producerID, scope.feedID == successor.feedID,
              successor.epoch >= scope.epoch else { throw CloudSessionError.rejectedOperation }
        return try Self(scope: successor, position: position)
    }
}

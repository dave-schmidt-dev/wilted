import Foundation
import WiltedDomain

/// The Cloud prepare job identity and prompt permissions stored on a pending
/// ticket's policy snapshot so start and collect agree on what was requested.
public struct PodcastCloudRequestMark: Codable, Equatable, Sendable {
    public enum AdFinding: String, Codable, Equatable, Sendable {
        case requested
        case adRemovalOff = "ad-removal-off"
        case switchOff = "switch-off"
        case notConfirmed = "not-confirmed"
        case cloudNotConfirmed = "cloud-not-confirmed"
    }

    public enum Spelling: String, Codable, Equatable, Sendable {
        case requested, local, off, skipped
    }

    public let requestID: String
    public let adFinding: AdFinding
    public let spelling: Spelling

    public init(requestID: String, adFinding: AdFinding, spelling: Spelling) {
        self.requestID = requestID
        self.adFinding = adFinding
        self.spelling = spelling
    }

    private enum CodingKeys: String, CodingKey { case requestID, adFinding, spelling }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let requestID = try container.decode(String.self, forKey: .requestID)
        guard Self.isLowercaseUUID(requestID) else {
            throw DecodingError.dataCorruptedError(
                forKey: .requestID, in: container, debugDescription: "requestID must be a lowercase UUID")
        }
        self.requestID = requestID
        adFinding = try container.decode(AdFinding.self, forKey: .adFinding)
        spelling = try container.decode(Spelling.self, forKey: .spelling)
    }

    static func isLowercaseUUID(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 36 else { return false }
        for (index, byte) in bytes.enumerated() {
            if index == 8 || index == 13 || index == 18 || index == 23 {
                guard byte == 45 else { return false }
            } else if !((byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102)) {
                return false
            }
        }
        return true
    }
}

/// The allowlisted start request and resolved snapshot for one Cloud prepare run.
public struct PodcastCloudPrepareStart: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let requestID: String
    public let policy: PodcastPreparationPolicySnapshot
    public let prepareRequest: Data
    public let modelRequests: Int
    public let cloud: PodcastCloudTranscriptionConfig

    public init(
        requestID: String, policy: PodcastPreparationPolicySnapshot,
        prepareRequest: Data, modelRequests: Int, cloud: PodcastCloudTranscriptionConfig
    ) {
        self.requestID = requestID
        self.policy = policy
        self.prepareRequest = prepareRequest
        self.modelRequests = modelRequests
        self.cloud = cloud
    }

    // Never print `prepareRequest`, which holds the episode enclosure address.
    public var description: String {
        "PodcastCloudPrepareStart(requestID: \(requestID), modelRequests: \(modelRequests))"
    }
    public var debugDescription: String { description }
}

/// Why a Cloud-prepared result was refused before committing.
public enum PodcastCloudSaveError: Error, Equatable, Sendable {
    case superseded
    case malformed
}

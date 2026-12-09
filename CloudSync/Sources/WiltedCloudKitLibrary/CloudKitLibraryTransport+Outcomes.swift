import CloudKit
import Foundation
import WiltedDomain
import WiltedLibrary

/// The intent ids the Mac has answered for one device. Only the library writer writes it.
public struct IntentOutcomeIndex: Codable, Sendable, Equatable {
    public let deviceID: String
    public let intentIDs: [String]
    public init(deviceID: String, intentIDs: [String]) {
        self.deviceID = deviceID
        self.intentIDs = intentIDs
    }
}

// MARK: - Intent outcomes (named records, no engine, no zone scan)

extension CloudKitLibraryTransport {
    /// Every outcome listed in the index of each device this transport knows, oldest first.
    public func intentOutcomes() async throws -> [IntentOutcome] {
        try await CloudKitOperationContext.$caller.withValue(.poll) {
            let devices = peers.devices.union([deviceID]).sorted()
            var wanted: [(name: String, deviceID: String, id: String)] = []
            for record in try await fetchPresent(devices.compactMap { try? mapper.recordID(outcomeIndexFor: $0) }) {
                guard case let .outcomeIndex(index)? = try? mapper.decode(record) else { continue }
                peers.note(device: index.deviceID)
                for id in index.intentIDs {
                    guard let name = try? mapper.recordID(outcomeIntentID: id, deviceID: index.deviceID).recordName else { continue }
                    wanted.append((name, index.deviceID, id))
                }
            }
            let missing = wanted.filter { outcomeCache[$0.name] == nil }
                .compactMap { try? mapper.recordID(outcomeIntentID: $0.id, deviceID: $0.deviceID) }
            for record in try await fetchPresent(missing) {
                if case let .outcome(value)? = try? mapper.decode(record) { outcomeCache[record.recordID.recordName] = value }
            }
            return wanted.compactMap { outcomeCache[$0.name] }.sorted { ($0.decidedAt, $0.intentID) < ($1.decidedAt, $1.intentID) }
        }
    }
}

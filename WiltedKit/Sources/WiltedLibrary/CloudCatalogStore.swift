import Foundation
import WiltedDomain

struct CloudDeliveryState: Codable, Sendable {
    static let currentVersion = 1

    let version: Int
    let scope: PreparationAuthorityScope
    var catalogEntries: [CloudCatalogItem]
    var catalogCursor: CloudCatalogCursor
    var catalogResetRequired: Bool
    var receiptCursor: Int64
    var pendingIntents: [String: CloudListenerIntent]
    var outboxOrder: [String]
    var receipts: [String: CloudIntentReceipt]
    var playbackProgress: [String: CloudPlaybackProgress]

    init(scope: PreparationAuthorityScope) {
        version = Self.currentVersion
        self.scope = scope
        catalogEntries = []
        catalogCursor = CloudCatalogCursor()
        catalogResetRequired = true
        receiptCursor = 0
        pendingIntents = [:]
        outboxOrder = []
        receipts = [:]
        playbackProgress = [:]
    }

    private enum CodingKeys: String, CodingKey {
        case version, scope, catalogEntries, catalogCursor, catalogResetRequired
        case receiptCursor, pendingIntents, outboxOrder, receipts, playbackProgress
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let version = try values.decode(Int.self, forKey: .version)
        let scope = try values.decode(PreparationAuthorityScope.self, forKey: .scope)
        let entries = try values.decode([CloudCatalogItem].self, forKey: .catalogEntries)
        let cursor = try values.decode(CloudCatalogCursor.self, forKey: .catalogCursor)
        let reset = try values.decode(Bool.self, forKey: .catalogResetRequired)
        let receiptCursor = try values.decode(Int64.self, forKey: .receiptCursor)
        let intents = try values.decode([String: CloudListenerIntent].self, forKey: .pendingIntents)
        let outboxOrder = try values.decode([String].self, forKey: .outboxOrder)
        let receipts = try values.decode([String: CloudIntentReceipt].self, forKey: .receipts)
        let progress = try values.decode([String: CloudPlaybackProgress].self, forKey: .playbackProgress)
        guard version == Self.currentVersion, cursor.afterSequence >= 0, receiptCursor >= 0,
              entries.count <= 100_000,
              Set(entries.map(\.entryID)).count == entries.count,
              intents.count <= 10_000, receipts.count <= 50_000,
              outboxOrder.count == intents.count, Set(outboxOrder).count == outboxOrder.count,
              Set(outboxOrder) == Set(intents.keys),
              intents.allSatisfy({ $0.key == $0.value.operationID.rawValue && $0.value.scope == scope }),
              receipts.allSatisfy({ $0.key == $0.value.operationID.rawValue }),
              progress.allSatisfy({ $0.key == Self.progressKey($0.value.entryID, $0.value.revisionID)
                  && $0.value.scope == scope }) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                debugDescription: "invalid cloud delivery state"))
        }
        self.version = version
        self.scope = scope
        catalogEntries = entries
        catalogCursor = cursor
        catalogResetRequired = reset
        self.receiptCursor = receiptCursor
        pendingIntents = intents
        self.outboxOrder = outboxOrder
        self.receipts = receipts
        playbackProgress = progress
    }

    static func progressKey(_ entryID: WiltedDomain.ItemID, _ revisionID: WiltedDomain.RevisionID) -> String {
        "\(entryID.rawValue)|\(revisionID.rawValue)"
    }
}

enum CloudDeliveryStoreError: Error, Equatable, Sendable {
    case damagedStore
    case wrongScope
    case tooLarge
    case fileSystemFailure
}

/// Small atomic file store for the scoped catalog, intent outbox, receipts and playback checkpoints.
struct CloudCatalogStore: Sendable {
    static let maximumStateBytes = 64 * 1_024 * 1_024
    private let directory: URL
    private let stateURL: URL
    private let scope: PreparationAuthorityScope

    init(storageDirectory: URL, scope: PreparationAuthorityScope) {
        directory = storageDirectory.standardizedFileURL
        stateURL = directory.appendingPathComponent(
            "cloud-delivery-\(scope.cloudCacheScopeKey)-v1.json", isDirectory: false
        )
        self.scope = scope
    }

    func load() throws -> CloudDeliveryState {
        guard FileManager.default.fileExists(atPath: stateURL.path) else { return CloudDeliveryState(scope: scope) }
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: stateURL.path)
            guard let size = attributes[.size] as? NSNumber, size.intValue <= Self.maximumStateBytes else {
                throw CloudDeliveryStoreError.tooLarge
            }
            let decoded = try JSONDecoder().decode(CloudDeliveryState.self, from: Data(contentsOf: stateURL))
            guard decoded.scope == scope else { throw CloudDeliveryStoreError.wrongScope }
            return decoded
        } catch let error as CloudDeliveryStoreError {
            throw error
        } catch {
            throw CloudDeliveryStoreError.damagedStore
        }
    }

    func save(_ state: CloudDeliveryState) throws {
        guard state.scope == scope else { throw CloudDeliveryStoreError.wrongScope }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try CloudWireEncoding.encode(state)
            guard data.count <= Self.maximumStateBytes else { throw CloudDeliveryStoreError.tooLarge }
            try data.write(to: stateURL, options: .atomic)
        } catch let error as CloudDeliveryStoreError {
            throw error
        } catch {
            throw CloudDeliveryStoreError.fileSystemFailure
        }
    }

    func mediaDirectory() throws -> URL {
        let result = directory.appendingPathComponent("media-\(scope.cloudCacheScopeKey)", isDirectory: true)
        do { try FileManager.default.createDirectory(at: result, withIntermediateDirectories: true) }
        catch { throw CloudDeliveryStoreError.fileSystemFailure }
        return result
    }

    func mediaURL(entryID: WiltedDomain.ItemID, revisionID: WiltedDomain.RevisionID) throws -> URL {
        let name = MediaHash.sha256(text: "\(scope.cloudCacheScopeKey)\n\(entryID.rawValue)\n\(revisionID.rawValue)")
        return try mediaDirectory().appendingPathComponent("\(name.dropFirst(MediaHash.prefix.count)).mp3")
    }
}

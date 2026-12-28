import CloudKit
import Foundation
import WiltedCloudKit
import WiltedDomain
import WiltedLibrary

/// The CloudKit record types of the library zone. The audio itself is `WiltedAudio` in the media zone
/// (`LibraryMediaRecord`); the library zone holds only small offer and index records for it.
public enum LibraryRecordType: String, CaseIterable, Sendable {
    case entry = "LibraryEntryRecord"
    case source = "LibrarySourceRecord"
    case slot = "QueueSlotRecord"
    case nowPlaying = "NowPlayingRecord"
    case progress = "ProgressRecord"
    case listening = "ListeningRecord"
    case notebookEntry = "NotebookEntryRecord"
    case intent = "IntentRecord"
    /// The Mac's offer of audio for one entry (`LibraryMediaOffer`).
    case offer = "MediaOfferRecord"
    /// The entries that currently have an offer, so a phone finds offers without a zone scan.
    case offerIndex = "MediaOfferIndexRecord"
    /// The intent ids one device has sent, so the Mac finds them without a zone scan.
    case intentIndex = "IntentIndexRecord"
    /// The Mac's answer to one intent (`IntentOutcome`); only the library writer writes it.
    case outcome = "IntentOutcomeRecord"
    /// The intent ids the Mac has answered for one device, so that device finds its outcomes without a zone scan.
    case outcomeIndex = "IntentOutcomeIndexRecord"
    /// The Mac's lifetime statistics (`LibraryStats`); one record, only the library writer writes it.
    case stats = "LibraryStatsRecord"
    case publication = "LibraryPublicationRecord"
    /// The Mac's bulletin channel (`LibraryBulletins`); one record, only the library writer writes it.
    case bulletins = "LibraryBulletinsRecord"
    /// The Mac's bounded headline projection index; one record, only the library writer writes it.
    case headlineProjectionIndex = "HeadlineProjectionIndexRecord"
    /// One immutable, bounded page in a Mac-authored headline projection generation.
    case headlineProjectionPage = "HeadlineProjectionPageRecord"
    /// The follower devices that have announced themselves (`LibraryDeviceDirectory`); one record,
    /// the only one every follower writes, each write merged into the server copy.
    case deviceDirectory = "LibraryDeviceDirectoryRecord"
    /// The Mac's side of the handshake with one device (`LibraryDeviceLink`); only the library writer writes it.
    case deviceLink = "LibraryDeviceLinkRecord"
    /// The Mac's single wake record, read and written by name; only the library writer writes it.
    case phoneWake = "PhoneWakeRecord"

    /// Record-name prefix. Names for device-written records embed the device id, so each
    /// record has exactly one writer and two devices can never collide on a name.
    var namePrefix: String {
        switch self {
        case .entry: "entry:"
        case .source: "source:"
        case .slot: "slot:"
        case .nowPlaying: "nowplaying:"
        case .progress: "progress:"
        case .listening: "listening:"
        case .notebookEntry: "notebook:"
        case .intent: "intent:"
        case .offer: "offer:"
        case .offerIndex: "offerindex:"
        case .intentIndex: "intentindex:"
        case .outcome: "outcome:"
        case .outcomeIndex: "outcomeindex:"
        case .stats: "stats:"
        case .publication: "publication:"
        case .bulletins: "bulletins:"
        case .headlineProjectionIndex: "headlineindex:"
        case .headlineProjectionPage: "headlinepage:"
        case .deviceDirectory: "devicedirectory:"
        case .deviceLink: "devicelink:"
        case .phoneWake: "wake:"
        }
    }

    /// Whether a write or delete of this record type changes something the phone fetches, so a
    /// phone wake record should follow. Playback checkpoints, commands, stats, bulletins, headline
    /// pages, the device directory and the wake record itself never wake the phone.
    public var wakesPhone: Bool {
        switch self {
        case .entry, .source, .slot, .notebookEntry, .offer, .offerIndex,
             .outcome, .outcomeIndex, .publication, .deviceLink:
            return true
        case .nowPlaying, .progress, .listening, .intent, .intentIndex, .stats,
             .bulletins, .headlineProjectionIndex, .headlineProjectionPage,
             .deviceDirectory, .phoneWake:
            return false
        }
    }

    /// The record type whose record-name prefix starts `name`, if any.
    static func type(forRecordName name: String) -> LibraryRecordType? {
        allCases.first { name.hasPrefix($0.namePrefix) }
    }
}

public enum LibraryRecordMapperError: Error, Equatable, Sendable {
    case invalidRecordName(String)
    case wrongZone(String)
    case missingPayload(String)
    case payloadTooLarge(Int)
    case malformedPayload(recordName: String, reason: String)
    /// The record name does not match the identity inside its payload (forged or corrupt).
    case identityMismatch(String)
    /// A removal-only change needs the server's current entry to apply the state to.
    case missingBaseEntry(String)
    case missingVersion
}

/// One decoded fetched record. `skipped` covers record types this client does not know;
/// they are ignored (and logged by the transport) so a newer writer never breaks an older reader.
public enum LibraryDecodedRecord: Sendable, Equatable {
    case library(LibraryChange)
    case playback(PlaybackChannel, DevicePlaybackPosition)
    case intent(LibraryIntent)
    case offer(LibraryMediaOffer)
    case offerIndex(LibraryOfferIndex)
    case intentIndex(LibraryIntentIndex)
    case outcome(IntentOutcome)
    case outcomeIndex(IntentOutcomeIndex)
    case stats(LibraryStats)
    case publication(LibraryPublication)
    case bulletins(LibraryBulletins)
    case headlineProjectionIndex(LibraryHeadlineProjectionIndex)
    case headlineProjectionPage(LibraryHeadlineProjectionPage)
    case deviceDirectory(LibraryDeviceDirectory)
    case deviceLink(LibraryDeviceLink)
    case skipped(recordType: String)
}

/// A CloudKit save or delete, kept out of `Sendable` land because `CKRecord` is a reference type.
public enum LibraryRecordOperation {
    case save(CKRecord)
    case delete(CKRecord.ID)
}

/// Pure translation between library values and `CKRecord`s.
///
/// Every record carries its whole value as JSON in one `Bytes` field (`payload`); there are
/// no asset fields, so a record can never pull audio or artwork through CloudKit.
public struct LibraryRecordMapper: Sendable {
    public static let zoneName = "WiltedLibraryZone"
    public static let payloadField = "payload"
    /// CloudKit limits a record to about 1 MB; payloads are far smaller by contract.
    public static let maximumPayloadBytes = 256 * 1024

    public let zoneID: CKRecordZone.ID
    /// The zone holding `WiltedAudio` records; engines and scans never read it.
    public let mediaZoneID: CKRecordZone.ID

    public init(ownerName: String = CKCurrentUserDefaultName) {
        zoneID = CKRecordZone.ID(zoneName: Self.zoneName, ownerName: ownerName)
        mediaZoneID = CKRecordZone.ID(zoneName: LibraryMediaRecord.zoneName, ownerName: ownerName)
    }

    // MARK: Names

    public func recordID(for key: LibraryRecordKey) -> CKRecord.ID {
        let type: LibraryRecordType
        switch key.kind {
        case .entry: type = .entry
        case .source: type = .source
        case .slot: type = .slot
        case .listening: type = .listening
        case .notebookEntry: type = .notebookEntry
        }
        return CKRecord.ID(recordName: type.namePrefix + key.id.rawValue, zoneID: zoneID)
    }

    /// The library key a record name denotes, or nil for device-written names and unknown prefixes.
    public func key(forRecordName name: String) -> LibraryRecordKey? {
        let table: [(LibraryRecordType, LibraryRecordKey.Kind)] =
            [(.entry, .entry), (.source, .source), (.slot, .slot), (.listening, .listening),
             (.notebookEntry, .notebookEntry)]
        for (type, kind) in table where name.hasPrefix(type.namePrefix) {
            guard let id = try? ItemID(rawValue: String(name.dropFirst(type.namePrefix.count))) else { return nil }
            return LibraryRecordKey(kind: kind, id: id)
        }
        return nil
    }

    public func recordID(playback record: DevicePlaybackPosition, channel: PlaybackChannel) throws -> CKRecord.ID {
        switch channel {
        case .nowPlaying: try id(.nowPlaying, [record.deviceID])
        case .progress: try id(.progress, [record.deviceID, record.entryID.rawValue])
        }
    }

    public func recordID(intent: LibraryIntent) throws -> CKRecord.ID {
        try id(.intent, [intent.deviceID, intent.id])
    }

    public func recordID(offerFor entryID: ItemID) throws -> CKRecord.ID { try id(.offer, [entryID.rawValue]) }

    /// The single offer index record; only the library writer writes it.
    public var offerIndexRecordID: CKRecord.ID { CKRecord.ID(recordName: LibraryRecordType.offerIndex.namePrefix + "library", zoneID: zoneID) }

    /// The single statistics record, read by name; only the library writer writes it.
    public var bulletinsRecordID: CKRecord.ID { CKRecord.ID(recordName: LibraryRecordType.bulletins.namePrefix + "library", zoneID: zoneID) }
    public var headlineProjectionIndexRecordID: CKRecord.ID {
        CKRecord.ID(recordName: LibraryRecordType.headlineProjectionIndex.namePrefix + "library", zoneID: zoneID)
    }

    public func recordID(
        headlineProjectionPage generationID: String,
        kind: LibraryHeadlineProjectionPage.Kind,
        pageIndex: Int
    ) throws -> CKRecord.ID {
        try id(.headlineProjectionPage, [generationID, kind.rawValue, String(pageIndex)])
    }
    public var statsRecordID: CKRecord.ID { CKRecord.ID(recordName: LibraryRecordType.stats.namePrefix + "library", zoneID: zoneID) }
    /// The single phone wake record, read and written by name; only the library writer writes it.
    public var phoneWakeRecordID: CKRecord.ID {
        CKRecord.ID(recordName: LibraryRecordType.phoneWake.namePrefix + "phone", zoneID: zoneID)
    }

    public func recordID(intentIndexFor deviceID: String) throws -> CKRecord.ID { try id(.intentIndex, [deviceID]) }

    /// The single device directory record, read by name.
    public var deviceDirectoryRecordID: CKRecord.ID {
        CKRecord.ID(recordName: LibraryRecordType.deviceDirectory.namePrefix + "library", zoneID: zoneID)
    }

    public func recordID(deviceLinkFor deviceID: String) throws -> CKRecord.ID { try id(.deviceLink, [deviceID]) }

    public func recordID(outcome: IntentOutcome) throws -> CKRecord.ID { try id(.outcome, [outcome.deviceID, outcome.intentID]) }

    public func recordID(outcomeIntentID: String, deviceID: String) throws -> CKRecord.ID { try id(.outcome, [deviceID, outcomeIntentID]) }

    public func recordID(outcomeIndexFor deviceID: String) throws -> CKRecord.ID { try id(.outcomeIndex, [deviceID]) }

    public func recordID(intentID: String, deviceID: String) throws -> CKRecord.ID { try id(.intent, [deviceID, intentID]) }

    /// The device record names for `deviceID`, used for targeted fetches.
    public func recordID(nowPlayingFor deviceID: String) throws -> CKRecord.ID { try id(.nowPlaying, [deviceID]) }

    public func recordID(progressFor deviceID: String, entryID: ItemID) throws -> CKRecord.ID {
        try id(.progress, [deviceID, entryID.rawValue])
    }

    private func id(_ type: LibraryRecordType, _ parts: [String]) throws -> CKRecord.ID {
        let name = type.namePrefix + parts.joined(separator: ":")
        guard !parts.contains(where: \.isEmpty), name.utf8.count <= 255,
              name.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F }) else {
            throw LibraryRecordMapperError.invalidRecordName(name)
        }
        return CKRecord.ID(recordName: name, zoneID: zoneID)
    }

    /// Dedicated writer receipt, distinct from content changes and statistics.
    public var publicationRecordID: CKRecord.ID {
        CKRecord.ID(recordName: "publication:library", zoneID: zoneID)
    }

    // MARK: Encoding

    /// Builds the operation for a pending change. `existing` is the last known server record
    /// (carrying its change tag) and is copied, never mutated; it is required for a removal-only change.
    public func operation(for change: LibraryChange, existing: CKRecord?) throws -> LibraryRecordOperation {
        switch change {
        case let .source(value): return .save(try save(.source, recordID(for: change.key), value, existing))
        case let .entry(value): return .save(try save(.entry, recordID(for: change.key), value, existing))
        case let .slot(value): return .save(try save(.slot, recordID(for: change.key), value, existing))
        case let .listening(value): return .save(try save(.listening, recordID(for: change.key), value, existing))
        case let .notebookEntry(value): return .save(try save(.notebookEntry, recordID(for: change.key), value, existing))
        case let .slotRemoved(entryID):
            return .delete(recordID(for: LibraryRecordKey(kind: .slot, id: entryID)))
        case let .removal(entryID, state):
            guard let existing, case let .library(.entry(entry))? = try? decode(existing) else {
                throw LibraryRecordMapperError.missingBaseEntry(entryID.rawValue)
            }
            return .save(try save(.entry, recordID(for: change.key), entry.applyingRemoval(state), existing))
        }
    }

    public func record(playback: DevicePlaybackPosition, channel: PlaybackChannel, existing: CKRecord? = nil) throws -> CKRecord {
        try save(channel == .nowPlaying ? .nowPlaying : .progress, recordID(playback: playback, channel: channel), playback, existing)
    }

    public func record(intent: LibraryIntent, existing: CKRecord? = nil) throws -> CKRecord {
        try save(.intent, recordID(intent: intent), intent, existing)
    }

    public func record(offer: LibraryMediaOffer, existing: CKRecord? = nil) throws -> CKRecord {
        try save(.offer, recordID(offerFor: offer.entryID), offer, existing)
    }

    public func record(offerIndex: LibraryOfferIndex, existing: CKRecord? = nil) throws -> CKRecord {
        try save(.offerIndex, offerIndexRecordID, offerIndex, existing)
    }

    public func record(intentIndex: LibraryIntentIndex, existing: CKRecord? = nil) throws -> CKRecord {
        try save(.intentIndex, recordID(intentIndexFor: intentIndex.deviceID), intentIndex, existing)
    }

    public func record(outcome: IntentOutcome, existing: CKRecord? = nil) throws -> CKRecord {
        try save(.outcome, recordID(outcome: outcome), outcome, existing)
    }

    public func record(outcomeIndex: IntentOutcomeIndex, existing: CKRecord? = nil) throws -> CKRecord {
        try save(.outcomeIndex, recordID(outcomeIndexFor: outcomeIndex.deviceID), outcomeIndex, existing)
    }

    public func record(stats: LibraryStats, existing: CKRecord? = nil) throws -> CKRecord {
        try save(.stats, statsRecordID, stats, existing)
    }

    /// The one-field payload of the phone wake record: when the Mac last asked the phone to fetch.
    private struct PhoneWakePayload: Codable, Equatable {
        let sentAt: Date
    }

    public func record(phoneWakeAt sentAt: Date, existing: CKRecord? = nil) throws -> CKRecord {
        try save(.phoneWake, phoneWakeRecordID, PhoneWakePayload(sentAt: sentAt), existing)
    }

    /// The send time stored in a fetched phone wake record.
    public func phoneWakeSentAt(from record: CKRecord) throws -> Date {
        guard record.recordType == LibraryRecordType.phoneWake.rawValue else {
            throw LibraryRecordMapperError.identityMismatch(record.recordID.recordName)
        }
        guard record.recordID.zoneID == zoneID else {
            throw LibraryRecordMapperError.wrongZone(record.recordID.zoneID.zoneName)
        }
        guard record.recordID == phoneWakeRecordID else {
            throw LibraryRecordMapperError.identityMismatch(record.recordID.recordName)
        }
        guard let data = record[Self.payloadField] as? Data else {
            throw LibraryRecordMapperError.missingPayload(record.recordID.recordName)
        }
        do {
            return try Self.decoder.decode(PhoneWakePayload.self, from: data).sentAt
        } catch {
            throw LibraryRecordMapperError.malformedPayload(recordName: record.recordID.recordName, reason: String(describing: error))
        }
    }

    public func record(bulletins: LibraryBulletins, existing: CKRecord? = nil) throws -> CKRecord {
        try save(.bulletins, bulletinsRecordID, bulletins, existing)
    }

    public func record(headlineProjectionIndex index: LibraryHeadlineProjectionIndex, existing: CKRecord? = nil) throws -> CKRecord {
        try save(.headlineProjectionIndex, headlineProjectionIndexRecordID, index, existing)
    }

    public func record(headlineProjectionPage page: LibraryHeadlineProjectionPage, existing: CKRecord? = nil) throws -> CKRecord {
        try save(
            .headlineProjectionPage,
            recordID(headlineProjectionPage: page.generationID, kind: page.kind, pageIndex: page.pageIndex),
            page,
            existing)
    }

    public func record(deviceDirectory: LibraryDeviceDirectory, existing: CKRecord? = nil) throws -> CKRecord {
        try save(.deviceDirectory, deviceDirectoryRecordID, deviceDirectory, existing)
    }

    public func record(deviceLink: LibraryDeviceLink, existing: CKRecord? = nil) throws -> CKRecord {
        try save(.deviceLink, recordID(deviceLinkFor: deviceLink.deviceID), deviceLink, existing)
    }

    public func record(publication: LibraryPublication, existing: CKRecord? = nil) throws -> CKRecord {
        try save(.publication, publicationRecordID, publication, existing)
    }

    private func save<Value: Encodable>(_ type: LibraryRecordType, _ id: CKRecord.ID, _ value: Value, _ existing: CKRecord?) throws -> CKRecord {
        let data = try Self.encoder.encode(value)
        guard data.count <= Self.maximumPayloadBytes else { throw LibraryRecordMapperError.payloadTooLarge(data.count) }
        let record: CKRecord
        if let existing {
            guard existing.recordType == type.rawValue, existing.recordID == id,
                  let copy = existing.copy() as? CKRecord else {
                throw LibraryRecordMapperError.identityMismatch(id.recordName)
            }
            record = copy
        } else {
            record = CKRecord(recordType: type.rawValue, recordID: id)
        }
        record[Self.payloadField] = data as CKRecordValue
        return record
    }

    // MARK: Decoding

    /// Decodes one fetched record. A foreign record type is `.skipped`, not an error; a known
    /// type with a bad payload, wrong zone, or a name that disagrees with its payload throws.
    public func decode(_ record: CKRecord) throws -> LibraryDecodedRecord {
        guard let type = LibraryRecordType(rawValue: record.recordType) else {
            return .skipped(recordType: record.recordType)
        }
        let name = record.recordID.recordName
        guard record.recordID.zoneID == zoneID else { throw LibraryRecordMapperError.wrongZone(record.recordID.zoneID.zoneName) }
        guard let data = record[Self.payloadField] as? Data else { throw LibraryRecordMapperError.missingPayload(name) }
        do {
            switch type {
            case .entry:
                let value = try Self.decoder.decode(LibraryEntry.self, from: data)
                try expect(name, recordID(for: LibraryChange.entry(value).key))
                return .library(.entry(value))
            case .source:
                let value = try Self.decoder.decode(LibrarySource.self, from: data)
                try expect(name, recordID(for: LibraryChange.source(value).key))
                return .library(.source(value))
            case .slot:
                let value = try Self.decoder.decode(QueueSlot.self, from: data)
                try expect(name, recordID(for: LibraryChange.slot(value).key))
                return .library(.slot(value))
            case .listening:
                let value = try Self.decoder.decode(ListeningRecord.self, from: data)
                try expect(name, recordID(for: LibraryChange.listening(value).key))
                return .library(.listening(value))
            case .notebookEntry:
                let value = try Self.decoder.decode(LibraryNotebookEntry.self, from: data)
                try expect(name, recordID(for: LibraryChange.notebookEntry(value).key))
                return .library(.notebookEntry(value))
            case .nowPlaying, .progress:
                let value = try Self.decoder.decode(DevicePlaybackPosition.self, from: data)
                let channel: PlaybackChannel = type == .nowPlaying ? .nowPlaying : .progress
                try expect(name, recordID(playback: value, channel: channel))
                return .playback(channel, value)
            case .intent:
                let value = try Self.decoder.decode(LibraryIntent.self, from: data)
                try expect(name, recordID(intent: value))
                return .intent(value)
            case .offer:
                let value = try Self.decoder.decode(LibraryMediaOffer.self, from: data)
                try expect(name, recordID(offerFor: value.entryID))
                return .offer(value)
            case .offerIndex:
                let value = try Self.decoder.decode(LibraryOfferIndex.self, from: data)
                try expect(name, offerIndexRecordID)
                return .offerIndex(value)
            case .intentIndex:
                let value = try Self.decoder.decode(LibraryIntentIndex.self, from: data)
                try expect(name, recordID(intentIndexFor: value.deviceID))
                return .intentIndex(value)
            case .outcome:
                let value = try Self.decoder.decode(IntentOutcome.self, from: data)
                try expect(name, recordID(outcome: value))
                return .outcome(value)
            case .outcomeIndex:
                let value = try Self.decoder.decode(IntentOutcomeIndex.self, from: data)
                try expect(name, recordID(outcomeIndexFor: value.deviceID))
                return .outcomeIndex(value)
            case .publication:
                let value = try Self.decoder.decode(LibraryPublication.self, from: data)
                try expect(name, publicationRecordID)
                return .publication(value)
            case .bulletins:
                let value = try Self.decoder.decode(LibraryBulletins.self, from: data)
                try expect(name, bulletinsRecordID)
                return .bulletins(value)
            case .headlineProjectionIndex:
                let value = try Self.decoder.decode(LibraryHeadlineProjectionIndex.self, from: data)
                try expect(name, headlineProjectionIndexRecordID)
                return .headlineProjectionIndex(value)
            case .headlineProjectionPage:
                let value = try Self.decoder.decode(LibraryHeadlineProjectionPage.self, from: data)
                try expect(name, recordID(
                    headlineProjectionPage: value.generationID, kind: value.kind, pageIndex: value.pageIndex))
                return .headlineProjectionPage(value)
            case .deviceDirectory:
                let value = try Self.decoder.decode(LibraryDeviceDirectory.self, from: data)
                try expect(name, deviceDirectoryRecordID)
                return .deviceDirectory(value)
            case .deviceLink:
                let value = try Self.decoder.decode(LibraryDeviceLink.self, from: data)
                try expect(name, recordID(deviceLinkFor: value.deviceID))
                return .deviceLink(value)
            case .stats:
                let value = try Self.decoder.decode(LibraryStats.self, from: data)
                try expect(name, statsRecordID)
                return .stats(value)
            case .phoneWake:
                // Read by name by the wake pacer; a zone fetch ignores it like an unknown record.
                _ = try Self.decoder.decode(PhoneWakePayload.self, from: data)
                try expect(name, phoneWakeRecordID)
                return .skipped(recordType: record.recordType)
            }
        } catch let error as LibraryRecordMapperError {
            throw error
        } catch {
            throw LibraryRecordMapperError.malformedPayload(recordName: name, reason: String(describing: error))
        }
    }

    /// The change a fetched deletion represents, or nil when it is not a library deletion
    /// (only queue slots are ever deleted; every other record changes state instead).
    public func deletion(recordID: CKRecord.ID, recordType: String) -> LibraryChange? {
        guard recordType == LibraryRecordType.slot.rawValue, recordID.zoneID == zoneID,
              let key = key(forRecordName: recordID.recordName), key.kind == .slot else { return nil }
        return .slotRemoved(entryID: key.id)
    }

    private func expect(_ name: String, _ id: CKRecord.ID) throws {
        guard name == id.recordName else { throw LibraryRecordMapperError.identityMismatch(name) }
    }

    /// Monotonic per-record version: the server modification time in microseconds. It also
    /// keeps increasing across a zone reset, which a counter stored in the record would not.
    public static func version(of record: CKRecord) -> UInt64? {
        record.modificationDate.map { UInt64(max(0, $0.timeIntervalSince1970) * 1_000_000) }
    }

    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    static var decoder: JSONDecoder { JSONDecoder() }
}

// MARK: - Transport support

/// Records queued for the sync engine. The engine asks for each record by id when it
/// builds a batch, so the transport parks them here for the duration of one send.
public final class CloudKitLibraryOutbox: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [CKRecord.ID: CKRecord] = [:]

    public init() {}

    /// The `recordProvider` handed to `LiveCloudKitEngineDriver`.
    public func record(for id: CKRecord.ID) -> CKRecord? { lock.withLock { records[id] } }
    func set(_ new: [CKRecord]) { lock.withLock { records = Dictionary(new.map { ($0.recordID, $0) }, uniquingKeysWith: { $1 }) } }
    func clear() { lock.withLock { records = [:] } }
}

/// Records gathered from one engine fetch, already decoded.
struct LibraryFetchAccumulator {
    var library: [LibraryRecordKey: VersionedLibraryChange] = [:]
    var playback: [String: (channel: PlaybackChannel, observed: ObservedPlayback)] = [:]
    var intents: [String: LibraryIntent] = [:]
    var cloudKitMetrics = CloudKitEngineFetchMetrics()
    var state: Data?
    var publication: LibraryPublication?
    var error: (any Error)?
}
struct LibrarySendAccumulator {
    var saved: [String: UInt64] = [:]
    var deleted: Set<String> = []
    var failed: [String: (disposition: LibraryFailureDisposition, server: CKRecord?)] = [:]
    var zoneMissing = false
    var state: Data?
}

extension CloudKitLibraryTransport {
    static func isServerReset(_ error: Error) -> Bool {
        guard let code = (error as? CKError)?.code else { return false }
        return code == .zoneNotFound || code == .changeTokenExpired || code == .userDeletedZone
    }

    static func token(_ state: Data) -> LibraryChangeToken { LibraryChangeToken(rawValue: state.base64EncodedString()) }

    static func stateData(_ token: LibraryChangeToken?) throws -> Data? {
        guard let token else { return nil }
        guard let data = Data(base64Encoded: token.rawValue), !data.isEmpty else { throw CloudKitSyncError.stateCorrupt }
        return data
    }
}

#if WILTED_CLOUDKIT_LIVE
public extension CloudKitLibraryTransport {
    /// Builds live engines against `containerIdentifier`'s private database, each bootstrapping
    /// `WiltedLibraryZone` (not the legacy `WiltedZone` the shared factory defaults to).
    nonisolated static func makeLiveFactory(containerIdentifier: String, outbox: CloudKitLibraryOutbox,
                                            mapper: LibraryRecordMapper = LibraryRecordMapper()) -> CloudKitEngineDriverFactory {
        let container = CKContainer(identifier: containerIdentifier)
        let database = container.privateCloudDatabase
        return { stateData in
            let serialization: CKSyncEngine.State.Serialization?
            if let stateData {
                guard let decoded = try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: stateData) else {
                    throw CloudKitSyncError.stateCorrupt
                }
                serialization = decoded
            } else { serialization = nil }
            return LiveCloudKitEngineDriver(
                database: database, stateSerialization: serialization,
                zoneBootstrap: LiveCloudKitZoneBootstrap(database: database, zoneID: mapper.zoneID),
                recordProvider: { outbox.record(for: $0) }, currentAccountResolver: {
                    let recordID = try await container.userRecordID()
                    return CloudKitAccountIdentity(currentOwnerToken: CloudKitAccountIdentity.token(for: recordID.recordName))
                })
        }
    }
}
#endif

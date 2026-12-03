import CloudKit
import Foundation
import OSLog
import WiltedCloudKit
import WiltedDomain
import WiltedLibrary

/// The entries that currently have a media offer. Only the library writer writes it, which is
/// what lets a phone find offers by name without scanning the zone.
public struct LibraryOfferIndex: Codable, Sendable, Equatable {
    public let entryIDs: [ItemID]
    public let generation: UInt64

    public init(entryIDs: [ItemID], generation: UInt64 = 0) {
        self.entryIDs = entryIDs
        self.generation = generation
    }

    private enum CodingKeys: String, CodingKey {
        case entryIDs, generation
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        entryIDs = try container.decode([ItemID].self, forKey: .entryIDs)
        generation = try container.decodeIfPresent(UInt64.self, forKey: .generation) ?? 0
    }
}

/// The ids of the intents one device has sent. Only that device writes it.
public struct LibraryIntentIndex: Codable, Sendable, Equatable {
    public let deviceID: String
    public let intentIDs: [String]
    public init(deviceID: String, intentIDs: [String]) {
        self.deviceID = deviceID
        self.intentIDs = intentIDs
    }
}

/// The `WiltedAudio` record: one `CKAsset` plus the offer fields, in `WiltedMediaZone`.
///
/// The Mac is the only writer. Engines and scans are scoped to the library zone, so this
/// record's bytes only ever move through `saveRecordRaw` and `fetchAssetRecordRaw`.
public enum LibraryMediaRecord {
    public static let zoneName = "WiltedMediaZone"
    public static let recordType = "WiltedAudio"
    public static let namePrefix = "audio:"
    public static let assetField = "asset"
    public static let preparationField = "preparation"
    /// The largest asset the spike measured (250 MB); larger offers are rejected.
    public static let maximumByteCount: Int64 = 250 * 1024 * 1024

    public static func recordID(entryID: ItemID, zoneID: CKRecordZone.ID) -> CKRecord.ID {
        CKRecord.ID(recordName: namePrefix + entryID.rawValue, zoneID: zoneID)
    }

    /// Builds the record for a ready offer; `assetURL` must be a file the caller no longer needs.
    public static func record(offer: LibraryMediaOffer, assetURL: URL, zoneID: CKRecordZone.ID) throws -> CKRecord {
        guard offer.state == .ready, offer.isPrepared, let revisionID = offer.revisionID else {
            throw LibraryTransportError.transport("only a ready offer has audio to upload")
        }
        guard offer.byteCount <= maximumByteCount else {
            throw LibraryTransportError.transport("audio for \(offer.entryID.rawValue) exceeds the \(maximumByteCount) byte limit")
        }
        let record = CKRecord(recordType: recordType, recordID: recordID(entryID: offer.entryID, zoneID: zoneID))
        record["entryID"] = offer.entryID.rawValue as CKRecordValue
        record["revisionID"] = revisionID.rawValue as CKRecordValue
        record["contentHash"] = offer.contentHash as CKRecordValue
        record["byteCount"] = NSNumber(value: offer.byteCount)
        record["mediaType"] = offer.mediaType as CKRecordValue
        if let duration = offer.durationSeconds { record["durationSeconds"] = NSNumber(value: duration) }
        record[preparationField] = try JSONEncoder().encode(offer.preparation) as CKRecordValue
        record[assetField] = CKAsset(fileURL: assetURL)
        return record
    }

    /// The offer a fetched audio record describes, validated like any offer.
    public static func offer(from record: CKRecord) throws -> LibraryMediaOffer {
        guard record.recordType == recordType,
              let entry = record["entryID"] as? String, let revision = record["revisionID"] as? String,
              let hash = record["contentHash"] as? String, let bytes = record["byteCount"] as? NSNumber,
              let mediaType = record["mediaType"] as? String
        else { throw LibraryRecordMapperError.missingPayload(record.recordID.recordName) }
        let preparation = (record[preparationField] as? Data).flatMap { try? JSONDecoder().decode(LibraryMediaPreparation.self, from: $0) }
        return try LibraryMediaOffer(
            entryID: ItemID(rawValue: entry), revisionID: RevisionID(rawValue: revision), contentHash: hash,
            byteCount: bytes.int64Value, mediaType: mediaType,
            durationSeconds: (record["durationSeconds"] as? NSNumber)?.doubleValue, preparation: preparation)
    }
}

/// Device ids and observed playback pairs seen in fetched records or explicitly seeded.
struct LibraryPeerDirectory {
    var devices: Set<String> = []
    var seedEntries: Set<ItemID> = []
    var observedPairs: Set<LibraryPlaybackPair> = []
    var announcements: [String: Date] = [:]

    mutating func note(device: String? = nil, announcedAt: Date? = nil) {
        if let device, !device.isEmpty {
            devices.insert(device)
            if let announcedAt { announcements[device] = announcedAt }
        }
    }

    mutating func note(device: String, entry: ItemID, announcedAt: Date? = nil) {
        note(device: device, announcedAt: announcedAt)
        guard !device.isEmpty else { return }
        observedPairs.insert(LibraryPlaybackPair(deviceID: device, entryID: entry))
    }

    mutating func remove(device: String) {
        devices.remove(device)
        announcements.removeValue(forKey: device)
        observedPairs = observedPairs.filter { $0.deviceID != device }
    }

    mutating func pruneStale(now: Date, lifetime: TimeInterval = LibraryDeviceDirectory.announcementLifetime) {
        for (device, announcedAt) in announcements {
            if now.timeIntervalSince(announcedAt) > lifetime {
                remove(device: device)
            }
        }
    }

    mutating func seed(devices: [String] = [], entries: [ItemID] = []) {
        for device in devices where !device.isEmpty {
            self.devices.insert(device)
        }
        for entry in entries {
            seedEntries.insert(entry)
        }
    }

}

// MARK: - Targeted reads (no engine, no zone scan)

extension CloudKitLibraryTransport {
    /// Canonical progress and now-playing record IDs to fetch: now-playing records for all known
    /// devices (when requested), plus progress records for observed pairs and Cartesian explicit seeds.
    func playbackRecordIDs(devices: [String], nowPlaying: Bool) -> [CKRecord.ID] {
        var ids: [CKRecord.ID] = []
        if nowPlaying {
            ids += devices.compactMap { try? mapper.recordID(nowPlayingFor: $0) }
        }
        let sortedPairs = knownProgressPairs(devices: devices).sorted {
            ($0.deviceID, $0.entryID.rawValue) < ($1.deviceID, $1.entryID.rawValue)
        }
        ids += sortedPairs.compactMap { try? mapper.recordID(progressFor: $0.deviceID, entryID: $0.entryID) }
        return ids
    }

    /// Explicit cold-start seeds: every seed entry is queried for each known device, including
    /// devices learned later. Passive offers never add seed entries. Account quarantine/reset
    /// clears this account-scoped directory; callers must seed again for the new account.
    ///
    /// `async` on purpose: it is the `LibraryTransport` requirement, and a synchronous overload loses
    /// to the protocol's default no-op when called from an async context.
    public func track(devices: [String] = [], entries: [ItemID] = []) async {
        peers.seed(devices: devices, entries: entries)
    }

    /// Restores pairs learned in an earlier process as if their records had just been fetched.
    public func track(pairs: Set<LibraryPlaybackPair>) async {
        for pair in pairs { peers.note(device: pair.deviceID, entry: pair.entryID) }
    }

    public func knownPlaybackPairs() async -> Set<LibraryPlaybackPair> { peers.observedPairs }

    /// One whole-zone scan that learns every device and entry id and every intent already
    /// present. Runs only when no device directory record exists or three consecutive directory reads failed.
    @discardableResult
    public func discoverPeers() async throws -> Int {
        if consecutiveDirectoryFailures >= 3 {
            _ = try await scan()
            consecutiveDirectoryFailures = 0
            return peers.devices.count
        }
        do {
            let directoryRecords = try await fetchPresent([mapper.deviceDirectoryRecordID])
            if let record = directoryRecords.first, case let .deviceDirectory(directory)? = try? mapper.decode(record) {
                consecutiveDirectoryFailures = 0
                directoryRecordPresent = true
                let now = clock()
                for device in directory.devices {
                    if now.timeIntervalSince(device.announcedAt) <= LibraryDeviceDirectory.announcementLifetime {
                        peers.note(device: device.deviceID, announcedAt: device.announcedAt)
                    } else {
                        peers.remove(device: device.deviceID)
                    }
                }
                return peers.devices.count
            } else {
                directoryRecordPresent = false
                consecutiveDirectoryFailures = 0
                _ = try await scan()
                return peers.devices.count
            }
        } catch {
            consecutiveDirectoryFailures += 1
            if consecutiveDirectoryFailures >= 3 {
                _ = try await scan()
                consecutiveDirectoryFailures = 0
                return peers.devices.count
            }
            throw failure(error)
        }
    }

    /// The named records that exist, fetched outside the transport's serial gate.
    func fetchPresent(_ ids: [CKRecord.ID]) async throws -> [CKRecord] {
        guard !quarantined else { throw CloudKitSyncError.quarantined }
        let unique = Array(Set(ids))
        let before = Dictionary(uniqueKeysWithValues: unique.map { ($0.recordName, serverRecords[$0.recordName]) })
        var found: [CKRecord] = []
        do {
            for start in stride(from: 0, to: unique.count, by: 100) {
                found += try await driver.fetchRecordsIfPresent(Array(unique[start..<min(start + 100, unique.count)]), desiredKeys: nil)
            }
        } catch { throw failure(error) }
        struct ReadKey: Hashable {
            let recordType: LibraryRecordType?
            let freshness: CloudKitRecordFreshness
        }
        struct ReadValue {
            var records = 0
            var bytes: Int64 = 0
        }
        var readMetrics: [ReadKey: ReadValue] = [:]
        for record in found {
            let previous = before[record.recordID.recordName] ?? nil
            let freshness: CloudKitRecordFreshness
            if let previous {
                if let oldTag = previous.recordChangeTag, let newTag = record.recordChangeTag {
                    freshness = oldTag == newTag ? .unchanged : .changed
                } else if let oldDate = previous.modificationDate, let newDate = record.modificationDate {
                    freshness = oldDate == newDate ? .unchanged : .changed
                } else {
                    freshness = .unknown
                }
            } else {
                freshness = .firstSeen
            }
            let key = ReadKey(recordType: LibraryRecordType(rawValue: record.recordType), freshness: freshness)
            var value = readMetrics[key, default: ReadValue()]
            value.records += 1
            value.bytes += estimatedCloudKitRecordBytes(record)
            readMetrics[key] = value
        }
        let caller = CloudKitOperationContext.caller ?? .poll
        counters.recordNamedReads(caller: caller, metrics: readMetrics.map { key, value in
            CloudKitNamedReadMetrics(recordType: key.recordType, freshness: key.freshness,
                                     records: value.records, bytes: value.bytes)
        })
        // A save that landed while this read was in flight is newer than the fetched copy. Keep it,
        // because own pairs are served from this cache rather than read again.
        for record in found where serverRecords[record.recordID.recordName] === before[record.recordID.recordName] ?? nil {
            serverRecords[record.recordID.recordName] = record
        }
        return found
    }

    public func listIntents() async throws -> [LibraryIntent] {
        let devices = peers.devices.union([deviceID]).sorted().filter { $0 != deviceID || !ownIntentIndexMissing }
        var wanted: [(name: String, deviceID: String, id: String)] = []
        var sawOwn = false
        defer { if devices.contains(deviceID), !sawOwn { ownIntentIndexMissing = true } }
        for record in try await fetchPresent(devices.compactMap { try? mapper.recordID(intentIndexFor: $0) }) {
            guard case let .intentIndex(index)? = try? mapper.decode(record) else { continue }
            if index.deviceID == deviceID { sawOwn = true }
            peers.note(device: index.deviceID)
            for id in index.intentIDs {
                guard let name = try? mapper.recordID(intentID: id, deviceID: index.deviceID).recordName else { continue }
                wanted.append((name, index.deviceID, id))
            }
        }
        let missing = wanted.filter { intentCache[$0.name] == nil }
            .compactMap { try? mapper.recordID(intentID: $0.id, deviceID: $0.deviceID) }
        for record in try await fetchPresent(missing) {
            // An intent is immutable, so a cached one never needs refreshing.
            if case let .intent(value)? = try? decodeTolerant(record) { intentCache[record.recordID.recordName] = value }
        }
        return wanted.compactMap { intentCache[$0.name] }.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    /// Every device's now-playing record and every known pair's progress, read fresh. Unlike
    /// `poll`, this read is not budgeted: it runs only off the sync round.
    public func fetchDeviceRecords() async throws -> LibraryDeviceRecords {
        try await fetchDeviceRecords(only: nil)
    }

    /// Every device's now-playing record and the progress of `entries` only, read fresh: what a
    /// stored-position publication or a start needs, in one request for a few entries. Each entry is
    /// asked of every known device, seen there before or not: a new process knows a device's pairs
    /// only once a record names them, and an episode paused on the Mac was otherwise not read.
    public func fetchDeviceRecords(entries: Set<ItemID>) async throws -> LibraryDeviceRecords {
        try await fetchDeviceRecords(only: entries)
    }

    private func fetchDeviceRecords(only entries: Set<ItemID>?) async throws -> LibraryDeviceRecords {
        var observed: [String: (channel: PlaybackChannel, observed: ObservedPlayback)] = [:]
        var asked = Set<String>()
        var progressAsked: [String: ProgressAsk] = [:]
        var fetched = Set<String>()
        func nextIDs(nowPlaying: Bool) -> [CKRecord.ID] {
            let devices = peers.devices.union([deviceID]).sorted()
            var ids = playbackRecordIDs(devices: devices, nowPlaying: nowPlaying)
            if let entries {
                let skipped = Set(knownProgressPairs(devices: devices).filter { !entries.contains($0.entryID) }
                    .compactMap(progressName))
                ids.removeAll { skipped.contains($0.recordName) }
                let named = devices.flatMap { device in
                    entries.sorted { $0.rawValue < $1.rawValue }.map { LibraryPlaybackPair(deviceID: device, entryID: $0) }
                }
                ids += progressIDs(named, ledger: &progressAsked)
            }
            return ids.filter { asked.insert($0.recordName).inserted }
        }
        var ids = nextIDs(nowPlaying: true)
        // The second round covers entries first named by a now-playing record from this call.
        for _ in 0..<2 where !ids.isEmpty {
            noteProgressAsks(ids, devices: peers.devices.union([deviceID]).sorted(), ledger: &progressAsked)
            for record in try await fetchPresent(ids) {
                fetched.insert(record.recordID.recordName)
                guard case let .playback(channel, value)? = try? mapper.decode(record) else { continue }
                peers.note(device: value.deviceID, entry: value.entryID)
                observed[record.recordID.recordName] = (channel, ObservedPlayback(
                    record: value, serverModifiedAt: record.modificationDate ?? .distantPast))
            }
            ids = nextIDs(nowPlaying: false)
        }
        bookProgressReads(progressAsked, found: fetched)
        // An own save that landed while this read was in flight is newer than what was fetched.
        let askedPairs = Set(progressAsked.values.map(\.pair))
        for (name, cached) in cachedProgress(of: askedPairs, skipping: []) { observed[name] = (.progress, cached) }
        func ordered(_ channel: PlaybackChannel) -> [ObservedPlayback] {
            observed.values.filter { $0.channel == channel }.map(\.observed)
                .sorted { ($0.record.deviceID, $0.record.entryID.rawValue) < ($1.record.deviceID, $1.record.entryID.rawValue) }
        }
        return LibraryDeviceRecords(nowPlaying: ordered(.nowPlaying), progress: ordered(.progress))
    }

    public func mediaOffers() async throws -> [LibraryMediaOffer] {
        let indexRecords = try await fetchPresent([mapper.offerIndexRecordID])
        guard case let .offerIndex(index)? = indexRecords.compactMap({ try? mapper.decode($0) }).first else { return [] }
        let records = try await fetchPresent(index.entryIDs.compactMap { try? mapper.recordID(offerFor: $0) })
        return records.compactMap { record -> LibraryMediaOffer? in
            guard case let .offer(offer)? = try? mapper.decode(record) else { return nil }
            return offer
        }.sorted { $0.entryID.rawValue < $1.entryID.rawValue }
    }

    /// Adds this device's intent id to its index record, loading the stored index first.
    func recordOwnIntent(_ intentID: String) async throws {
        let indexID = try mapper.recordID(intentIndexFor: deviceID)
        if ownIntentIDs == nil {
            var loaded = Set<String>()
            let stored = try await fetchPresent([indexID])
            if case let .intentIndex(index)? = stored.compactMap({ try? mapper.decode($0) }).first { loaded = Set(index.intentIDs) }
            ownIntentIDs = loaded
        }
        ownIntentIDs?.insert(intentID)
        let mine = ownIntentIDs ?? [intentID]
        let device = deviceID
        try await write(name: indexID.recordName, conflictIsSuccess: false) { base in
            var merged = mine
            if let base, case let .intentIndex(server)? = try? self.mapper.decode(base) { merged.formUnion(server.intentIDs) }
            return try self.mapper.record(intentIndex: LibraryIntentIndex(deviceID: device, intentIDs: merged.sorted()), existing: base)
        }
    }
}

// MARK: - Media transfer

extension CloudKitLibraryTransport {
    public func publishMedia(offer: LibraryMediaOffer, fileURL: URL) async throws {
        try requireMediaWriter()
        let audioID = LibraryMediaRecord.recordID(entryID: offer.entryID, zoneID: mapper.mediaZoneID)
        if offer.state == .ready {
            guard offer.byteCount <= LibraryMediaRecord.maximumByteCount else {
                throw LibraryTransportError.transport("audio for \(offer.entryID.rawValue) is \(offer.byteCount) bytes; the limit is \(LibraryMediaRecord.maximumByteCount)")
            }
            let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value
            guard size == offer.byteCount else {
                throw LibraryTransportError.transport("the file for \(offer.entryID.rawValue) does not match the offered byte count")
            }
            try await upload(offer, from: fileURL)
        } else {
            do {
                try await confirmOwnerForRawWrite()
                try await driver.deleteRecordsRaw([audioID])
            } catch { throw failure(error) }
        }
        let offerWriteStarted = ContinuousClock.now
        // The offer is saved only after its asset is durable, so it never points at nothing.
        try await write(name: try mapper.recordID(offerFor: offer.entryID).recordName, conflictIsSuccess: false) {
            try self.mapper.record(offer: offer, existing: $0)
        }
        try await updateOfferIndex(adding: offer.entryID, removing: nil)
        let elapsed = ContinuousClock.now - offerWriteStarted
        if elapsed > .seconds(5) {
            let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            log.notice("Offer write for \(offer.entryID.rawValue, privacy: .public) took \(seconds, format: .fixed(precision: 1)) s after the asset")
        }
    }

    public func fetchMedia(_ offer: LibraryMediaOffer, progress: @escaping MediaProgressHandler) async throws -> URL {
        guard !quarantined else { throw CloudKitSyncError.quarantined }
        guard offer.state == .ready, offer.isPrepared, offer.revisionID != nil else {
            throw LibraryTransportError.transport("no ready audio is offered for \(offer.entryID.rawValue)")
        }
        guard offer.byteCount <= LibraryMediaRecord.maximumByteCount else {
            throw LibraryTransportError.transport("the offer for \(offer.entryID.rawValue) exceeds the size limit")
        }
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("wilted-media-\(UUID().uuidString).download")
        let id = LibraryMediaRecord.recordID(entryID: offer.entryID, zoneID: mapper.mediaZoneID)
        let target = driver, total = offer.byteCount
        log.notice("Downloading \(total, privacy: .public) bytes of audio for \(offer.entryID.rawValue, privacy: .public)")
        do {
            // The record is parsed inside the task, so only a `Sendable` offer crosses the watchdog.
            let delivered = try await withMediaWatchdog { touch in
                let record = try await target.fetchAssetRecordRaw(id, assetField: LibraryMediaRecord.assetField, to: destination) { fraction in
                    touch()
                    progress(Int64(min(max(fraction, 0), 1) * Double(total)))
                }
                return try LibraryMediaRecord.offer(from: record)
            }
            guard delivered.isPrepared, delivered.entryID == offer.entryID,
                  delivered.revisionID == offer.revisionID, delivered.contentHash == offer.contentHash,
                  delivered.byteCount == offer.byteCount, delivered.mediaType == offer.mediaType,
                  delivered.preparation == offer.preparation else {
                throw LibraryTransportError.transport("the audio for \(offer.entryID.rawValue) changed since it was offered; refresh offers")
            }
            log.notice("Downloaded audio for \(offer.entryID.rawValue, privacy: .public)")
            return destination
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw failure(error)
        }
    }

    public func removeMedia(entryID: ItemID) async throws {
        try requireMediaWriter()
        // Offer first, so no offer ever points at a missing asset.
        try await deleteFromLibraryZone(try mapper.recordID(offerFor: entryID))
        try await updateOfferIndex(adding: nil, removing: entryID)
        do {
            try await confirmOwnerForRawWrite()
            try await driver.deleteRecordsRaw([LibraryMediaRecord.recordID(entryID: entryID, zoneID: mapper.mediaZoneID)])
        } catch { throw failure(error) }
        log.notice("Removed audio for \(entryID.rawValue, privacy: .public)")
    }

    private func requireMediaWriter() throws {
        guard isLibraryWriter else { throw LibraryTransportError.ownershipViolation("\(deviceID) may not publish media") }
        guard !quarantined else { throw CloudKitSyncError.quarantined }
    }

    private func upload(_ offer: LibraryMediaOffer, from fileURL: URL) async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("wilted-media-upload-\(UUID().uuidString)", isDirectory: true)
        let copy = scratch.appendingPathComponent("audio.bin")
        defer { try? FileManager.default.removeItem(at: scratch) }
        do {
            // The transport uploads its own copy, so the caller's file may change or vanish meanwhile.
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            try await Task.detached { try FileManager.default.copyItem(at: fileURL, to: copy) }.value
            let record = try LibraryMediaRecord.record(offer: offer, assetURL: copy, zoneID: mapper.mediaZoneID)
            let target = driver
            log.notice("Uploading \(offer.byteCount, privacy: .public) bytes of audio for \(offer.entryID.rawValue, privacy: .public)")
            try await target.ensureZone(mapper.mediaZoneID)
            try await confirmOwnerForRawWrite() // The upload is the next suspension.
            try await withMediaWatchdog { touch in try await target.saveRecordRaw(record) { _ in touch() } }
            log.notice("Uploaded audio for \(offer.entryID.rawValue, privacy: .public)")
        } catch { throw failure(error) }
    }

    private func deleteFromLibraryZone(_ id: CKRecord.ID) async throws {
        await acquire()
        defer { release() }
        guard !quarantined else { throw CloudKitSyncError.quarantined }
        do {
            try await driver.ensureZone()
            let acc = try await runSend(saves: [], deletes: [id])
            if acc.zoneMissing || acc.deleted.contains(id.recordName) { return }
            if acc.failed[id.recordName] != nil { throw LibraryTransportError.transport("delete of \(id.recordName) failed") }
        } catch { throw failure(error) }
    }

    private func updateOfferIndex(adding: ItemID?, removing: ItemID?) async throws {
        try await write(name: mapper.offerIndexRecordID.recordName, conflictIsSuccess: false) { base in
            var entries: Set<ItemID> = []
            var generation: UInt64 = 0
            if let base, case let .offerIndex(server)? = try? self.mapper.decode(base) {
                entries = Set(server.entryIDs)
                generation = server.generation
            }
            if let adding { entries.insert(adding) }
            if let removing { entries.remove(removing) }
            return try self.mapper.record(
                offerIndex: LibraryOfferIndex(
                    entryIDs: entries.sorted { $0.rawValue < $1.rawValue },
                    generation: generation &+ 1
                ),
                existing: base
            )
        }
    }
}

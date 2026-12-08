import CloudKit
import Foundation
import WiltedCloudKit
import WiltedDomain
import WiltedLibrary

// MARK: - Command records: one writer, records then indexes

/// What an intent or outcome record carries. Two requests for the same record name are the same
/// request only when their payloads are equal.
enum CommandPayload: Equatable, Sendable {
    case intent(LibraryIntent)
    case outcome(IntentOutcome)
}

/// A command record name under one account operation: a reset or an account change starts a new
/// generation, so a request never joins work begun under another.
struct CommandFlightKey: Hashable, Sendable {
    let generation: UInt64
    let owner: String?
    let name: String
}

/// The per-record answers of one batch, keyed by record name. A success carries the payload that
/// is now on the server: the request's own, or the first one when the server already held another.
typealias CommandResults = [String: Result<CommandPayload, Error>]
typealias CommandBatchTask = Task<Result<CommandResults, Error>, Never>

/// A batch that owns a record name. Identical requests wait for its answer instead of writing again.
struct CommandFlight {
    let id: UInt64
    let payload: CommandPayload
    let batch: CommandBatchTask
}

/// One command record and the index record that lists it.
struct CommandItem: Sendable {
    let name: String
    let payload: CommandPayload
    let recordID: CKRecord.ID
    let indexID: CKRecord.ID
    /// The device the index belongs to.
    let indexDevice: String
    /// What the index lists: the intent id.
    let listedID: String

    var isOutcome: Bool { if case .outcome = payload { true } else { false } }
}

/// The items listed by one index record, written together.
private struct CommandIndexGroup {
    let indexID: CKRecord.ID
    let device: String
    let isOutcome: Bool
    let items: [CommandItem]
}

/// What one pass over a batch has learned. A server reset starts a new pass.
private final class CommandPass {
    var results: CommandResults = [:]
    var clearance: SendClearance?
    var zoneEnsured = false
    let epoch: UInt64
    init(epoch: UInt64) { self.epoch = epoch }
}

extension CloudKitLibraryTransport {
    // MARK: Intents

    public func send(intent: LibraryIntent) async throws {
        guard let result = try await send(intents: [intent])[intent.id] else {
            throw LibraryTransportError.transport("intent \(intent.id) was not answered")
        }
        try result.get()
    }

    /// Writes the intents in two requests: the intent records, then this device's index naming only
    /// the ones confirmed saved, so an index entry never points at a missing record. An intent is
    /// immutable and created, never replaced; a copy already on the server is the same request.
    /// The result is keyed by intent id. Whole-batch failures (account change, hold, rate limit) throw.
    public func send(intents: [LibraryIntent]) async throws -> [String: Result<Void, Error>] {
        var failed: [String: Result<Void, Error>] = [:]
        var items: [CommandItem] = []
        for intent in intents where !items.contains(where: { $0.listedID == intent.id }) && failed[intent.id] == nil {
            if case .setNotebookEntry = intent.action, notebookCloudWriteMode == .localOnly {
                failed[intent.id] = .failure(LibraryTransportError.transport("Notebook CloudKit writes are disabled in this build"))
            } else if intent.deviceID != deviceID {
                failed[intent.id] = .failure(
                    LibraryTransportError.ownershipViolation("\(deviceID) may not write intents for \(intent.deviceID)"))
            } else {
                do {
                    let recordID = try mapper.recordID(intent: intent)
                    items.append(CommandItem(
                        name: recordID.recordName, payload: .intent(intent), recordID: recordID,
                        indexID: try mapper.recordID(intentIndexFor: deviceID), indexDevice: deviceID, listedID: intent.id))
                } catch { failed[intent.id] = .failure(error) }
            }
        }
        guard !items.isEmpty else { return failed }
        // The first write creates this device's index, so polling asks for it again.
        ownIntentIndexMissing = false
        let settled = try await settleCommands(items)
        var results = failed
        for item in items { results[item.listedID] = (settled[item.name] ?? Self.unanswered(item)).map { _ in () } }
        return results
    }

    // MARK: Outcomes

    /// Mac only. See `publishIntentOutcomes(_:)`.
    public func publishIntentOutcome(_ outcome: IntentOutcome) async throws {
        guard let result = try await publishIntentOutcomes([outcome])[outcome.intentID] else {
            throw LibraryTransportError.transport("outcome of \(outcome.intentID) was not answered")
        }
        try result.get()
    }

    /// Mac only. Writes the outcomes in two requests, like `send(intents:)`. An outcome is immutable:
    /// an answer already stored stays, and republishing after a restart only repairs the index.
    /// The result is keyed by intent id.
    public func publishIntentOutcomes(_ outcomes: [IntentOutcome]) async throws -> [String: Result<Void, Error>] {
        try await publishOutcomesKeepingFirst(outcomes).mapValues { $0.map { _ in () } }
    }

    /// `publishIntentOutcomes(_:)` reporting, for each intent id, the outcome that is on the server:
    /// the one given when it was written or already there, the first answer when it differs.
    public func publishOutcomesKeepingFirst(_ outcomes: [IntentOutcome]) async throws -> [String: Result<IntentOutcome, Error>] {
        try await CloudKitOperationContext.$caller.withValue(.poll) {
            guard isLibraryWriter else { throw LibraryTransportError.ownershipViolation("\(deviceID) may not write intent outcomes") }
            var failed: [String: Result<IntentOutcome, Error>] = [:]
            var items: [CommandItem] = []
            for outcome in outcomes where !items.contains(where: { $0.listedID == outcome.intentID }) && failed[outcome.intentID] == nil {
                do {
                    let recordID = try mapper.recordID(outcome: outcome)
                    items.append(CommandItem(
                        name: recordID.recordName, payload: .outcome(outcome), recordID: recordID,
                        indexID: try mapper.recordID(outcomeIndexFor: outcome.deviceID), indexDevice: outcome.deviceID,
                        listedID: outcome.intentID))
                } catch { failed[outcome.intentID] = .failure(error) }
            }
            guard !items.isEmpty else { return failed }
            let settled = try await settleCommands(items)
            var results = failed
            for item in items {
                results[item.listedID] = (settled[item.name] ?? Self.unanswered(item)).flatMap { stored -> Result<IntentOutcome, Error> in
                    if case let .outcome(outcome) = stored { return .success(outcome) }
                    return .failure(LibraryTransportError.transport("outcome \(item.name) settled as an intent"))
                }
                if case .success? = results[item.listedID], case let .outcome(outcome) = item.payload {
                    peers.note(device: outcome.deviceID)
                }
            }
            return results
        }
    }

    private static func unanswered(_ item: CommandItem) -> Result<CommandPayload, Error> {
        .failure(LibraryTransportError.transport("record \(item.name) was not answered"))
    }

    // MARK: In-flight map

    /// Reserves every name before the first await, then settles the batch. A name already in flight with
    /// an identical payload is joined; one with a different payload is written after it, so the first
    /// answer is the one the server keeps. A whole-batch failure of any batch this call depends on throws.
    private func settleCommands(_ items: [CommandItem]) async throws -> CommandResults {
        guard !quarantined else { throw CloudKitSyncError.quarantined }
        let generation = operationGenerationValue
        let owner = observedOwnerToken
        var owned: [CommandItem] = []
        var joined: [(name: String, batch: CommandBatchTask)] = []
        var predecessors: [CommandBatchTask] = []
        for item in items.sorted(by: { $0.name < $1.name }) {
            if let flight = commandFlights[CommandFlightKey(generation: generation, owner: owner, name: item.name)] {
                if flight.payload == item.payload {
                    joined.append((item.name, flight.batch))
                    continue
                }
                predecessors.append(flight.batch)
            }
            owned.append(item)
        }
        var results: CommandResults = [:]
        if !owned.isEmpty {
            let flightID = nextCommandFlightID
            nextCommandFlightID &+= 1
            let (batchItems, batchPredecessors) = (owned, predecessors)
            let batch = Task {
                await self.runCommandBatch(batchItems, flightID: flightID, after: batchPredecessors,
                                           generation: generation, owner: owner)
            }
            for item in owned {
                commandFlights[CommandFlightKey(generation: generation, owner: owner, name: item.name)] =
                    CommandFlight(id: flightID, payload: item.payload, batch: batch)
            }
            results = try await batch.value.get()
        }
        for (name, batch) in joined {
            results[name] = try await batch.value.get()[name]
        }
        return results
    }

    private func runCommandBatch(_ owned: [CommandItem], flightID: UInt64, after predecessors: [CommandBatchTask],
                                 generation: UInt64, owner: String?) async -> Result<CommandResults, Error> {
        for predecessor in predecessors { _ = await predecessor.value }
        let outcome: Result<CommandResults, Error>
        do { outcome = .success(try await settleOwned(owned, generation: generation, owner: owner)) }
        catch { outcome = .failure(failure(error)) }
        for item in owned {
            let key = CommandFlightKey(generation: generation, owner: owner, name: item.name)
            if commandFlights[key]?.id == flightID { commandFlights[key] = nil }
        }
        return outcome
    }

    /// Forgets what this device learned about command records: an account reset, a hold or a server
    /// reset leaves them unknown. Every batch begun before it fails with `superseded` instead of
    /// reporting results for a zone that is gone, and an identical request after it writes anew.
    func clearCommandState() {
        intentCache = [:]
        outcomeCache = [:]
        confirmedIndexIDs = [:]
        commandFlights = [:]
        commandEpoch &+= 1
    }

    // MARK: Settling

    private func settleOwned(_ owned: [CommandItem], generation: UInt64, owner: String?) async throws -> CommandResults {
        try verifyFetchContext(generation: generation, owner: owner)
        try await readStoredOutcomes(owned, generation: generation, owner: owner)
        await acquire()
        defer { release() }
        guard !quarantined else { throw CloudKitSyncError.quarantined }
        for _ in 1...2 {
            try verifyFetchContext(generation: generation, owner: owner)
            let pass = CommandPass(epoch: commandEpoch)
            if try await settlePass(owned, pass, generation: generation, owner: owner) { return pass.results }
        }
        throw LibraryTransportError.transport("the library zone went missing again while sending commands")
    }

    /// Outcomes this device has not seen are read first, in one request together with the indexes it
    /// has no copy of, so an answer already stored is kept and the index merges onto it at once.
    private func readStoredOutcomes(_ owned: [CommandItem], generation: UInt64, owner: String?) async throws {
        let cold = owned.filter { $0.isOutcome && outcomeCache[$0.name] == nil }
        guard !cold.isEmpty else { return }
        let indexes = Set(cold.map(\.indexID)).filter { serverRecords[$0.recordName] == nil }
        let ids = cold.map(\.recordID) + indexes.sorted { $0.recordName < $1.recordName }
        for record in try await fetchFenced(ids, generation: generation, owner: owner, epoch: commandEpoch) {
            if case let .outcome(stored)? = try? mapper.decode(record) { outcomeCache[record.recordID.recordName] = stored }
        }
    }

    /// A read whose answer is dropped when a reset ran during it: the account, owner and command epoch it
    /// began under must still hold, or the records belong to an account or zone that is gone.
    private func fetchFenced(_ ids: [CKRecord.ID], generation: UInt64, owner: String?, epoch: UInt64) async throws -> [CKRecord] {
        let found = try await fetchPresent(ids)
        try verifyFetchContext(generation: generation, owner: owner)
        guard commandEpoch == epoch else { throw LibraryTransportError.superseded }
        return found
    }

    /// Runs the records request, then the index request. Returns false when the server reported the zone
    /// missing and the caches were cleared, so the whole batch must be written again.
    private func settlePass(_ owned: [CommandItem], _ pass: CommandPass, generation: UInt64, owner: String?) async throws -> Bool {
        func checkpoint() throws {
            try verifyFetchContext(generation: generation, owner: owner)
            guard commandEpoch == pass.epoch else { throw LibraryTransportError.superseded }
        }
        func clearance() async throws -> SendClearance {
            if let held = pass.clearance { return held }
            let earned = try await confirmOwnerBeforeSend(generation: generation, owner: owner)
            pass.clearance = earned
            return earned
        }
        func ensureZone() async throws {
            guard !pass.zoneEnsured else { return }
            try await driver.ensureZone()
            pass.zoneEnsured = true
        }

        var toSave: [CommandItem] = []
        for item in owned {
            if let stored = storedCommand(item) { pass.results[item.name] = .success(stored) } else { toSave.append(item) }
        }
        if !toSave.isEmpty {
            var records: [CKRecord] = [], sent: [CommandItem] = []
            for item in toSave {
                do { records.append(try newRecord(item)); sent.append(item) } catch { pass.results[item.name] = .failure(error) }
            }
            if !records.isEmpty {
                try await ensureZone()
                try checkpoint()
                let acc = try await runSend(saves: records, deletes: [], clearance: try await clearance())
                if acc.zoneMissing { return false }
                try checkpoint()
                try settleSaved(sent, acc, pass)
            }
        }

        var groups = Dictionary(grouping: owned.filter { item in
            if case .success? = pass.results[item.name] { return !(confirmedIndexIDs[item.indexID.recordName]?.contains(item.listedID) ?? false) }
            return false
        }, by: \.indexID.recordName).values.map { items in
            CommandIndexGroup(indexID: items[0].indexID, device: items[0].indexDevice, isOutcome: items[0].isOutcome, items: items)
        }.sorted { $0.indexID.recordName < $1.indexID.recordName }
        // A device's first read of its own intent index: one fetch beats a create that is bound to conflict.
        if let own = groups.first(where: { !$0.isOutcome }), serverRecords[own.indexID.recordName] == nil, !ownIntentIndexMissing {
            _ = try await fetchFenced([own.indexID], generation: generation, owner: owner, epoch: pass.epoch)
        }
        // The index is merged onto the server copy after a conflict, once; a second conflict is left to the caller.
        for _ in 1...2 where !groups.isEmpty {
            try await ensureZone()
            try checkpoint()
            var records: [CKRecord] = [], merged: [String: Set<String>] = [:], sent: [CommandIndexGroup] = []
            for group in groups {
                do {
                    let (record, ids) = try indexRecord(group, base: serverRecords[group.indexID.recordName])
                    records.append(record)
                    merged[group.indexID.recordName] = ids
                    sent.append(group)
                } catch { fail(group, with: error, in: pass) }
            }
            guard !records.isEmpty else { return true }
            let acc = try await runSend(saves: records, deletes: [], clearance: try await clearance())
            if acc.zoneMissing { return false }
            try checkpoint()
            var conflicting: [CommandIndexGroup] = []
            for group in sent {
                let name = group.indexID.recordName
                if acc.saved[name] != nil {
                    confirmedIndexIDs[name, default: []].formUnion(merged[name] ?? [])
                } else if let failed = acc.failed[name], failed.disposition == .conflict, failed.server != nil {
                    conflicting.append(group)
                } else {
                    fail(group, with: recordFailure(name, acc.failed[name]?.disposition), in: pass)
                }
            }
            try escalatePressure(sent.map(\.indexID.recordName))
            groups = conflicting
        }
        for group in groups {
            fail(group, with: LibraryTransportError.transport("record \(group.indexID.recordName) was not acknowledged"), in: pass)
        }
        return true
    }

    /// The payload already on the server for this record, as far as this device knows.
    private func storedCommand(_ item: CommandItem) -> CommandPayload? {
        switch item.payload {
        case .intent: intentCache[item.name].map { .intent($0) }
        case .outcome: outcomeCache[item.name].map { .outcome($0) }
        }
    }

    private func remember(_ payload: CommandPayload, as name: String) {
        switch payload {
        case let .intent(intent): intentCache[name] = intent
        case let .outcome(outcome): outcomeCache[name] = outcome
        }
    }

    /// A command record is created, never updated, so a save never carries a server copy.
    private func newRecord(_ item: CommandItem) throws -> CKRecord {
        switch item.payload {
        case let .intent(intent): try mapper.record(intent: intent, existing: nil)
        case let .outcome(outcome): try mapper.record(outcome: outcome, existing: nil)
        }
    }

    /// Books the records request. A conflict keeps the server's copy, whether or not it equals ours.
    private func settleSaved(_ sent: [CommandItem], _ acc: LibrarySendAccumulator, _ pass: CommandPass) throws {
        for item in sent {
            if acc.saved[item.name] != nil {
                remember(item.payload, as: item.name)
                pass.results[item.name] = .success(item.payload)
            } else if let failed = acc.failed[item.name], failed.disposition == .conflict, let server = failed.server {
                pass.results[item.name] = keepServerCopy(item, server)
            } else {
                pass.results[item.name] = .failure(recordFailure(item.name, acc.failed[item.name]?.disposition))
            }
        }
        try escalatePressure(sent.map(\.name))
    }

    private func keepServerCopy(_ item: CommandItem, _ server: CKRecord) -> Result<CommandPayload, Error> {
        let stored: CommandPayload
        switch item.payload {
        case .intent:
            guard case let .intent(first)? = try? decodeTolerant(server) else {
                return .failure(LibraryTransportError.transport("the stored copy of \(item.name) cannot be read"))
            }
            stored = .intent(first)
        case .outcome:
            guard case let .outcome(first)? = try? mapper.decode(server) else {
                return .failure(LibraryTransportError.transport("the stored copy of \(item.name) cannot be read"))
            }
            stored = .outcome(first)
        }
        if stored != item.payload { log.notice("Keeping the stored \(item.name, privacy: .public); it differs from the one sent") }
        remember(stored, as: item.name)
        return .success(stored)
    }

    private func fail(_ group: CommandIndexGroup, with error: Error, in pass: CommandPass) {
        for item in group.items { pass.results[item.name] = .failure(error) }
    }

    private func recordFailure(_ name: String, _ disposition: LibraryFailureDisposition?) -> Error {
        if let error = sendRecordErrors[name] { return failure(error) }
        return LibraryTransportError.transport("save of \(name) failed: \(disposition?.rawValue ?? "not acknowledged")")
    }

    /// A rate limit, a busy zone or an account error on one record is a statement about the whole
    /// request, so it fails the batch and the shared gate sees it.
    private func escalatePressure(_ names: [String]) throws {
        for name in names {
            guard let error = sendRecordErrors[name] else { continue }
            if let code = (error as? CKError)?.code, [.requestRateLimited, .zoneBusy, .serviceUnavailable].contains(code) { throw error }
            if Self.isAccountError(error) { throw error }
        }
    }

    /// The index record naming `group`'s ids on top of what `base` (the server copy, when known) lists.
    private func indexRecord(_ group: CommandIndexGroup, base: CKRecord?) throws -> (CKRecord, Set<String>) {
        var ids = Set(group.items.map(\.listedID))
        if group.isOutcome {
            if let base, case let .outcomeIndex(server)? = try? mapper.decode(base) { ids.formUnion(server.intentIDs) }
            return (try mapper.record(outcomeIndex: IntentOutcomeIndex(deviceID: group.device, intentIDs: ids.sorted()), existing: base), ids)
        }
        if let base, case let .intentIndex(server)? = try? mapper.decode(base) { ids.formUnion(server.intentIDs) }
        return (try mapper.record(intentIndex: LibraryIntentIndex(deviceID: group.device, intentIDs: ids.sorted()), existing: base), ids)
    }
}

import CloudKit
import Foundation
import WiltedCloudKit
import WiltedLibrary

/// The transport's phone wake pacing state.
struct PhoneWakeState {
    /// Starts pending so a change written before the last quit still wakes the phone once.
    var pacer = PhoneWakePacer()
    /// True once this launch has read the existing wake record to learn its send time.
    var hasReadExisting = false
    /// True while a wake read or save is running, so two rounds never save at once.
    var isInFlight = false
    /// Maximum time one wake record read or save may run, injected shorter by tests.
    var requestTimeout: TimeInterval = SyncCadence.phoneWakeRequestTimeout
}

// MARK: - Phone wake record (one named record, raw write, no engine, no zone scan)

extension CloudKitLibraryTransport {
    /// Mac only. Saves the phone wake record when a phone-visible change is pending and at least
    /// `SyncCadence.phoneWakeMinimumSpacing` has passed since the last wake. On first use after
    /// launch it reads the existing wake record once so a recent wake from an earlier launch still
    /// paces the next one.
    ///
    /// The read and the save run outside the transport's serial gate, so a playing checkpoint never
    /// waits behind them. Each is abandoned after `SyncCadence.phoneWakeRequestTimeout`. A failed or
    /// abandoned save leaves the wake pending for a later round.
    public func sendPhoneWakeIfDue(now: Date) async throws {
        try await CloudKitOperationContext.$caller.withValue(.phoneWake) {
            try await performPhoneWake(now: now)
        }
    }

    private func performPhoneWake(now: Date) async throws {
        guard isLibraryWriter else { return }
        guard !phoneWake.isInFlight else { return }
        phoneWake.isInFlight = true
        defer { phoneWake.isInFlight = false }
        if !phoneWake.hasReadExisting {
            do {
                let existing = try await withPhoneWakeTimeout {
                    try await self.fetchLastPhoneWake()
                }
                if let existing { phoneWake.pacer.learnLastWake(at: existing) }
                phoneWake.hasReadExisting = true
            } catch {
                throw failure(error)
            }
        }
        guard phoneWake.pacer.isDue(at: now) else { return }
        do {
            try await withPhoneWakeTimeout {
                try await self.savePhoneWake(at: now)
            }
        } catch {
            throw failure(error)
        }
        phoneWake.pacer.recordWakeSent(at: now)
    }

    /// Shortens the wake request timeout for a test; production uses `SyncCadence.phoneWakeRequestTimeout`.
    func setPhoneWakeTimeout(_ timeout: TimeInterval) {
        phoneWake.requestTimeout = timeout
    }

    // MARK: Change hooks

    /// Notes a pending phone wake after an engine send when it saved or deleted a record the phone reads.
    func notePhoneWake(saved records: [CKRecord], deleted ids: [CKRecord.ID], result: LibrarySendAccumulator) {
        guard isLibraryWriter else { return }
        let savedOne = records.contains { record in
            let name = record.recordID.recordName
            guard result.saved[name] != nil, record.recordID.zoneID == mapper.zoneID,
                  let type = LibraryRecordType(rawValue: record.recordType) else { return false }
            return type.wakesPhone
        }
        let deletedOne = ids.contains { id in
            guard result.deleted.contains(id.recordName), id.zoneID == mapper.zoneID,
                  let type = LibraryRecordType.type(forRecordName: id.recordName) else { return false }
            return type.wakesPhone
        }
        if savedOne || deletedOne { phoneWake.pacer.recordChange() }
    }

    /// Notes a pending phone wake after a successful raw delete of a record the phone reads.
    func notePhoneWakeDeleted(_ id: CKRecord.ID) {
        guard isLibraryWriter, id.zoneID == mapper.zoneID,
              let type = LibraryRecordType.type(forRecordName: id.recordName), type.wakesPhone else { return }
        phoneWake.pacer.recordChange()
    }

    // MARK: Requests

    private func fetchLastPhoneWake() async throws -> Date? {
        let generation = operationGenerationValue
        let owner = observedOwnerToken
        let records = try await fetchPresent([mapper.phoneWakeRecordID])
        try verifyFetchContext(generation: generation, owner: owner)
        guard let record = records.first else { return nil }
        do {
            return try mapper.phoneWakeSentAt(from: record)
        } catch {
            log.notice("Ignoring an undecodable phone wake record")
            return nil
        }
    }

    /// Saves the wake record as one raw single-record write, through the same fresh owner
    /// confirmation as every other write.
    private func savePhoneWake(at date: Date) async throws {
        let generation = operationGenerationValue
        let owner = observedOwnerToken
        try verifyFetchContext(generation: generation, owner: owner)
        let clearance = try await confirmOwnerBeforeSend(generation: generation, owner: owner)
        try Task.checkCancellation()
        try await driver.ensureZone()
        try Task.checkCancellation()
        try requireClearance(clearance)
        let record = try mapper.record(phoneWakeAt: date)
        try await driver.saveRecordRaw(record) { _ in }
        try verifyFetchContext(generation: generation, owner: owner)
    }

    // MARK: Timeout

    /// Runs `operation` and abandons it after the wake request timeout. The abandoned task is
    /// cancelled but never awaited, so a driver that never returns cannot hold the caller.
    private func withPhoneWakeTimeout<Value: Sendable>(
        _ operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let timeout = max(0, phoneWake.requestTimeout)
        let race = PhoneWakeRace<Value>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.install(continuation)
                let work = Task {
                    do { race.finish(.success(try await operation())) }
                    catch { race.finish(.failure(error)) }
                }
                let timer = Task {
                    do { try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)) }
                    catch { return }
                    race.finish(.failure(LibraryTransportError.transport("phone wake request timed out")))
                    work.cancel()
                }
                race.setTasks(work: work, timer: timer)
            }
        } onCancel: {
            race.finish(.failure(CancellationError()))
        }
    }
}

/// First result wins for one timeout race, so the continuation resumes exactly once.
private final class PhoneWakeRace<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var pending: Result<Value, Error>?
    private var finished = false
    private var work: Task<Void, Never>?
    private var timer: Task<Void, Never>?

    func install(_ continuation: CheckedContinuation<Value, Error>) {
        let result: Result<Value, Error>? = lock.withLock {
            if let pending {
                self.pending = nil
                return pending
            }
            if !finished { self.continuation = continuation }
            return nil
        }
        if let result { continuation.resume(with: result) }
    }

    func setTasks(work: Task<Void, Never>, timer: Task<Void, Never>) {
        let cancelNow: Bool = lock.withLock {
            guard !finished else { return true }
            self.work = work
            self.timer = timer
            return false
        }
        if cancelNow {
            work.cancel()
            timer.cancel()
        }
    }

    func finish(_ result: Result<Value, Error>) {
        let outcome: (continuation: CheckedContinuation<Value, Error>?, work: Task<Void, Never>?, timer: Task<Void, Never>?)
        outcome = lock.withLock {
            guard !finished else { return (nil, nil, nil) }
            finished = true
            let current = self.continuation
            self.continuation = nil
            let work = self.work
            let timer = self.timer
            self.work = nil
            self.timer = nil
            if current == nil { pending = result }
            return (current, work, timer)
        }
        outcome.work?.cancel()
        outcome.timer?.cancel()
        outcome.continuation?.resume(with: result)
    }
}

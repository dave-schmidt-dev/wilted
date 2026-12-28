import CloudKit
import Foundation
import WiltedCloudKit
import WiltedLibrary

/// One line of counts for the wake-subscription report. Contains no record names, account values or
/// subscription identifiers.
extension PhoneWakeSubscriptionReport {
    var summaryLine: String {
        "phone wake subscription: kept=\(kept) removedDatabase=\(removedDatabase) "
            + "leftZone=\(leftZone) leftQuery=\(leftQuery) refiltered=\(refiltered)"
    }
}

/// The transport's wake-subscription state for one launch.
struct PhoneWakeSubscriptionState {
    /// True after one pass succeeded, so later rounds issue no further subscription request.
    var completed = false
    /// True while a pass is running, so two rounds never run one at once.
    var isInFlight = false
    /// Maximum time the owner confirmation and subscription requests may run, injected shorter by tests.
    var requestTimeout: TimeInterval = SyncCadence.phoneWakeSubscriptionTimeout
    /// The last failure shown in the log, so the same failure is logged once until a success.
    var lastLoggedFailure: String?
    /// Failure lines written to the log (observed by tests).
    var failureLogCount = 0
}

// MARK: - The one wake-record subscription

extension CloudKitLibraryTransport {
    /// Ensures this device keeps exactly one database subscription, limited to the wake record type,
    /// and reports the counts. Does nothing while no account owner has been observed; otherwise it
    /// confirms the owner with a fresh lookup and re-checks that clearance before each request.
    ///
    /// Runs outside the transport's serial gate and is abandoned after
    /// `SyncCadence.phoneWakeSubscriptionTimeout`, so a slow or hanging subscription request never delays a
    /// playing checkpoint. At most one pass runs at a time, and after one succeeds this launch issues
    /// no further request. Returns true once the subscription is ensured for this launch.
    @discardableResult
    public func ensurePhoneWakeSubscription() async -> Bool {
        guard let store = subscriptionStore else { return true }
        if phoneWakeSubscription.completed { return true }
        guard observedOwnerToken != nil else { return false }
        guard !phoneWakeSubscription.isInFlight else { return false }
        phoneWakeSubscription.isInFlight = true
        defer { phoneWakeSubscription.isInFlight = false }
        do {
            let report = try await withPhoneWakeSubscriptionTimeout {
                let clearance = try await self.confirmOwnerForRawWrite()
                return try await PhoneWakeSubscription.ensure(store: store) {
                    try await self.requireSubscriptionClearance(clearance)
                    try Task.checkCancellation()
                }
            }
            phoneWakeSubscription.completed = true
            phoneWakeSubscription.lastLoggedFailure = nil
            let line = report.summaryLine
            log.notice("\(line, privacy: .public)")
            counters.appendArchive(line, at: clock())
            return true
        } catch {
            logPhoneWakeSubscriptionFailure(error)
            return false
        }
    }

    /// Shortens the wake-subscription request timeout for a test; production uses
    /// `SyncCadence.phoneWakeSubscriptionTimeout`.
    func setPhoneWakeSubscriptionTimeout(_ timeout: TimeInterval) {
        phoneWakeSubscription.requestTimeout = timeout
    }

    /// Synchronous, request-free clearance re-check run before each subscription request.
    private func requireSubscriptionClearance(_ clearance: SendClearance) throws {
        try requireClearance(clearance)
    }

    /// Logs one line per distinct failure until a success. The line has fixed categories and a
    /// bounded CloudKit code only, never a record name, account value or subscription identifier.
    private func logPhoneWakeSubscriptionFailure(_ error: Error) {
        let mapped = failure(error)
        let key = String(describing: mapped)
        guard key != phoneWakeSubscription.lastLoggedFailure else { return }
        phoneWakeSubscription.lastLoggedFailure = key
        phoneWakeSubscription.failureLogCount += 1
        log.error("Phone wake subscription failed \(Self.safeSubscriptionFailure(error), privacy: .public)")
    }

    static func safeSubscriptionFailure(_ error: Error) -> String {
        if error is CancellationError { return "category=cancelled" }
        if let cloudError = error as? CKError {
            guard cloudError.code != .operationCancelled else { return "category=cancelled" }
            return "category=cloudkit code=\(cloudError.code.rawValue)"
        }
        if let transportError = error as? LibraryTransportError {
            switch transportError {
            case .staleStagedBatch: return "category=transport.staleBatch"
            case .superseded: return "category=transport.superseded"
            case .sendBlockedByConflicts: return "category=transport.conflicts"
            case .notebookTombstoneResurrection: return "category=transport.tombstone"
            case .ownershipViolation: return "category=transport.ownership"
            case .transport: return "category=transport.failure"
            }
        }
        if let syncError = error as? CloudKitSyncError {
            switch syncError {
            case let .cloudKit(code, _):
                guard (-1_000_000...1_000_000).contains(code) else { return "category=mapped code=unknown" }
                return "category=mapped code=\(code)"
            case .accountChanged, .quarantined: return "category=ownerVerification"
            case .cancelled: return "category=cancelled"
            case .serverRecordChanged: return "category=cloudkit.conflict"
            case .stateCorrupt: return "category=localState.corrupt"
            case .operationInProgress: return "category=transport.inProgress"
            case .invalidRecordIdentity: return "category=mapper.invalidRecordIdentity"
            case .invalidZone: return "category=mapper.invalidZone"
            case .unsupportedRecordType: return "category=mapper.unsupportedRecordType"
            case .missingField: return "category=mapper.missingField"
            case .invalidField: return "category=mapper.invalidField"
            case .assetUnavailable: return "category=media.assetUnavailable"
            case .assetCopyFailed: return "category=media.assetCopyFailed"
            }
        }
        return "category=other"
    }

    /// Runs `operation` and abandons it after the subscription request timeout. The abandoned task
    /// is cancelled but never awaited, so a store that never returns cannot hold the caller.
    private func withPhoneWakeSubscriptionTimeout<Value: Sendable>(
        _ operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let timeout = max(0, phoneWakeSubscription.requestTimeout)
        let race = PhoneWakeSubscriptionRace<Value>()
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
                    race.finish(.failure(LibraryTransportError.transport("phone wake subscription request timed out")))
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
private final class PhoneWakeSubscriptionRace<Value: Sendable>: @unchecked Sendable {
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
        let outcome = lock.withLock { () -> (
            continuation: CheckedContinuation<Value, Error>?, work: Task<Void, Never>?, timer: Task<Void, Never>?
        ) in
            guard !finished else { return (nil, nil, nil) }
            finished = true
            let current = continuation
            continuation = nil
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

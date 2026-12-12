import CloudKit
import Foundation
import WiltedCloudKit
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltedCloudKitLibrary

final class CloudKitSendDiagnosticsTests: XCTestCase {
    private let zone = CKRecordZone.ID(zoneName: "diagnostics", ownerName: CKCurrentUserDefaultName)

    func testThrownPartialKeepsRootAndNestedTypedCausesWithoutPrivateValues() throws {
        let name = "private-record-sentinel"
        let description = "private-error-description-sentinel"
        let rateLimited = CKError(.requestRateLimited, userInfo: [
            CKErrorRetryAfterKey: NSNumber(value: 45.2), NSLocalizedDescriptionKey: description,
        ])
        let conflict = CKError(.serverRecordChanged, userInfo: [NSLocalizedDescriptionKey: description])
        let nested = CKError(.partialFailure, userInfo: [
            CKPartialErrorsByItemIDKey: [CKRecord.ID(recordName: name, zoneID: zone): conflict],
        ])
        let outer = CKError(.partialFailure, userInfo: [
            CKPartialErrorsByItemIDKey: [
                CKRecord.ID(recordName: "another-private-record", zoneID: zone): rateLimited,
                CKRecord.ID(recordName: name, zoneID: zone): nested,
            ],
        ])

        let summary = CloudKitSendDiagnostics.thrownSummary(
            outer, operation: .atomic, caller: .publication, queuedHint: 2
        )

        XCTAssertTrue(summary.contains("op=atomic"), summary)
        XCTAssertTrue(summary.contains("callerHint=publication"), summary)
        XCTAssertTrue(summary.contains("queuedHint=2"), summary)
        XCTAssertTrue(summary.contains("outer=2x1"), summary)
        XCTAssertTrue(summary.contains("causes=14x1,7x1"), summary)
        XCTAssertTrue(summary.contains("details=present"), summary)
        XCTAssertTrue(summary.contains("retryAfterSeconds=46"), summary)
        XCTAssertFalse(summary.contains(name), summary)
        XCTAssertFalse(summary.contains(description), summary)
    }

    func testMissingPartialDetailsRemainExplicitAndDoNotInventCause() throws {
        let error = CKError(.partialFailure, userInfo: [NSLocalizedDescriptionKey: "secret"])
        let summary = CloudKitSendDiagnostics.thrownSummary(error, operation: .normal, caller: .poll, queuedHint: 1)

        XCTAssertTrue(summary.contains("outer=2x1"), summary)
        XCTAssertTrue(summary.contains("causes=none"), summary)
        XCTAssertTrue(summary.contains("details=missing"), summary)
        XCTAssertFalse(summary.contains("secret"), summary)
    }

    func testOneHundredFiftyItemPartialStaysBoundedAndFindsBothCauses() throws {
        var partials: [CKRecord.ID: CKError] = [:]
        for index in 0..<150 {
            let code: CKError.Code = index == 149 ? .serverRecordChanged : .batchRequestFailed
            partials[CKRecord.ID(recordName: "fixture-\(index)", zoneID: zone)] = CKError(code)
        }
        let error = CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: partials])
        let summary = CloudKitSendDiagnostics.thrownSummary(error, operation: .atomic, caller: .poll, queuedHint: 150)

        XCTAssertTrue(summary.contains("outer=2x1"), summary)
        XCTAssertTrue(summary.contains("causes=14x1"), summary)
        XCTAssertTrue(summary.contains("batch=22x149"), summary)
        XCTAssertTrue(summary.contains("details=present"), summary)
        XCTAssertLessThanOrEqual(summary.utf8.count, 560)
        XCTAssertFalse(summary.contains("fixture-"), summary)
    }

    func testNestedTraversalReportsTruncationWithinSharedBudget() throws {
        var partials: [CKRecord.ID: CKError] = [:]
        for index in 0..<600 {
            partials[CKRecord.ID(recordName: "fixture-\(index)", zoneID: zone)] = CKError(.serviceUnavailable)
        }
        let error = CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: partials])
        let summary = CloudKitSendDiagnostics.thrownSummary(error, operation: .normal, caller: .poll, queuedHint: 1)

        XCTAssertTrue(summary.contains("outer=2x1"), summary)
        XCTAssertTrue(summary.contains("causes=6x"), summary)
        XCTAssertTrue(summary.contains("details=present+truncated"), summary)
        XCTAssertLessThanOrEqual(summary.utf8.count, 560)
    }

    func testBatchRequestFailedIsSeparatedFromPrimaryCauses() throws {
        let error = CKError(.partialFailure, userInfo: [
            CKPartialErrorsByItemIDKey: [
                CKRecord.ID(recordName: "batch", zoneID: zone): CKError(.batchRequestFailed),
                CKRecord.ID(recordName: "primary", zoneID: zone): CKError(.serviceUnavailable),
            ],
        ])
        let summary = CloudKitSendDiagnostics.thrownSummary(error, operation: .atomic, caller: .poll, queuedHint: 2)

        XCTAssertTrue(summary.contains("causes=6x1"), summary)
        XCTAssertTrue(summary.contains("batch=22x1"), summary)
        XCTAssertFalse(summary.contains("details=missing"), summary)
    }

    func testUnrelatedErrorAndOpaqueNestedValueUseFixedUnknownLabels() throws {
        let opaque = NSError(domain: "private-domain-sentinel", code: 777,
                             userInfo: [NSLocalizedDescriptionKey: "private-description-sentinel"])
        let partial = CKError(.partialFailure, userInfo: [
            CKPartialErrorsByItemIDKey: [CKRecord.ID(recordName: "private-id", zoneID: zone): opaque],
        ])
        let summary = CloudKitSendDiagnostics.thrownSummary(partial, operation: .normal, caller: .scan, queuedHint: 1)
        let other = CloudKitSendDiagnostics.thrownSummary(opaque, operation: .normal, caller: .scan, queuedHint: 0)

        XCTAssertTrue(summary.contains("outer=2x1"), summary)
        XCTAssertTrue(summary.contains("unknown=1"), summary)
        XCTAssertTrue(other.contains("outer=otherx1"), other)
        XCTAssertTrue(other.contains("causes=none"), other)
        XCTAssertTrue(other.contains("unknown=1"), other)
        for text in [summary, other] {
            XCTAssertFalse(text.contains("private-domain-sentinel"), text)
            XCTAssertFalse(text.contains("private-description-sentinel"), text)
            XCTAssertFalse(text.contains("private-id"), text)
        }
    }

    func testEventGroupsByActionAndAllowlistedTypeAndSkipsMissingDeletes() throws {
        let record = CKRecord(recordType: LibraryRecordType.entry.rawValue,
                              recordID: CKRecord.ID(recordName: "private-save-id", zoneID: zone))
        let saveError = CKError(.serverRecordChanged, userInfo: [NSLocalizedDescriptionKey: "secret-save"])
        let missing = CKRecord.ID(recordName: "private-delete-id", zoneID: zone)
        let actual = CKRecord.ID(recordName: "private-other-id", zoneID: zone)
        let summary = CloudKitSendDiagnostics.eventSummary(
            failedSaves: [CloudKitRecordFailure(record: record, error: saveError)],
            failedDeletes: [missing: CKError(.unknownItem), actual: CKError(.requestRateLimited)]
        )
        let missingOnly = CloudKitSendDiagnostics.eventSummary(
            failedSaves: [], failedDeletes: [missing: CKError(.unknownItem)]
        )

        let rendered = try XCTUnwrap(summary)
        XCTAssertTrue(rendered.contains("outer=14x1,7x1"), rendered)
        XCTAssertTrue(rendered.contains("delete.unknown.code=7x1"), rendered)
        XCTAssertTrue(rendered.contains("save.LibraryEntryRecord.code=14x1"), rendered)
        XCTAssertFalse(rendered.contains("unknownItem"), rendered)
        XCTAssertFalse(rendered.contains("private-"), rendered)
        XCTAssertNil(missingOnly)
    }

    func testLargeEventRetainsCauseAndBoundedDetails() throws {
        let saves = (0..<150).map { index in
            let record = CKRecord(recordType: LibraryRecordType.slot.rawValue,
                                  recordID: CKRecord.ID(recordName: "private-\(index)", zoneID: zone))
            return CloudKitRecordFailure(record: record, error: CKError(index == 149 ? .serverRecordChanged : .batchRequestFailed))
        }
        let summary = try XCTUnwrap(CloudKitSendDiagnostics.eventSummary(failedSaves: saves, failedDeletes: [:]))

        XCTAssertTrue(summary.contains("failed=150"), summary)
        XCTAssertTrue(summary.contains("outer=14x1,22x149"), summary)
        XCTAssertTrue(summary.contains("save.QueueSlotRecord.code=14x1"), summary)
        XCTAssertTrue(summary.contains("batch=22x149"), summary)
        XCTAssertLessThanOrEqual(summary.utf8.count, 560)
        XCTAssertFalse(summary.contains("private-"), summary)
    }

    func testOutputCapIsExplicitForManyAllowlistedGroups() throws {
        let saves = (0..<150).map { index in
            let type = LibraryRecordType.allCases[index % LibraryRecordType.allCases.count]
            let record = CKRecord(recordType: type.rawValue,
                                  recordID: CKRecord.ID(recordName: "private-\(index)", zoneID: zone))
            let codes: [CKError.Code] = [.requestRateLimited, .serverRecordChanged, .serviceUnavailable,
                                         .zoneBusy, .permissionFailure, .networkFailure, .quotaExceeded]
            return CloudKitRecordFailure(record: record, error: CKError(codes[index % codes.count]))
        }
        let summary = try XCTUnwrap(CloudKitSendDiagnostics.eventSummary(failedSaves: saves, failedDeletes: [:]))

        XCTAssertTrue(summary.contains("outer="), summary)
        XCTAssertTrue(summary.contains("details=truncated") || summary.contains("groups=truncated"), summary)
        XCTAssertLessThanOrEqual(summary.utf8.count, 560)
    }

    func testOversizedEventUsesLowerBoundAndMissingOnlyDeletesStaySilent() throws {
        let saves = (0..<600).map { index in
            let record = CKRecord(recordType: LibraryRecordType.slot.rawValue,
                                  recordID: CKRecord.ID(recordName: "private-save-\(index)", zoneID: zone))
            return CloudKitRecordFailure(record: record, error: CKError(.serviceUnavailable))
        }
        let missing = (0..<600).reduce(into: [CKRecord.ID: CKError]()) { deletes, index in
            deletes[CKRecord.ID(recordName: "private-missing-\(index)", zoneID: zone)] = CKError(.unknownItem)
        }
        let lateDelete = CKRecord.ID(recordName: "private-late-delete", zoneID: zone)
        let lateDeleteSummary = try XCTUnwrap(CloudKitSendDiagnostics.eventSummary(
            failedSaves: [], failedDeletes: missing.merging([lateDelete: CKError(.requestRateLimited)]) { first, _ in first }
        ))
        let missingOnly = CloudKitSendDiagnostics.eventSummary(failedSaves: [], failedDeletes: missing)
        let allRealDeletes = (0..<600).reduce(into: [CKRecord.ID: CKError]()) { deletes, index in
            deletes[CKRecord.ID(recordName: "private-real-delete-\(index)", zoneID: zone)] = CKError(.requestRateLimited)
        }
        let clippedDeletes = try XCTUnwrap(CloudKitSendDiagnostics.eventSummary(failedSaves: [], failedDeletes: allRealDeletes))
        let sampledMixed = try XCTUnwrap(CloudKitSendDiagnostics.eventSummary(
            failedSaves: saves, failedDeletes: [lateDelete: CKError(.requestRateLimited)]
        ))

        XCTAssertTrue(lateDeleteSummary.contains("failed=1"), lateDeleteSummary)
        XCTAssertTrue(lateDeleteSummary.contains("causes=7x1"), lateDeleteSummary)
        XCTAssertFalse(lateDeleteSummary.contains("truncated"), lateDeleteSummary)
        XCTAssertTrue(clippedDeletes.contains("failed=512+"), clippedDeletes)
        XCTAssertTrue(clippedDeletes.contains("causes=7x512"), clippedDeletes)
        XCTAssertTrue(clippedDeletes.contains("details=truncated"), clippedDeletes)
        XCTAssertTrue(sampledMixed.contains("failed=513+"), sampledMixed)
        XCTAssertTrue(sampledMixed.contains("outer=6x512,7x1"), sampledMixed)
        XCTAssertTrue(sampledMixed.contains("details=truncated"), sampledMixed)
        for summary in [lateDeleteSummary, clippedDeletes, sampledMixed] {
            XCTAssertLessThanOrEqual(summary.utf8.count, 560)
        }
        XCTAssertNil(missingOnly)
    }

    func testNestedEventDetailTruncationKeepsExactRecordCount() throws {
        let partials = (0..<600).reduce(into: [CKRecord.ID: CKError]()) { errors, index in
            errors[CKRecord.ID(recordName: "private-nested-\(index)", zoneID: zone)] = CKError(.serviceUnavailable)
        }
        let partial = CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: partials])
        let record = CKRecord(recordType: LibraryRecordType.entry.rawValue,
                              recordID: CKRecord.ID(recordName: "private-entry", zoneID: zone))
        let summary = try XCTUnwrap(CloudKitSendDiagnostics.eventSummary(
            failedSaves: [CloudKitRecordFailure(record: record, error: partial)], failedDeletes: [:]
        ))

        XCTAssertTrue(summary.contains("failed=1"), summary)
        XCTAssertFalse(summary.contains("failed=1+"), summary)
        XCTAssertTrue(summary.contains("details=present+truncated"), summary)
    }

    func testRepeatedSummariesAreSuppressedPerTypedSourceAndCountedOnRecovery() throws {
        let clock = DiagnosticsTestClock()
        let suppression = CloudKitSendDiagnostics.Suppression(cooldown: 120, now: { clock.current })
        let first = "source=thrown op=normal callerHint=publication queuedHint=2 cause=7 retryAfterSeconds=45"
        let latest = "source=thrown op=normal callerHint=scan queuedHint=9 cause=7 retryAfterSeconds=120"

        XCTAssertEqual(suppression.record(first, source: .thrown), first)
        XCTAssertNil(suppression.record(latest, source: .thrown))
        XCTAssertEqual(suppression.record("source=event op=sent cause=7", source: .event),
                       "source=event op=sent cause=7")
        clock.advance(121)
        XCTAssertEqual(suppression.record(latest, source: .thrown), latest + " repeats=1")
        XCTAssertEqual(suppression.record("source=thrown op=normal cause=14", source: .thrown),
                       "source=thrown op=normal cause=14")
    }

    func testArbitraryOutputClippingUsesGenericTruncationMarker() throws {
        let rendered = CloudKitSendDiagnostics.bounded("arbitrary " + String(repeating: "x", count: 1_000))

        XCTAssertLessThanOrEqual(rendered.utf8.count, 600)
        XCTAssertTrue(rendered.hasSuffix("truncated=true"), rendered)
        XCTAssertFalse(rendered.contains("groups=truncated"), rendered)

        let clock = DiagnosticsTestClock()
        let suppression = CloudKitSendDiagnostics.Suppression(cooldown: 120, now: { clock.current })
        let clippedSummary = CloudKitSendDiagnostics.bounded(String(repeating: "x", count: 1_000), limit: 560)
        XCTAssertEqual(suppression.record(clippedSummary, source: .event), clippedSummary)
        XCTAssertNil(suppression.record(clippedSummary, source: .event))
        clock.advance(121)
        let repeated = try XCTUnwrap(suppression.record(clippedSummary, source: .event))
        XCTAssertLessThanOrEqual(repeated.utf8.count, 600)
        XCTAssertTrue(repeated.contains("repeats=1"))
        XCTAssertTrue(repeated.contains("truncated=true"))
    }

    func testCountedNormalAndAtomicSendHooksLogBeforeRethrowingWithoutChangingCounts() async throws {
        let clock = DiagnosticsTestClock()
        let capture = DiagnosticsLogCapture()
        let suppression = CloudKitSendDiagnostics.Suppression(cooldown: 120, now: { clock.current }, observe: {
            capture.append($0)
        })
        let original = NSError(domain: "private-original-domain", code: 413,
                               userInfo: [NSLocalizedDescriptionKey: "private-original-description"])
        let inner = DiagnosticSendDriver(failure: original)
        let counters = CloudKitOperationCounters(startLoggingTask: false)
        let driver = CountingEngineDriver(inner: inner, counters: counters,
                                          sendDiagnosticSuppression: suppression)
        let id = CKRecord.ID(recordName: "private-queued-record", zoneID: zone)

        for index in 0..<4 {
            if index == 2 { clock.advance(121) }
            await driver.addPendingRecordZoneChanges([.saveRecord(id)])
            do {
                try await CloudKitOperationContext.$caller.withValue(.publication) {
                    if index == 3 {
                        try await driver.sendChangesAtomically(saves: [id], deletes: [])
                    } else {
                        try await driver.sendChanges()
                    }
                }
                XCTFail("send should throw the original error")
            } catch {
                XCTAssertTrue((error as NSError) === original)
            }
        }

        var messages = capture.messages
        XCTAssertEqual(messages.count, 3, messages.joined(separator: "\n"))
        let initial = try XCTUnwrap(messages.first)
        let recovered = try XCTUnwrap(messages.dropFirst().first)
        let atomic = try XCTUnwrap(messages.dropFirst(2).first)
        XCTAssertTrue(initial.contains("source=thrown op=normal"), initial)
        XCTAssertTrue(initial.contains("callerHint=publication queuedHint=1"), initial)
        XCTAssertTrue(recovered.contains("source=thrown op=normal"), recovered)
        XCTAssertTrue(recovered.contains("repeats=1"), recovered)
        XCTAssertTrue(atomic.contains("source=thrown op=atomic"), atomic)
        XCTAssertFalse(messages.joined().contains("private-"), messages.joined())
        XCTAssertFalse(messages.joined().contains("private-original"), messages.joined())
        XCTAssertLessThanOrEqual(messages.map(\.utf8.count).max() ?? 0, 600)

        await inner.setFailure(nil)
        await driver.addPendingRecordZoneChanges([.saveRecord(id)])
        try await CloudKitOperationContext.$caller.withValue(.publication) { try await driver.sendChanges() }
        messages = capture.messages
        XCTAssertEqual(messages.count, 3, "successful sends do not emit diagnostics")
        let counts = counters.summary()
        XCTAssertEqual(counts.totalRequests, 5)
        XCTAssertEqual(counts.totalRecordCount, 5)
        XCTAssertEqual(counts.count(for: .publication, result: .other), 4)
        XCTAssertEqual(counts.count(for: .publication, result: .ok), 1)
    }

    func testCancellationSendsSkipDiagnosticsButKeepCountersAndOriginalErrors() async throws {
        let capture = DiagnosticsLogCapture()
        let suppression = CloudKitSendDiagnostics.Suppression(observe: { capture.append($0) })
        let inner = DiagnosticSendDriver()
        let counters = CloudKitOperationCounters(startLoggingTask: false)
        let driver = CountingEngineDriver(inner: inner, counters: counters,
                                          sendDiagnosticSuppression: suppression)
        let id = CKRecord.ID(recordName: "private-cancelled-send", zoneID: zone)
        let failures: [any Error] = [
            CancellationError(), CKError(.operationCancelled), URLError(.cancelled), CloudKitSyncError.cancelled,
            NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError),
        ]

        for (index, failure) in failures.enumerated() {
            await inner.setFailure(failure)
            await driver.addPendingRecordZoneChanges([.saveRecord(id)])
            do {
                try await CloudKitOperationContext.$caller.withValue(.publication) {
                    if index == 0 { try await driver.sendChanges() }
                    else { try await driver.sendChangesAtomically(saves: [id], deletes: []) }
                }
                XCTFail("cancelled send should rethrow")
            } catch {
                if index == 0 { XCTAssertTrue(error is CancellationError) }
                else {
                    switch index {
                    case 1: XCTAssertEqual((error as? CKError)?.code, .operationCancelled)
                    case 2: XCTAssertEqual((error as? URLError)?.code, .cancelled)
                    case 3: XCTAssertEqual(error as? CloudKitSyncError, .cancelled)
                    case 4:
                        let bridged = error as NSError
                        XCTAssertEqual(bridged.domain, NSCocoaErrorDomain)
                        XCTAssertEqual(bridged.code, NSUserCancelledError)
                    default: XCTFail("unexpected cancellation fixture")
                    }
                }
            }
        }

        XCTAssertTrue(capture.messages.isEmpty)
        let counts = counters.summary()
        XCTAssertEqual(counts.totalRequests, failures.count)
        XCTAssertEqual(counts.totalRecordCount, failures.count)
        XCTAssertEqual(counts.count(for: .publication, result: .other), failures.count)
    }

    func testTransportEventHookLogsEventOnlyFailureWithoutCountingAThrownSend() async throws {
        let logged = expectation(description: "event failure reaches the diagnostic sink")
        let capture = DiagnosticsLogCapture { logged.fulfill() }
        let suppression = CloudKitSendDiagnostics.Suppression(observe: { capture.append($0) })
        let inner = DiagnosticSendDriver()
        let counters = CloudKitOperationCounters(startLoggingTask: false)
        let driver = CountingEngineDriver(inner: inner, counters: counters,
                                          sendDiagnosticSuppression: suppression)
        let outbox = CloudKitLibraryOutbox()
        let transport = try CloudKitLibraryTransport(
            deviceID: "mac", isLibraryWriter: true, driver: driver,
            driverFactory: { _ in driver }, outbox: outbox, counters: counters
        )
        let record = CKRecord(recordType: LibraryRecordType.entry.rawValue,
                              recordID: CKRecord.ID(recordName: "private-saved-id", zoneID: zone))
        let missingID = CKRecord.ID(recordName: "private-missing-delete", zoneID: zone)
        let deleteID = CKRecord.ID(recordName: "private-delete-id", zoneID: zone)
        await inner.emit(.sent(
            saved: [],
            failed: [CloudKitRecordFailure(record: record, error: CKError(.serverRecordChanged))],
            deleted: [],
            failedDeletes: [missingID: CKError(.unknownItem), deleteID: CKError(.requestRateLimited)]
        ))
        await fulfillment(of: [logged], timeout: 5)

        let messages = capture.messages
        XCTAssertEqual(messages.count, 1)
        let message = try XCTUnwrap(messages.first)
        XCTAssertTrue(message.contains("source=event op=sent failed=2"), message)
        XCTAssertTrue(message.contains("save.LibraryEntryRecord.code=14x1"), message)
        XCTAssertTrue(message.contains("delete.unknown.code=7x1"), message)
        XCTAssertFalse(message.contains("private-"), message)
        let counts = await transport.operationSummary()
        XCTAssertEqual(counts.totalRequests, 0, "a late event is reported without inventing a thrown operation")
        await inner.finish()
    }
}

private final class DiagnosticsTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0.0

    var current: TimeInterval { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
}

private final class DiagnosticsLogCapture: @unchecked Sendable {
    private let lock = NSLock()
    private let onAppend: (@Sendable () -> Void)?
    private var storage: [String] = []

    init(onAppend: (@Sendable () -> Void)? = nil) { self.onAppend = onAppend }

    func append(_ value: String) {
        lock.withLock { storage.append(value) }
        onAppend?()
    }

    var messages: [String] { lock.withLock { storage } }
}

private actor DiagnosticSendDriver: CloudKitEngineDriver {
    nonisolated let stream: AsyncStream<CloudKitEngineEvent>
    nonisolated let supportsAtomicSend = true
    private let continuation: AsyncStream<CloudKitEngineEvent>.Continuation
    private var failure: (any Error)?

    init(failure: (any Error)? = nil) {
        (stream, continuation) = AsyncStream<CloudKitEngineEvent>.makeStream()
        self.failure = failure
    }

    var events: AsyncStream<CloudKitEngineEvent> { get async { stream } }
    func setFailure(_ error: (any Error)?) { failure = error }
    func emit(_ event: CloudKitEngineEvent) { continuation.yield(event) }
    func finish() { continuation.finish() }
    func fetchChanges() async throws {}
    func sendChanges() async throws { if let failure { throw failure } }
    func sendChangesAtomically(saves: [CKRecord.ID], deletes: [CKRecord.ID]) async throws {
        if let failure { throw failure }
    }
    func addPendingRecordZoneChanges(_ changes: [CKSyncEngine.PendingRecordZoneChange]) async {}
    func cancelOperations() async {}
    nonisolated func isValidStateData(_ data: Data) -> Bool { true }
}

import CloudKit
import Foundation
import OSLog
import WiltedCloudKit

/// Bounded, data-free summaries for failed CKSyncEngine library sends.
enum CloudKitSendDiagnostics {
    enum Source: String, Sendable, Hashable { case thrown, event }
    enum Operation: String, Sendable { case normal, atomic }
    enum Action: String, Sendable { case save, delete }

    private static let maximumDepth = 4
    private static let maximumDictionaryItems = 512
    private static let maximumVisitedNodes = 512
    private static let maximumEventRecords = 512
    private static let maximumRenderedBytes = 600
    private static let maximumSummaryBytes = 560
    private static let maximumRetryAfter = 86_400.0

    private struct Inspection {
        var outer: [String: Int] = [:]
        var causes: [Int: Int] = [:]
        var batches: [Int: Int] = [:]
        var unknown = 0
        var detailFlags: Set<String> = []
        var retryAfter: Int?
        var truncated = false

        mutating func visit(budget: inout Int) -> Bool {
            guard budget > 0 else {
                truncated = true
                return false
            }
            budget -= 1
            return true
        }
    }

    private struct EventGroup: Hashable {
        var action: Action
        var type: String
        var code: String
    }

    /// Summarizes an original engine error before the mapper discards CloudKit details.
    static func thrownSummary(_ error: Error, operation: Operation, caller: CloudKitOperationCaller,
                              queuedHint: Int) -> String {
        var inspected = Inspection()
        var budget = maximumVisitedNodes
        inspect(error, depth: 0, isRoot: true, budget: &budget, into: &inspected)
        let callerHint = CloudKitOperationCaller.allCases.contains(caller) ? caller.rawValue : "unknown"
        let hint = min(max(queuedHint, 0), 1_000_000)
        return bounded("source=thrown op=\(operation.rawValue) callerHint=\(callerHint) queuedHint=\(hint) \(render(inspected))",
                       limit: maximumSummaryBytes)
    }

    /// Summarizes record failures without reading their identifiers or joining them to queued work.
    static func eventSummary(failedSaves: [CloudKitRecordFailure], failedDeletes: [CKRecord.ID: CKError]) -> String? {
        var groups: [EventGroup: Int] = [:]
        var outer: [String: Int] = [:]
        var causes: [Int: Int] = [:]
        var batches: [Int: Int] = [:]
        var details: Set<String> = []
        var retryAfter: Int?
        var unknown = 0
        var nestedTruncated = false
        var eventTruncated = failedSaves.count > maximumEventRecords
        var budget = maximumVisitedNodes

        func merge(_ error: Error, action: Action, recordType: String?) {
            var inspected = Inspection()
            if let cloudError = error as? CKError {
                outer[String(cloudError.code.rawValue), default: 0] += 1
            } else {
                outer["other", default: 0] += 1
            }
            inspect(error, depth: 0, isRoot: false, budget: &budget, into: &inspected)
            for (code, count) in inspected.causes {
                causes[code, default: 0] += count
                let type = recordType.flatMap { LibraryRecordType(rawValue: $0)?.rawValue } ?? "unknown"
                groups[EventGroup(action: action, type: type, code: String(code)), default: 0] += count
            }
            if inspected.unknown > 0 {
                let type = recordType.flatMap { LibraryRecordType(rawValue: $0)?.rawValue } ?? "unknown"
                groups[EventGroup(action: action, type: type, code: "unknown"), default: 0] += inspected.unknown
                unknown += inspected.unknown
            }
            for (code, count) in inspected.batches { batches[code, default: 0] += count }
            details.formUnion(inspected.detailFlags)
            if let next = inspected.retryAfter { retryAfter = max(retryAfter ?? next, next) }
            nestedTruncated = nestedTruncated || inspected.truncated
            if inspected.truncated { details.insert("truncated") }
        }

        let sampledSaves = failedSaves.prefix(maximumEventRecords)
        var sampledDeletes: [CKError] = []
        for error in failedDeletes.values {
            guard error.code != .unknownItem else { continue }
            guard sampledDeletes.count < maximumEventRecords else { eventTruncated = true; break }
            sampledDeletes.append(error)
        }
        guard !sampledSaves.isEmpty || !sampledDeletes.isEmpty else { return nil }

        for failure in sampledSaves {
            merge(failure.error, action: .save, recordType: failure.record.recordType)
        }
        for error in sampledDeletes {
            merge(error, action: .delete, recordType: nil)
        }
        if eventTruncated { details.insert("truncated") }

        let renderedGroups = groups.sorted { lhs, rhs in
            let a = "\(lhs.key.action.rawValue)|\(lhs.key.type)|\(lhs.key.code)"
            let b = "\(rhs.key.action.rawValue)|\(rhs.key.type)|\(rhs.key.code)"
            return a < b
        }.map { "\($0.key.action.rawValue).\($0.key.type).code=\($0.key.code)x\($0.value)" }
        let inspection = Inspection(outer: outer, causes: causes, batches: batches, unknown: unknown,
                                    detailFlags: details, retryAfter: retryAfter,
                                    truncated: eventTruncated || nestedTruncated)
        let sampledFailureCount = sampledSaves.count + sampledDeletes.count
        let failureCount = eventTruncated ? "\(sampledFailureCount)+" : String(sampledFailureCount)
        let prefix = "source=event op=sent failed=\(failureCount) \(render(inspection)) groups="
        var shownGroups: [String] = []
        var omittedGroups = false
        for group in renderedGroups {
            let candidate = (shownGroups + [group]).joined(separator: ",")
            let suffix = " groups=truncated"
            let remainingBytes = maximumSummaryBytes - prefix.utf8.count - candidate.utf8.count
            guard remainingBytes >= 0 else { omittedGroups = true; break }
            if remainingBytes < suffix.utf8.count { omittedGroups = true; break }
            shownGroups.append(group)
        }
        if shownGroups.count < renderedGroups.count { omittedGroups = true }
        let suffix = omittedGroups ? " groups=truncated" : ""
        let groupText = shownGroups.isEmpty ? "none" : shownGroups.joined(separator: ",")
        return bounded(prefix + groupText + suffix, limit: maximumSummaryBytes)
    }

    /// Logs actual diagnostics and suppresses identical output for a short interval per source.
    static func log(_ summary: String, source: Source, logger: Logger, suppression: Suppression) {
        guard let rendered = suppression.record(bounded(summary, limit: maximumSummaryBytes), source: source) else { return }
        let compact = bounded(rendered)
        suppression.emit(compact, logger: logger)
    }

    /// Bounded duplicate state belongs to one driver or transport, not the process globally.
    final class Suppression: @unchecked Sendable {
        private struct Entry {
            var stableSummary: String
            var lastEmission: TimeInterval
            var repeats: Int
        }

        private let lock = NSLock()
        private let now: @Sendable () -> TimeInterval
        private let cooldown: TimeInterval
        private let observe: (@Sendable (String) -> Void)?
        private var entries: [Source: Entry] = [:]

        init(cooldown: TimeInterval = 120, now: @escaping @Sendable () -> TimeInterval = {
            ProcessInfo.processInfo.systemUptime
        }, observe: (@Sendable (String) -> Void)? = nil) {
            self.cooldown = max(0, cooldown.isFinite ? cooldown : 120)
            self.now = now
            self.observe = observe
        }

        func emit(_ summary: String, logger: Logger) {
            if let observe {
                observe("CloudKit send failed \(summary)")
            } else {
                logger.error("CloudKit send failed \(summary, privacy: .public)")
            }
        }

        func record(_ summary: String, source: Source) -> String? {
            let stableSummary = Self.stableSummary(summary)
            return lock.withLock {
                let instant = now()
                if var entry = entries[source], entry.stableSummary == stableSummary {
                    if instant - entry.lastEmission < cooldown {
                        entry.repeats = min(entry.repeats + 1, 999_999)
                        entries[source] = entry
                        return nil
                    }
                    let repeats = entry.repeats
                    entry.lastEmission = instant
                    entry.repeats = 0
                    entries[source] = entry
                    return summary + " repeats=\(repeats)"
                }
                entries[source] = Entry(stableSummary: stableSummary, lastEmission: instant, repeats: 0)
                return summary
            }
        }

        private static func stableSummary(_ summary: String) -> String {
            summary.split(separator: " ").filter { field in
                !field.hasPrefix("callerHint=") && !field.hasPrefix("queuedHint=") &&
                    !field.hasPrefix("retryAfterSeconds=")
            }.joined(separator: " ")
        }
    }

    private static func inspect(_ error: Error, depth: Int, isRoot: Bool,
                                budget: inout Int, into result: inout Inspection) {
        guard result.visit(budget: &budget) else {
            if isRoot { result.outer["unknown", default: 0] += 1 }
            return
        }
        guard let cloudError = error as? CKError else {
            if isRoot { result.outer["other", default: 0] += 1 }
            result.unknown += 1
            return
        }
        let code = cloudError.code.rawValue
        if isRoot { result.outer[String(code), default: 0] += 1 }
        if let retry = safeRetryAfter(cloudError.retryAfterSeconds) {
            result.retryAfter = max(result.retryAfter ?? retry, retry)
        }

        // CKError.batchRequestFailed is a batch-level collateral code, not the item map.
        if cloudError.code == .batchRequestFailed {
            result.batches[code, default: 0] += 1
            return
        }
        guard cloudError.code == .partialFailure else {
            result.causes[code, default: 0] += 1
            return
        }
        guard let partials = (cloudError.userInfo as NSDictionary?)?.object(forKey: CKPartialErrorsByItemIDKey) as? NSDictionary else {
            result.detailFlags.insert("missing")
            return
        }
        guard result.visit(budget: &budget) else { return }
        result.detailFlags.insert(partials.count == 0 ? "empty" : "present")
        guard depth < maximumDepth else {
            if partials.count > 0 { result.truncated = true; result.detailFlags.insert("truncated") }
            return
        }
        var visitedItems = 0
        for (_, value) in partials {
            guard visitedItems < maximumDictionaryItems, budget > 0 else {
                result.truncated = true
                result.detailFlags.insert("truncated")
                break
            }
            visitedItems += 1
            if let nested = value as? Error {
                inspect(nested, depth: depth + 1, isRoot: false, budget: &budget, into: &result)
            } else {
                guard result.visit(budget: &budget) else { break }
                result.unknown += 1
            }
        }
        if partials.count > maximumDictionaryItems {
            result.truncated = true
            result.detailFlags.insert("truncated")
        }
    }

    private static func render(_ value: Inspection) -> String {
        func counts(_ values: [String: Int], limit: Int) -> (String, Bool) {
            let sorted = values.sorted { $0.key < $1.key }
            let shown = sorted.prefix(limit).map { "\($0.key)x\($0.value)" }.joined(separator: ",")
            let omitted = sorted.count - min(limit, sorted.count)
            return (omitted == 0 ? shown : shown + ",more=\(omitted)", omitted > 0)
        }
        let outerCounts = counts(value.outer, limit: 12)
        let causeValues = value.causes.reduce(into: [String: Int]()) { $0[String($1.key)] = $1.value }
        let batchValues = value.batches.reduce(into: [String: Int]()) { $0[String($1.key)] = $1.value }
        let causeCounts = counts(causeValues, limit: 12)
        let batchCounts = counts(batchValues, limit: 8)
        let outer = outerCounts.0
        let causes = causeCounts.0
        let batches = batchCounts.0
        var flags = value.detailFlags
        if value.truncated { flags.insert("truncated") }
        if outerCounts.1 || causeCounts.1 || batchCounts.1 { flags.insert("truncated") }
        let detail = flags.isEmpty ? "none" : flags.sorted().joined(separator: "+")
        let retry = value.retryAfter.map(String.init) ?? "none"
        let unknown = value.unknown > 0 ? String(value.unknown) : "none"
        return "outer=\(outer.isEmpty ? "unknown" : outer) causes=\(causes.isEmpty ? "none" : causes) batch=\(batches.isEmpty ? "none" : batches) unknown=\(unknown) details=\(detail) retryAfterSeconds=\(retry)"
    }

    private static func safeRetryAfter(_ seconds: TimeInterval?) -> Int? {
        guard let seconds, seconds.isFinite, seconds >= 0, seconds <= maximumRetryAfter else { return nil }
        return Int(seconds.rounded(.up))
    }

    static func bounded(_ text: String, limit: Int = maximumRenderedBytes) -> String {
        guard text.utf8.count > limit else { return text }
        var result = ""
        for character in text {
            guard result.utf8.count + character.utf8.count <= limit - 24 else { break }
            result.append(character)
        }
        if let boundary = result.lastIndex(where: { $0 == " " || $0 == "," }) {
            result = String(result[..<boundary])
        }
        return result + " truncated=true"
    }
}

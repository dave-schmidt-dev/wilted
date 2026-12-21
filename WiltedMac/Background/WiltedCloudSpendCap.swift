import Foundation
import os

/// What a Google Cloud transcription job costs and how long it may run. These
/// mirror `Producer/Workers/wilted_worker/constants.py`; the worker's
/// `task_timeout_seconds` is the source of the timeout formula.
enum WiltedCloudPricing {
    static let usdPerExecutionSecond = 0.000044
    static let taskTimeoutFloorSeconds = 600
    static let taskTimeoutCapSeconds = 10_800
    static let maximumAudioSeconds = 14_400.0

    /// The Cloud Run task timeout for `duration` seconds of audio. An unknown,
    /// negative or non-finite duration is treated as the four-hour maximum.
    static func taskTimeoutSeconds(duration: TimeInterval?) -> Int {
        let audio = clampedDuration(duration)
        let wanted = Int((audio / 3 + 300).rounded(.up))
        return min(taskTimeoutCapSeconds, max(taskTimeoutFloorSeconds, wanted))
    }

    /// The most one job can cost: the task timeout times the per-second rate.
    static func worstCaseUSD(duration: TimeInterval?) -> Double {
        Double(taskTimeoutSeconds(duration: duration)) * usdPerExecutionSecond
    }

    static func settledUSD(seconds: Double) -> Double { seconds * usdPerExecutionSecond }

    private static func clampedDuration(_ duration: TimeInterval?) -> Double {
        guard let duration, duration.isFinite, duration > 0 else { return maximumAudioSeconds }
        return min(duration, maximumAudioSeconds)
    }
}

/// The owner's spending limits for Google Cloud transcription.
struct WiltedCloudSpendCaps: Equatable, Sendable {
    static let defaultWindowUSD = 0.50
    static let defaultRollingUSD = 5.00
    static let defaults = WiltedCloudSpendCaps(perWindowUSD: defaultWindowUSD, perThirtyDaysUSD: defaultRollingUSD)

    var perWindowUSD: Double
    var perThirtyDaysUSD: Double
}

/// One reserved or settled Cloud job in `cloud-spend.jsonl`. A reservation
/// carries the job's worst-case cost until the worker's `cloud.execution`
/// report settles it to seconds times the rate.
struct WiltedCloudSpendEntry: Codable, Equatable, Sendable {
    let id: String
    let episodeID: String
    let windowOpening: Date?
    let reservedAt: Date
    let worstCaseUSD: Double
    var settledUSD: Double?
    var seconds: Double?
    var executionName: String?
    var settledAt: Date?
    /// The worker's object request ID (`in/<id>.raw`, `out/<id>.json`), once a
    /// `cloud.execution` report names it. Relaunch reads it from the described
    /// execution when it was never recorded.
    var requestID: String?
    /// When the worker first reported a started Cloud job. A reservation with
    /// neither this nor an execution name never reached the cloud.
    var jobStartedAt: Date?

    var isSettled: Bool { settledUSD != nil }
    /// What this entry counts for: the settled amount, else its worst case.
    var countedUSD: Double { settledUSD ?? worstCaseUSD }
}

/// A typed refusal to start a Cloud job. `reason` is a plain sentence that is
/// safe to store in the window record (bounded, no configuration values).
struct WiltedCloudSpendRefusal: Error, Equatable, Sendable {
    enum Kind: String, Sendable {
        case windowCap, rollingCap, imageChanged, ledgerUnavailable
    }

    static let maximumReasonCharacters = 120

    let kind: Kind
    let reason: String

    init(kind: Kind, reason: String) {
        self.kind = kind
        self.reason = String(reason.prefix(Self.maximumReasonCharacters))
    }

    static let imageChanged = WiltedCloudSpendRefusal(
        kind: .imageChanged,
        reason: "The Cloud image changed after this window opened, so Cloud jobs stopped for it."
    )
    static let ledgerUnavailable = WiltedCloudSpendRefusal(
        kind: .ledgerUnavailable,
        reason: "Cloud spending could not be checked, so the job was not started."
    )

    static func money(_ amount: Double) -> String { String(format: "$%.2f", max(0, amount)) }

    static func windowCap(cap: Double, used: Double, worstCase: Double) -> Self {
        Self(kind: .windowCap, reason: "Cloud limit for this window is \(money(cap)). \(money(used)) is spent or reserved; this job could cost \(money(worstCase)).")
    }

    static func rollingCap(cap: Double, used: Double, worstCase: Double) -> Self {
        Self(kind: .rollingCap, reason: "Cloud limit for 30 days is \(money(cap)). \(money(used)) is spent or reserved; this job could cost \(money(worstCase)).")
    }
}

/// A job's place in the ledger, returned by a successful admission.
struct WiltedCloudSpendReservation: Equatable, Sendable {
    let id: String
    let episodeID: String
    let worstCaseUSD: Double
}

/// What the worker's `cloud.execution` progress event says one execution cost.
struct WiltedCloudExecutionReport: Equatable, Sendable {
    static let stage = "cloud.execution"

    let executionName: String
    let seconds: Double

    /// Parses the event's JSON detail. Anything missing, non-finite or out of
    /// range is rejected, so a bad report leaves the worst-case reservation.
    static func parse(detail: String) -> WiltedCloudExecutionReport? {
        guard detail.utf8.count <= 4_096,
              let object = (try? JSONSerialization.jsonObject(with: Data(detail.utf8))) as? [String: Any],
              let name = object["executionName"] as? String, !name.isEmpty, name.count <= 256,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let number = object["seconds"] as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let seconds = number.doubleValue
        let ceiling = Double(WiltedCloudPricing.taskTimeoutCapSeconds * 2)
        guard seconds.isFinite, seconds >= 0, seconds <= ceiling else { return nil }
        return WiltedCloudExecutionReport(executionName: name, seconds: seconds)
    }
}

/// What one worker progress event tells the ledger about a Cloud job.
struct WiltedCloudJobNote: Equatable, Sendable {
    var executionName: String?
    var requestID: String?

    /// Reads the worker's structured Cloud records. `cloud.submitted` carries the
    /// execution name and job request ID as fields (`executionName`, `requestID`);
    /// `cloud.execution` carries them in its JSON detail; `cloud.run` only says a
    /// job started and its free text is never parsed. Any other stage is nil.
    static func parse(
        stage: String, detail: String, executionName: String? = nil, requestID: String? = nil
    ) -> WiltedCloudJobNote? {
        switch stage {
        case "cloud.run":
            return WiltedCloudJobNote(executionName: nil, requestID: nil)
        case "cloud.submitted":
            let name = executionName.flatMap { $0.wholeMatch(of: #/[a-z][a-z0-9-]{0,62}/#) != nil ? $0 : nil }
            let id = requestID.flatMap { $0.wholeMatch(of: #/[0-9A-Fa-f-]{36}/#) != nil ? $0 : nil }
            return WiltedCloudJobNote(executionName: name, requestID: id)
        case WiltedCloudExecutionReport.stage:
            guard let report = WiltedCloudExecutionReport.parse(detail: detail) else { return nil }
            let object = (try? JSONSerialization.jsonObject(with: Data(detail.utf8))) as? [String: Any]
            let id = (object?["requestID"] as? String).flatMap { $0.wholeMatch(of: #/[0-9A-Fa-f-]{36}/#) != nil ? $0 : nil }
            return WiltedCloudJobNote(executionName: report.executionName, requestID: id)
        default:
            return nil
        }
    }
}

/// The spend ledger: `cloud-spend.jsonl` in the app state directory, owner-only,
/// guarded by its own cross-process lock. Every read-modify-write holds the lock,
/// so an admission, a settlement and another process cannot interleave.
struct WiltedCloudSpendLedger: Sendable {
    static let fileName = "cloud-spend.jsonl"
    static let lockName = "cloud-spend.lock"
    static let maximumBytes = 1_048_576
    static let retention: TimeInterval = 40 * 24 * 60 * 60
    static let rollingInterval: TimeInterval = 30 * 24 * 60 * 60
    /// The per-window total of a job with no window covers the last day. Admission
    /// does not apply a window cap to such a job; the total is reporting only.
    static let unscopedInterval: TimeInterval = 24 * 60 * 60
    static let logger = Logger(subsystem: "com.zerodelta.wilted.mac", category: "CloudSpend")

    let directory: URL
    private let file: WiltedLockedFile

    init(directory: URL) {
        self.directory = directory
        file = WiltedLockedFile(
            directory: directory, fileName: Self.fileName,
            lockName: Self.lockName, maximumBytes: Self.maximumBytes
        )
    }

    /// Settled plus reserved dollars for the window and for the rolling 30 days.
    struct Totals: Equatable, Sendable {
        let window: Double
        let rolling: Double
    }

    /// Admits one job or refuses it. Appends a worst-case reservation only when
    /// settled + reserved + this job's worst case fits under the 30-day cap and,
    /// for a job in a window, the window cap.
    func reserve(
        episodeID: String, windowOpening: Date?, duration: TimeInterval?,
        caps: WiltedCloudSpendCaps, now: Date = Date(), id: String = UUID().uuidString
    ) async throws -> WiltedCloudSpendReservation {
        let worstCase = WiltedCloudPricing.worstCaseUSD(duration: duration)
        return try await file.perform { _ in
            try file.withLock {
                var entries = try Self.prune(try readEntries(), now: now)
                let totals = Self.totals(entries, windowOpening: windowOpening, now: now)
                // A run outside a window (Immediate, manual, Cloud-immediate) has no
                // window to fill, so only the 30-day limit bounds it.
                if windowOpening != nil, totals.window + worstCase > caps.perWindowUSD + 1e-9 {
                    try write(entries)
                    throw WiltedCloudSpendRefusal.windowCap(
                        cap: caps.perWindowUSD, used: totals.window, worstCase: worstCase)
                }
                if totals.rolling + worstCase > caps.perThirtyDaysUSD + 1e-9 {
                    try write(entries)
                    throw WiltedCloudSpendRefusal.rollingCap(
                        cap: caps.perThirtyDaysUSD, used: totals.rolling, worstCase: worstCase)
                }
                entries.append(WiltedCloudSpendEntry(
                    id: id, episodeID: episodeID, windowOpening: windowOpening,
                    reservedAt: now, worstCaseUSD: worstCase
                ))
                try write(entries)
                return WiltedCloudSpendReservation(id: id, episodeID: episodeID, worstCaseUSD: worstCase)
            }
        }
    }

    /// Replaces a reservation's worst case with `seconds` times the rate. A
    /// reservation that is gone, or already settled, is left as it is.
    func settle(id: String, seconds: Double, executionName: String, now: Date = Date()) async throws {
        guard seconds.isFinite, seconds >= 0 else { return }
        try await file.perform { _ in
            try file.withLock {
                var entries = try Self.prune(try readEntries(), now: now)
                guard let index = entries.firstIndex(where: { $0.id == id }),
                      !entries[index].isSettled else { return }
                entries[index].settledUSD = WiltedCloudPricing.settledUSD(seconds: seconds)
                entries[index].seconds = seconds
                entries[index].executionName = executionName
                entries[index].settledAt = now
                try write(entries)
            }
        }
    }

    /// Records which execution an unsettled reservation belongs to, from the
    /// worker's progress: the execution name once it is polled, the request ID
    /// from the final report, and the moment a job was first seen to start. It
    /// targets the episode's newest unsettled reservation and only fills blanks,
    /// so a repeat of the same poll writes nothing.
    func noteJob(
        episodeID: String, executionName: String? = nil, requestID: String? = nil, now: Date = Date()
    ) async throws {
        try await file.perform { _ in
            try file.withLock {
                var entries = try Self.prune(try readEntries(), now: now)
                guard let index = entries.indices.filter({
                    entries[$0].episodeID == episodeID && !entries[$0].isSettled
                }).max(by: { entries[$0].reservedAt < entries[$1].reservedAt }) else { return }
                var entry = entries[index]
                if entry.jobStartedAt == nil { entry.jobStartedAt = now }
                if entry.executionName == nil, let executionName { entry.executionName = executionName }
                if entry.requestID == nil, let requestID { entry.requestID = requestID }
                guard entry != entries[index] else { return }
                entries[index] = entry
                try write(entries)
            }
        }
    }

    /// Drops a reservation for a job that provably never reached the cloud.
    func release(id: String, now: Date = Date()) async throws {
        try await file.perform { _ in
            try file.withLock {
                let entries = try Self.prune(try readEntries(), now: now)
                try write(entries.filter { $0.id != id })
            }
        }
    }

    /// The entries after pruning anything older than the retention.
    func entries(now: Date = Date()) async throws -> [WiltedCloudSpendEntry] {
        try await file.perform { _ in
            try file.withLock {
                let all = try readEntries()
                let kept = Self.prune(all, now: now)
                if kept.count != all.count { try write(kept) }
                return kept
            }
        }
    }

    /// Settled plus reserved totals as an admission would see them now.
    func totals(windowOpening: Date?, now: Date = Date()) async throws -> Totals {
        let kept = try await entries(now: now)
        return Self.totals(kept, windowOpening: windowOpening, now: now)
    }

    // MARK: Pure rules

    static func prune(_ entries: [WiltedCloudSpendEntry], now: Date) -> [WiltedCloudSpendEntry] {
        entries.filter { now.timeIntervalSince($0.reservedAt) <= retention }
    }

    /// An unsettled reservation counts at its worst case until it is settled,
    /// however old it is (until pruned). A settled entry counts while it is
    /// inside the rolling 30 days.
    static func totals(_ entries: [WiltedCloudSpendEntry], windowOpening: Date?, now: Date) -> Totals {
        var window = 0.0
        var rolling = 0.0
        for entry in entries {
            let age = now.timeIntervalSince(entry.reservedAt)
            if !entry.isSettled || age <= rollingInterval { rolling += entry.countedUSD }
            let inWindow: Bool
            if let windowOpening {
                inWindow = entry.windowOpening.map { abs($0.timeIntervalSince(windowOpening)) < 0.001 } ?? false
            } else {
                inWindow = entry.windowOpening == nil && age <= unscopedInterval
            }
            if inWindow { window += entry.countedUSD }
        }
        return Totals(window: window, rolling: rolling)
    }

    // MARK: File

    private func readEntries() throws -> [WiltedCloudSpendEntry] {
        guard let data = try file.read() else { return [] }
        guard let text = String(data: data, encoding: .utf8) else { throw WiltedLockedFileError.invalidRecord }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        var entries: [WiltedCloudSpendEntry] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let entry = try? decoder.decode(WiltedCloudSpendEntry.self, from: Data(line.utf8)),
                  entry.worstCaseUSD.isFinite, entry.worstCaseUSD >= 0,
                  entry.settledUSD.map({ $0.isFinite && $0 >= 0 }) ?? true else {
                // An unreadable ledger cannot prove how much was spent, so it fails closed.
                throw WiltedLockedFileError.invalidRecord
            }
            entries.append(entry)
        }
        return entries
    }

    private func write(_ entries: [WiltedCloudSpendEntry]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        var data = Data()
        for entry in entries.sorted(by: { $0.reservedAt < $1.reservedAt }) {
            data.append(try encoder.encode(entry))
            data.append(0x0A)
        }
        try file.write(data)
    }
}

/// The one admission check every Cloud preparation passes: the off-peak
/// window, Immediate, manual Prepare and Prepare Again.
enum WiltedCloudSpendAdmission {
    /// Reserves worst-case spend for one Cloud job, or throws a
    /// `WiltedCloudSpendRefusal` that names why. A refusal inside a window is
    /// also written to the window record (failed, with the plain reason).
    /// `admittedImageDigest` is the digest sealed with the job's policy; when
    /// the config's current digest differs, the image changed mid-window and
    /// admission stops for the rest of it.
    static func admit(
        directory: URL, episodeID: String, title: String, windowOpening: Date?,
        duration: TimeInterval?, caps: WiltedCloudSpendCaps,
        admittedImageDigest: String?, currentImageDigest: String?, now: Date = Date()
    ) async throws -> WiltedCloudSpendReservation {
        // Every job that reaches admission is a Cloud job, so the window is a
        // Cloud window even when this very check refuses it.
        await markWindowCloud(directory: directory, opening: windowOpening, at: now)
        do {
            guard let admittedImageDigest, let currentImageDigest,
                  admittedImageDigest == currentImageDigest else {
                throw WiltedCloudSpendRefusal.imageChanged
            }
            let reservation = try await WiltedCloudSpendLedger(directory: directory).reserve(
                episodeID: episodeID, windowOpening: windowOpening, duration: duration,
                caps: caps, now: now
            )
            return reservation
        } catch let refusal as WiltedCloudSpendRefusal {
            await record(refusal, directory: directory, episodeID: episodeID, title: title,
                         windowOpening: windowOpening, at: now)
            throw refusal
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            WiltedCloudSpendLedger.logger.error("cloud spend ledger unavailable")
            await record(.ledgerUnavailable, directory: directory, episodeID: episodeID, title: title,
                         windowOpening: windowOpening, at: now)
            throw WiltedCloudSpendRefusal.ledgerUnavailable
        }
    }

    /// A window that runs a Cloud job is a Cloud window in its record, even if
    /// no readiness result was attached to it.
    private static func markWindowCloud(directory: URL, opening: Date?, at date: Date) async {
        guard let opening else { return }
        do {
            _ = try await WiltedWindowLedger(directory: directory).perform {
                try $0.open(opening: opening, now: date, transcriptionMode: .cloud)
            }
        } catch {
            WiltedWindowLedger.logger.error("window cloud mode write failed")
        }
    }

    private static func record(
        _ refusal: WiltedCloudSpendRefusal, directory: URL, episodeID: String, title: String,
        windowOpening: Date?, at date: Date
    ) async {
        guard let windowOpening else { return }
        await WiltedOffPeakWindowWriters.recordEpisode(
            directory: directory, opening: windowOpening, itemID: episodeID, title: title,
            startedAt: nil, finishedAt: date, outcome: .failed, failureReason: refusal.reason
        )
    }

    /// Concludes a reservation after the run ends, from the run's progress
    /// entries (the journal's stage and detail). A `cloud.execution` report
    /// settles it to seconds times the rate. A journal that was read and never
    /// shows a started job (`cloud.run`) proves nothing was spent, so its
    /// reservation is released, whatever ended the run first. A journal that
    /// could not be read (`nil`) or that shows a started job without a report
    /// keeps the worst case.
    @discardableResult
    static func conclude(
        _ reservation: WiltedCloudSpendReservation, directory: URL,
        progress: [(stage: String, detail: String)]?, notes journaledNotes: [WiltedCloudJobNote] = [],
        now: Date = Date()
    ) async -> WiltedCloudExecutionReport? {
        let ledger = WiltedCloudSpendLedger(directory: directory)
        guard let progress else { return nil }
        if let report = progress.reversed().lazy
            .filter({ $0.stage == WiltedCloudExecutionReport.stage })
            .compactMap({ WiltedCloudExecutionReport.parse(detail: $0.detail) }).first {
            do {
                try await ledger.settle(
                    id: reservation.id, seconds: report.seconds,
                    executionName: report.executionName, now: now)
                return report
            } catch {
                WiltedCloudSpendLedger.logger.error("cloud spend settle failed")
                return nil
            }
        }
        let stages = progress.map(\.stage)
        let startedJob = stages.contains("cloud.run") || stages.contains("cloud.submitted")
            || stages.contains(WiltedCloudExecutionReport.stage)
        if startedJob {
            // A run that ended without a report keeps its worst case, but a
            // relaunch needs to know which execution to look for.
            let notes = progress.compactMap { WiltedCloudJobNote.parse(stage: $0.stage, detail: $0.detail) }
                + journaledNotes
            do {
                try await ledger.noteJob(
                    episodeID: reservation.episodeID,
                    executionName: notes.reversed().compactMap(\.executionName).first,
                    requestID: notes.reversed().compactMap(\.requestID).first, now: now)
            } catch {
                WiltedCloudSpendLedger.logger.error("cloud spend note failed")
            }
        } else {
            do { try await ledger.release(id: reservation.id, now: now) } catch {
                WiltedCloudSpendLedger.logger.error("cloud spend release failed")
            }
        }
        return nil
    }
}

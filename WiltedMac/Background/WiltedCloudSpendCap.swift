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

/// The owner's 30-day spending limit for Google Cloud transcription.
struct WiltedCloudSpendCaps: Equatable, Sendable {
    static let defaultRollingUSD = 5.00
    static let defaults = WiltedCloudSpendCaps(perThirtyDaysUSD: defaultRollingUSD)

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
    var worstCaseUSD: Double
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
    /// The episode's source hash and the image digest the job ran with. A retry
    /// reuses a paid result only for the same pair. Absent on older entries.
    var sourceHash: String?
    var imageDigest: String?
    /// The execution succeeded, so a result object exists and was paid for.
    var succeeded: Bool?
    /// The transcript was saved, or can never be saved (the result is gone or
    /// unusable). A succeeded entry that is not saved is "paid, unsaved".
    var saved: Bool?

    // MARK: Prepare job fields. All optional so older lines load and encode unchanged.

    /// `transcribe` or `prepare`. Missing reads as `transcribe`; an unknown
    /// value keeps the line and counts it, and nobody acts on it.
    var kind: String?
    var reservedAudioSeconds: Double?
    var modelRequests: Int?
    /// `reserved`, `starting`, `started` or `uncertain`.
    var startState: String?
    var startAttempts: Int?
    var downloads: Int?
    var bytesTransferred: Int?
    var restartOf: String?
    var restartReason: String?
    /// True when Cancel, Skip or Remove asked for this run to be discarded.
    var discard: Bool?
    var failure: String?
    var executionNames: [String]?
    var lastCheckedAt: Date?
    var uncertainSince: Date?
    /// The new request ID of a restart that is decided but not yet reserved, so
    /// a quit or a full limit between the two cannot lose it.
    var restartPending: String?
    /// `cloud-discard` has not yet answered "discarded"; kept open until it does.
    var discardUnfinished: Bool?
    /// The first of an unbroken series of unreadable checks.
    var unreadableSince: Date?
    /// Saved with each launch, so a relaunch does not repeat one too soon.
    var lastStartAttemptAt: Date?
    /// The failure code and hand-over route of a failure being closed, saved
    /// first so a quit cannot lose the answer.
    var failing: String?
    var failingRoute: String?

    var entryKind: EntryKind {
        guard let kind else { return .transcribe }
        return EntryKind(rawValue: kind) ?? .unknown
    }

    enum EntryKind: String, Sendable { case transcribe, prepare, unknown }

    var isPrepare: Bool { entryKind == .prepare }
    var isTranscribe: Bool { entryKind == .transcribe }

    /// A paid result that no saved transcript holds yet: a retry reuses it
    /// instead of submitting a second job.
    var isPaidUnsaved: Bool { succeeded == true && saved != true && requestID != nil }
    /// A job that started with no execution name: its submit reply was lost or
    /// the app quit during execute. Only a confirmed absence releases it.
    var isUnconfirmed: Bool {
        !isSettled && executionName == nil && requestID != nil && jobStartedAt != nil
    }

    var isSettled: Bool { settledUSD != nil }
    /// What this entry counts for: the settled amount, else its worst case.
    var countedUSD: Double { settledUSD ?? worstCaseUSD }
}

/// A typed refusal to start a Cloud job. `reason` is a plain sentence that is
/// safe to store in the window record (bounded, no configuration values).
struct WiltedCloudSpendRefusal: Error, Equatable, Sendable {
    enum Kind: String, Sendable {
        /// Settled 30-day spending plus this job's worst case passes the limit:
        /// waiting for open runs cannot make room, so this Mac takes over.
        case limitReached
        /// Settled spending leaves room, but open reservations are in the way:
        /// wait and try Google Cloud again when one settles.
        case limitBusy
        case imageChanged, ledgerUnavailable
        /// Stated audio is longer than the four-hour Cloud limit: this Mac prepares it.
        case overFourHours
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
    static let overFourHours = WiltedCloudSpendRefusal(
        kind: .overFourHours,
        reason: "The episode is longer than the four-hour Cloud limit."
    )

    static func money(_ amount: Double) -> String { String(format: "$%.2f", max(0, amount)) }

    static func limitReached(cap: Double, spent: Double, worstCase: Double) -> Self {
        Self(
            kind: .limitReached,
            reason: "Cloud limit for 30 days is \(money(cap)). \(money(spent)) is spent; this job could cost \(money(worstCase))."
        )
    }

    static func limitBusy(cap: Double, used: Double, worstCase: Double) -> Self {
        Self(
            kind: .limitBusy,
            reason: "Cloud limit for 30 days is \(money(cap)). \(money(used)) is spent or reserved; waiting for open runs to settle."
        )
    }
}

/// A job's place in the ledger, returned by a successful admission.
struct WiltedCloudSpendReservation: Equatable, Sendable {
    let id: String
    let episodeID: String
    let worstCaseUSD: Double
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
    static let logger = Logger(subsystem: "com.zerodelta.wilted.mac", category: "CloudSpend")
    /// Posted when an open reservation settles or is released, carrying `"directory"`
    /// in `userInfo` as the standardized path, so runs waiting on `limitBusy` wake up.
    static let didSettleNotification = Notification.Name("com.zerodelta.wilted.cloudSpendDidSettle")

    let directory: URL
    let file: WiltedLockedFile

    init(directory: URL) {
        self.directory = directory
        file = WiltedLockedFile(
            directory: directory, fileName: Self.fileName,
            lockName: Self.lockName, maximumBytes: Self.maximumBytes
        )
    }

    /// Settled and open-reserved dollars for the rolling 30 days.
    struct Totals: Equatable, Sendable {
        /// Settled spending inside the rolling 30 days.
        let settled: Double
        /// Unsettled reservations counted at worst case until settled or pruned.
        let reserved: Double
        /// Settled plus reserved dollars for the rolling 30 days.
        var rolling: Double { settled + reserved }
    }

    /// Admits one job or refuses it under the 30-day limit. Appends a worst-case
    /// reservation only when settled + reserved + this job's worst case fits.
    /// Legacy rows carrying `windowOpening` still load and count; no per-window
    /// limit is applied.
    func reserve(
        episodeID: String, windowOpening: Date? = nil, duration: TimeInterval?,
        caps: WiltedCloudSpendCaps, now: Date = Date(), id: String = UUID().uuidString
    ) async throws -> WiltedCloudSpendReservation {
        let worstCase = WiltedCloudPricing.worstCaseUSD(duration: duration)
        let entry = WiltedCloudSpendEntry(
            id: id, episodeID: episodeID, windowOpening: windowOpening,
            reservedAt: now, worstCaseUSD: worstCase
        )
        return try await admitNewEntry(entry, caps: caps, now: now)
    }

    /// Shared admission for both kinds: appends `entry` only when settled plus
    /// open reservations plus its worst case fits the 30-day limit.
    func admitNewEntry(
        _ entry: WiltedCloudSpendEntry, caps: WiltedCloudSpendCaps, now: Date
    ) async throws -> WiltedCloudSpendReservation {
        try await file.perform { _ in
            try file.withLock {
                var entries = Self.prune(try readEntries(), now: now)
                try admitWorstCase(entry.worstCaseUSD, caps: caps, entries: &entries, now: now)
                entries.append(entry)
                try write(entries)
                return WiltedCloudSpendReservation(
                    id: entry.id, episodeID: entry.episodeID, worstCaseUSD: entry.worstCaseUSD)
            }
        }
    }

    /// The one limit check both kinds share. Writes pruned entries on refusal.
    func admitWorstCase(
        _ worstCase: Double, caps: WiltedCloudSpendCaps, entries: inout [WiltedCloudSpendEntry], now: Date
    ) throws {
        let totals = Self.totals(entries, now: now)
        if totals.settled + worstCase > caps.perThirtyDaysUSD + 1e-9 {
            try write(entries)
            throw WiltedCloudSpendRefusal.limitReached(
                cap: caps.perThirtyDaysUSD, spent: totals.settled, worstCase: worstCase)
        }
        if totals.rolling + worstCase > caps.perThirtyDaysUSD + 1e-9 {
            try write(entries)
            throw WiltedCloudSpendRefusal.limitBusy(
                cap: caps.perThirtyDaysUSD, used: totals.rolling, worstCase: worstCase)
        }
    }

    /// Replaces a reservation's worst case with `seconds` times the rate. A
    /// reservation that is gone, or already settled, is left as it is.
    func settle(
        id: String, seconds: Double, executionName: String, succeeded: Bool? = nil, now: Date = Date()
    ) async throws {
        guard seconds.isFinite, seconds >= 0 else { return }
        let changed: Bool = try await file.perform { _ in
            try file.withLock {
                var entries = Self.prune(try readEntries(), now: now)
                guard let index = entries.firstIndex(where: { $0.id == id }),
                      entries[index].isTranscribe,
                      !entries[index].isSettled else { return false }
                entries[index].settledUSD = WiltedCloudPricing.settledUSD(seconds: seconds)
                entries[index].seconds = seconds
                entries[index].executionName = executionName
                entries[index].settledAt = now
                if succeeded == true { entries[index].succeeded = true }
                try write(entries)
                return true
            }
        }
        if changed { postSettled() }
    }

    /// Records which execution an unsettled reservation belongs to, from the
    /// worker's progress: the execution name once it is polled, the request ID
    /// from the final report, and the moment a job was first seen to start. It
    /// targets the episode's newest unsettled reservation and only fills blanks,
    /// so a repeat of the same poll writes nothing.
    func noteJob(
        episodeID: String, executionName: String? = nil, requestID: String? = nil,
        sourceHash: String? = nil, imageDigest: String? = nil, saved: Bool = false, succeeded: Bool = false,
        now: Date = Date()
    ) async throws {
        try await file.perform { _ in
            try file.withLock {
                var entries = Self.prune(try readEntries(), now: now)
                guard let index = entries.indices.filter({
                    entries[$0].episodeID == episodeID && entries[$0].isTranscribe && !entries[$0].isSettled
                }).max(by: { entries[$0].reservedAt < entries[$1].reservedAt }) else { return }
                var entry = entries[index]
                if entry.jobStartedAt == nil { entry.jobStartedAt = now }
                if entry.executionName == nil, let executionName { entry.executionName = executionName }
                if entry.requestID == nil, let requestID { entry.requestID = requestID }
                if entry.sourceHash == nil, let sourceHash { entry.sourceHash = sourceHash }
                if entry.imageDigest == nil, let imageDigest { entry.imageDigest = imageDigest }
                if saved { entry.saved = true }
                if succeeded { entry.succeeded = true }
                guard entry != entries[index] else { return }
                entries[index] = entry
                try write(entries)
            }
        }
    }

    /// Drops a reservation for a job that provably never reached the cloud.
    func release(id: String, now: Date = Date()) async throws {
        let changed: Bool = try await file.perform { _ in
            try file.withLock {
                let entries = Self.prune(try readEntries(), now: now)
                let remaining = entries.filter { $0.id != id || !$0.isTranscribe }
                try write(remaining)
                return remaining.count != entries.count
            }
        }
        if changed { postSettled() }
    }

    func postSettled() {
        NotificationCenter.default.post(
            name: Self.didSettleNotification,
            object: nil,
            userInfo: ["directory": directory.standardizedFileURL.path]
        )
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

    /// Settled and reserved totals as an admission would see them now.
    func totals(now: Date = Date()) async throws -> Totals {
        let kept = try await entries(now: now)
        return Self.totals(kept, now: now)
    }

    // MARK: Pure rules

    static func prune(_ entries: [WiltedCloudSpendEntry], now: Date) -> [WiltedCloudSpendEntry] {
        entries.filter { now.timeIntervalSince($0.reservedAt) <= retention }
    }

    /// An unsettled reservation counts at its worst case until it is settled,
    /// however old it is (until pruned). A settled entry counts while it is
    /// inside the rolling 30 days.
    static func totals(_ entries: [WiltedCloudSpendEntry], now: Date) -> Totals {
        var settled = 0.0
        var reserved = 0.0
        for entry in entries {
            let age = now.timeIntervalSince(entry.reservedAt)
            if let amount = entry.settledUSD {
                if age <= rollingInterval { settled += amount }
            } else {
                reserved += entry.worstCaseUSD
            }
        }
        return Totals(settled: settled, reserved: reserved)
    }

    // MARK: File

    func readEntries() throws -> [WiltedCloudSpendEntry] {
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

    func write(_ entries: [WiltedCloudSpendEntry]) throws {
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
        // What this run's records say about its job, merged: the request ID, source hash and
        // digest from the start record, and whether the transcript was saved.
        let note = WiltedCloudJobNote.merged(
            progress.compactMap { WiltedCloudJobNote.parse(stage: $0.stage, detail: $0.detail) } + journaledNotes)
        if let report = progress.reversed().lazy
            .filter({ $0.stage == WiltedCloudExecutionReport.stage })
            .compactMap({ WiltedCloudExecutionReport.parse(detail: $0.detail) }).first {
            do {
                try await ledger.settle(
                    id: reservation.id, seconds: report.seconds,
                    executionName: report.executionName, succeeded: report.succeeded, now: now)
                try await ledger.annotate(id: reservation.id, note: note, now: now)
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
            // relaunch (or a retry) needs to know which job to look for.
            do {
                try await ledger.annotate(id: reservation.id, note: note, markStarted: true, now: now)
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

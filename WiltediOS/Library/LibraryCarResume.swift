import AVFoundation
import CryptoKit
import Foundation
import WiltedDomain
import WiltedLibrary

/// The one local interruption the phone may conditionally resume after a car disconnect.
struct LibraryCarResumeEvidence: Codable, Equatable, Sendable {
    let ownerDigest: String
    let entryID: ItemID
    let revisionID: RevisionID
    let carPortDigest: String
    let position: Double
    let recordedAt: Date

    func isUsable(now: Date, ownerToken: String?) -> Bool {
        guard ownerToken.map({ ownerDigest == Self.digest($0) }) ?? true,
              position.isFinite, position >= 0,
              recordedAt <= now, now.timeIntervalSince(recordedAt) <= 7 * 24 * 60 * 60,
              Self.isDigest(carPortDigest), Self.isDigest(ownerDigest) else { return false }
        return true
    }

    static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func isDigest(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy { $0.isHexDigit }
    }
}

/// Atomic, lock-readable storage for one opaque, owner-bound resume marker.
@MainActor
final class LibraryCarResumeStore {
    private struct File: Codable { let evidence: LibraryCarResumeEvidence }
    static let writingOptions: Data.WritingOptions = [.atomic, LibraryFileProtection.writingOption]
    let url: URL?
    private var didRead = false
    private var cachedEvidence: LibraryCarResumeEvidence?
    private var hasStoredFile = false

    init(url: URL?) { self.url = url }

    func load(now: Date = Date(), ownerToken: String? = nil) -> LibraryCarResumeEvidence? {
        if !didRead {
            didRead = true
            if let url, let data = try? Data(contentsOf: url) {
                hasStoredFile = true
                if let saved = try? JSONDecoder().decode(File.self, from: data) { cachedEvidence = saved.evidence }
            }
        }
        guard let evidence = cachedEvidence, evidence.isUsable(now: now, ownerToken: ownerToken) else {
            clear()
            return nil
        }
        return evidence
    }

    func save(_ evidence: LibraryCarResumeEvidence) {
        guard let url, let data = try? JSONEncoder().encode(File(evidence: evidence)) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            try data.write(to: url, options: Self.writingOptions)
            cachedEvidence = evidence
            didRead = true
            hasStoredFile = true
        } catch {
            cachedEvidence = nil
            didRead = true
        }
    }

    func clear() {
        guard let url, !didRead || cachedEvidence != nil || hasStoredFile else { return }
        didRead = true
        cachedEvidence = nil
        try? FileManager.default.removeItem(at: url)
        hasStoredFile = false
    }
}

/// Keeps the last unambiguous car output so an interruption can be attributed even after iOS
/// has already switched `currentRoute` to the speaker.
struct LibraryCarAudioRouteReducer {
    private(set) var lastCarPortUID: String?
    private var recentlyDisconnectedCarPortUID: String?

    mutating func observe(currentCarPortUID: String?, preservingPairedDisconnect: Bool = false) {
        lastCarPortUID = currentCarPortUID
        if !preservingPairedDisconnect { recentlyDisconnectedCarPortUID = nil }
    }

    mutating func interruptionEvent(
        currentCarPortUID: String?, routeDisconnected: Bool, competingAudio: Bool
    ) -> LibrarySessionEvent {
        let uid = recentlyDisconnectedCarPortUID ?? lastCarPortUID ?? currentCarPortUID
        guard routeDisconnected, !competingAudio, let uid, !uid.isEmpty else {
            recentlyDisconnectedCarPortUID = nil
            return .interruptionBegan
        }
        recentlyDisconnectedCarPortUID = nil
        return .carInterruptionBegan(portUID: uid)
    }

    mutating func oldDeviceEvent(previousCarPortUID: String?, competingAudio: Bool) -> LibrarySessionEvent {
        guard !competingAudio, let uid = previousCarPortUID, !uid.isEmpty else {
            recentlyDisconnectedCarPortUID = nil
            return .routeLost
        }
        recentlyDisconnectedCarPortUID = uid
        return .carRouteLost(portUID: uid)
    }
}

enum LibraryCarRouteObservation: Equatable {
    case car(String)
    case ordinary(String)
    case ambiguous
}

/// Bounded runtime coordination for the single pending car resume.
@MainActor
final class LibraryCarResume {
    struct Candidate: Equatable {
        let item: LibraryPlayer.Item
        let position: Double
        let generation: UInt64
        let wasPlaying: Bool
        let interruptedCarPortUID: String?
    }

    let store: LibraryCarResumeStore
    var currentDate: Date { now() }
    private let currentCarPortDigest: @MainActor () -> String?
    private let routeObservation: @MainActor () -> LibraryCarRouteObservation
    private let probeSleep: @MainActor (Duration) async -> Void
    private let now: @MainActor () -> Date
    private weak var runtime: LibraryRuntime?
    var onCarDisconnect: (@MainActor (Candidate, String) -> Void)?
    private var interruptionCandidate: Candidate?
    private var claimed: LibraryCarResumeEvidence?
    private var pendingRemoteCommand: LibraryRemoteCommand?
    private var attemptTask: Task<Void, Never>?
    private var attemptEpoch: UInt64 = 0

    init(
        store: LibraryCarResumeStore,
        currentCarPortDigest: @escaping @MainActor () -> String? = { AVAudioSession.sharedInstance().currentCarPortDigest },
        routeObservation: @escaping @MainActor () -> LibraryCarRouteObservation = { AVAudioSession.sharedInstance().carResumeRouteObservation },
        probeSleep: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        now: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.store = store
        self.currentCarPortDigest = currentCarPortDigest
        self.routeObservation = routeObservation
        self.probeSleep = probeSleep
        self.now = now
    }

    func attach(to runtime: LibraryRuntime) { self.runtime = runtime }

    func noteInterruption(player: LibraryPlayer, carPortUID: String? = nil) {
        if attemptTask != nil { cancel(); return }
        guard let item = player.item else { interruptionCandidate = nil; return }
        if let previous = interruptionCandidate, previous.item == item,
           previous.generation == player.loadGeneration, previous.wasPlaying,
           (carPortUID == nil || carPortUID == previous.interruptedCarPortUID) { return }
        interruptionCandidate = Candidate(
            item: item, position: player.crediblePlayhead, generation: player.loadGeneration,
            wasPlaying: player.isPlaying || player.engineStopPending,
            interruptedCarPortUID: carPortUID)
    }

    func routeDisconnected(portUID: String, player: LibraryPlayer) {
        if let claimed {
            if currentCarPortDigest() != claimed.carPortDigest { abandonAttemptPreservingEvidence() }
            return
        }
        if attemptTask != nil { return }
        let prior = interruptionCandidate
        let candidate = prior?.interruptedCarPortUID == portUID ? prior : player.item.map {
            Candidate(item: $0, position: player.crediblePlayhead, generation: player.loadGeneration,
                      wasPlaying: player.isPlaying || player.engineStopPending,
                      interruptedCarPortUID: nil)
        }
        interruptionCandidate = nil
        guard let candidate, candidate.wasPlaying,
              candidate.generation == player.loadGeneration,
              candidate.item == player.item,
              candidate.item.storyRequestID == nil,
              candidate.position.isFinite, candidate.position >= 0,
              candidate.position < player.duration else { return }
        if let runtime { runtime.recordCarInterruption(candidate, portUID: portUID) }
        else { onCarDisconnect?(candidate, portUID) }
    }

    /// Claims a marker before a bounded route probe. Stable ordinary output falls through once.
    func requestRemoteResume(_ command: LibraryRemoteCommand) -> Bool {
        guard let evidence = store.load(now: now(), ownerToken: nil) else { return false }
        if attemptTask != nil {
            if claimed == evidence { pendingRemoteCommand = command }
            return true
        }
        startAttempt(evidence, normalCommand: command)
        return true
    }

    /// Returns true only when this conditional request claimed evidence. It never selects a fallback row.
    func requestResume() -> Bool {
        if attemptTask != nil { return true }
        guard let evidence = store.load(now: now(), ownerToken: nil) else { return false }
        startAttempt(evidence, normalCommand: nil)
        return true
    }

    private func startAttempt(_ evidence: LibraryCarResumeEvidence, normalCommand: LibraryRemoteCommand?) {
        claimed = evidence
        pendingRemoteCommand = normalCommand
        attemptEpoch &+= 1
        let epoch = attemptEpoch
        attemptTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.attemptEpoch == epoch {
                    self.claimed = nil
                    self.pendingRemoteCommand = nil
                    self.attemptTask = nil
                }
            }
            guard let runtime = self.runtime else { return }
            var matchingCar = false
            var firstOrdinary: String?
            var ordinaryStillStable = true
            var ordinaryCount = 0
            for index in 0..<10 {
                guard self.attemptEpoch == epoch, self.claimed == evidence else { return }
                switch self.routeObservation() {
                case let .car(portDigest) where portDigest == evidence.carPortDigest:
                    matchingCar = true
                case let .ordinary(identity) where !runtime.model.tickState.carConnected:
                    if index == 0 { firstOrdinary = identity }
                    if firstOrdinary == identity { ordinaryCount += 1 } else { ordinaryStillStable = false }
                default:
                    ordinaryStillStable = false
                }
                if matchingCar { break }
                if index < 9 { await self.probeSleep(.milliseconds(100)) }
            }
            guard self.attemptEpoch == epoch, self.claimed == evidence else { return }
            if matchingCar {
                let succeeded = await runtime.resumeInterruptedCar(evidence, ifCurrent: { [weak self] in
                    guard let self else { return false }
                    return self.attemptEpoch == epoch && self.claimed == evidence
                })
                if succeeded, self.attemptEpoch == epoch { self.store.clear() }
            } else if ordinaryStillStable, ordinaryCount == 10, firstOrdinary != nil,
                      let normalCommand = self.pendingRemoteCommand,
                      !runtime.model.tickState.carConnected {
                self.store.clear()
                _ = runtime.player.handleRemoteNormally(normalCommand)
            }
        }
    }

    func requestResumeAndWait() async {
        guard requestResume() else { return }
        await attemptTask?.value
    }

    /// Only affirmative interruption-end hints may claim a marker.
    func handleInterruptionEnd(shouldResume: Bool, interruptedCarPortUID: String?) -> Bool {
        interruptionCandidate = nil
        guard shouldResume else { return false }
        if let interruptedCarPortUID, requestInterruptionResume(portUID: interruptedCarPortUID) { return false }
        guard let interruptedCarPortUID else { return true }
        return currentCarPortDigest() == Self.digestCarPort(interruptedCarPortUID)
    }

    private func requestInterruptionResume(portUID: String) -> Bool {
        guard let evidence = store.load(now: now(), ownerToken: nil),
              evidence.carPortDigest == Self.digestCarPort(portUID) else { return false }
        return requestResume()
    }

    func invalidateOwner(_ ownerToken: String?) {
        guard let ownerToken else { cancel(); return }
        if let claimed {
            guard claimed.isUsable(now: now(), ownerToken: ownerToken) else { cancel(); return }
            return
        }
        guard store.load(now: now(), ownerToken: ownerToken) != nil else { cancel(); return }
    }

    func routeMatches(_ evidence: LibraryCarResumeEvidence) -> Bool {
        currentCarPortDigest() == evidence.carPortDigest
    }

    func cancelAttemptForLostRoute() {
        if attemptTask != nil { abandonAttemptPreservingEvidence() }
    }

    func validateEvidence(_ evidence: LibraryCarResumeEvidence, ownerToken: String?) -> Bool {
        guard let ownerToken else { return false }
        return evidence.isUsable(now: now(), ownerToken: ownerToken)
    }

    func invalidate(entryID: ItemID) {
        if claimed?.entryID == entryID { cancel(); return }
        guard let evidence = store.load(now: now(), ownerToken: nil), evidence.entryID == entryID else { return }
        cancel()
    }

    func cancel() {
        attemptEpoch &+= 1
        attemptTask?.cancel()
        attemptTask = nil
        claimed = nil
        pendingRemoteCommand = nil
        store.clear()
        interruptionCandidate = nil
    }

    private func abandonAttemptPreservingEvidence() {
        attemptEpoch &+= 1
        attemptTask?.cancel()
        attemptTask = nil
        claimed = nil
        pendingRemoteCommand = nil
        interruptionCandidate = nil
    }

    func invalidateEvidence() { store.clear() }

    nonisolated static func digestCarPort(_ uid: String) -> String {
        LibraryCarResumeEvidence.digest("carAudio|\(uid)")
    }
}

private extension AVAudioSession {
    var currentCarPortDigest: String? {
        let carPorts = currentRoute.outputs.filter { $0.portType == .carAudio }
        guard !isOtherAudioPlaying, currentRoute.outputs.count == 1,
              let car = carPorts.first, !car.uid.isEmpty else { return nil }
        return LibraryCarResume.digestCarPort(car.uid)
    }

    var carResumeRouteObservation: LibraryCarRouteObservation {
        guard !isOtherAudioPlaying, currentRoute.outputs.count == 1,
              let output = currentRoute.outputs.first, !output.uid.isEmpty else { return .ambiguous }
        let identity = LibraryCarResumeEvidence.digest("\(output.portType.rawValue)|\(output.uid)")
        return output.portType == .carAudio
            ? .car(LibraryCarResume.digestCarPort(output.uid)) : .ordinary(identity)
    }
}

extension LibraryRuntime {
    func discardIneligibleCarResume() {
        guard let evidence = carResume.store.load(
            now: carResume.currentDate, ownerToken: model.outboxState.ownerToken) else { return }
        guard model.localStateLoaded, !model.accountQuarantined,
              model.media[evidence.entryID] == .onPhone,
              !model.isFinishedHere(evidence.entryID),
              let row = model.queued.first(where: { $0.id == evidence.entryID }),
              LibraryListing.completionDate(row, finished: model.logicalFinished) == nil else {
            carResume.invalidate(entryID: evidence.entryID)
            return
        }
    }

    func recordCarInterruption(_ candidate: LibraryCarResume.Candidate, portUID: String) {
        let item = candidate.item
        let model = self.model
        guard model.localStateLoaded, model.outboxState.ownerVerified,
              !model.accountQuarantined, let owner = model.outboxState.ownerToken,
              player.item == item, player.status != .ended,
              item.storyRequestID == nil, let revision = item.cachedRevisionID,
              model.queued.contains(where: { $0.id == item.entryID }),
              model.media[item.entryID] == .onPhone, !model.isFinishedHere(item.entryID),
              let row = model.queued.first(where: { $0.id == item.entryID }),
              LibraryListing.completionDate(row, finished: model.logicalFinished) == nil else { return }

        let date = carResume.currentDate
        model.saveCarInterruptedPosition(item.entryID, revision: revision, position: candidate.position, at: date)
        carResume.store.save(LibraryCarResumeEvidence(
            ownerDigest: LibraryCarResumeEvidence.digest(owner), entryID: item.entryID,
            revisionID: revision, carPortDigest: LibraryCarResume.digestCarPort(portUID),
            position: candidate.position, recordedAt: date))
    }

    func resumeInterruptedCar(
        _ evidence: LibraryCarResumeEvidence,
        ifCurrent: @escaping @MainActor () -> Bool
    ) async -> Bool {
        await prepare()
        guard ifCurrent() else { return false }
        guard model.localStateLoaded else { return false }
        guard model.outboxState.ownerVerified,
              carResume.validateEvidence(evidence, ownerToken: model.outboxState.ownerToken) else {
            carResume.invalidateEvidence(); return false
        }
        guard !model.accountQuarantined, model.media[evidence.entryID] == .onPhone,
              !model.isFinishedHere(evidence.entryID),
              let row = model.queued.first(where: { $0.id == evidence.entryID }),
              LibraryListing.completionDate(row, finished: model.logicalFinished) == nil else {
            carResume.invalidateEvidence(); return false
        }
        if let current = player.item {
            guard current.entryID == evidence.entryID,
                  current.cachedRevisionID == evidence.revisionID,
                  current.storyRequestID == nil,
                  player.status == .paused else { carResume.invalidateEvidence(); return false }
        }
        guard carResume.routeMatches(evidence), ifCurrent() else { return false }

        var outcome: LibraryStartOutcome = .superseded
        var routeDeclinedDuringAdmission = false
        await IntentDonor.shared.withoutDonatingPlay(of: evidence.entryID) {
            outcome = await model.startCached(
                row, kind: .carResume, requiredRevision: evidence.revisionID,
                requiredRawEntryID: evidence.entryID, carResumeFallbackPosition: evidence.position,
                onlyIf: { [weak self] player in
                    guard let self, ifCurrent() else { return false }
                    guard self.carResume.routeMatches(evidence) else {
                        routeDeclinedDuringAdmission = true
                        return false
                    }
                    guard
                          self.model.outboxState.ownerVerified,
                          self.carResume.validateEvidence(evidence, ownerToken: self.model.outboxState.ownerToken),
                          !self.model.accountQuarantined, self.model.media[evidence.entryID] == .onPhone,
                          !self.model.isFinishedHere(evidence.entryID),
                          let currentRow = self.model.queued.first(where: { $0.id == evidence.entryID }),
                          LibraryListing.completionDate(currentRow, finished: self.model.logicalFinished) == nil else { return false }
                    if let item = player.item {
                        return item.entryID == evidence.entryID && item.cachedRevisionID == evidence.revisionID
                            && item.storyRequestID == nil
                            && player.status == .paused
                    }
                    return true
                })
        }
        guard ifCurrent() else { return false }
        if outcome.opensNowPlaying { return true }
        if routeDeclinedDuringAdmission { return false }
        guard carResume.routeMatches(evidence) else { return false }
        var admittedRevision: RevisionID?
        if outcome == .declined {
            let walked = await model.cachedMediaEntries()
            guard ifCurrent(), carResume.routeMatches(evidence) else { return false }
            admittedRevision = await model.verifiedCachedMedia(
                evidence.entryID, token: model.commandState.token, walked: walked)?.revisionID
            guard ifCurrent(), carResume.routeMatches(evidence) else { return false }
        }
        let currentRow = model.queued.first(where: { $0.id == evidence.entryID })
        let invalidRow = currentRow == nil
            || currentRow.map { LibraryListing.completionDate($0, finished: model.logicalFinished) != nil } == true
            || model.backingEntryID(for: evidence.entryID) != evidence.entryID
        let invalidLoadedItem = player.item.map {
            $0.entryID != evidence.entryID || $0.cachedRevisionID != evidence.revisionID || $0.storyRequestID != nil
        } ?? false
        if !model.outboxState.ownerVerified
            || !carResume.validateEvidence(evidence, ownerToken: model.outboxState.ownerToken)
            || model.accountQuarantined
            || model.media[evidence.entryID] != .onPhone
            || model.isFinishedHere(evidence.entryID)
            || invalidRow || invalidLoadedItem
            || (outcome == .declined && admittedRevision != evidence.revisionID)
            || outcome == .failed(.missingMedia)
            || outcome == .failed(.unreadableFile) {
            carResume.invalidateEvidence()
        }
        return false
    }
}

import Foundation
import OSLog
import WiltedDomain
import WiltedLibrary

#if canImport(WiltedProducer)
import WiltedProducer
#endif

private let offersLog = Logger(subsystem: "com.zerodelta.wilted", category: "MacMedia")

struct WiltedMacPreparedOfferInput: Sendable, Equatable {
    var entryID: ItemID
    var audio: WiltedMacReadyAudio
    /// Captured each reconcile so disappearance, size changes and later arrival invalidate reuse.
    var fileSize: Int64?
}

struct WiltedMacOfferProjectionResult: Sendable {
    var offers: [String: LibraryMediaOffer]
    var reused: Bool
}

/// Reuses the last offer projection only when every current typed input and file-size check agrees.
enum WiltedMacOfferProjection {
    static func project(
        inputs: [WiltedMacPreparedOfferInput], existing: [String: LibraryMediaOffer], maximumByteCount: Int64,
        build: ([WiltedMacPreparedOfferInput]) -> [String: LibraryMediaOffer]
    ) -> WiltedMacOfferProjectionResult {
        let eligible = inputs.filter {
            $0.audio.byteCount <= maximumByteCount && $0.fileSize == $0.audio.byteCount
        }
        if existing.count == eligible.count, eligible.allSatisfy({ input in
            guard let offer = existing[input.entryID.rawValue] else { return false }
            let audio = input.audio
            return offer.entryID == input.entryID && offer.revisionID == audio.revisionID
                && offer.contentHash == audio.contentHash && offer.byteCount == audio.byteCount
                && offer.mediaType == audio.mediaType && offer.durationSeconds == audio.durationSeconds
                && offer.state == .available && offer.preparation == audio.preparation
        }) {
            return WiltedMacOfferProjectionResult(offers: existing, reused: true)
        }
        return WiltedMacOfferProjectionResult(offers: build(eligible), reused: false)
    }
}

// The available offers shown for every prepared Larder entry, and the transcripts published
// with the audio. Split from the request path so each file stays small.
extension WiltedMacMediaService {
    // MARK: - Available offers

    /// Learns the published offers once per launch, so neither a reconcile nor a request that
    /// arrives before one republishes or re-uploads what iCloud already holds.
    func seedOffers() async throws {
        guard !offersSeeded else { return }
        for offer in try await transport.mediaOffers() { offered[offer.entryID.rawValue] = offer }
        offersSeeded = true
    }

    func reconcile() async -> Bool {
        let prepared: [ItemID: WiltedMacReadyAudio]
        do {
            prepared = try await source.preparedQueuedAudio()
            try await seedOffers()
        } catch {
            lastFailure = String(describing: error)
            offersLog.error("Could not read the prepared Larder to publish offers: \(String(describing: error), privacy: .public)")
            return false
        }
        let inputs = prepared.sorted { $0.key.rawValue < $1.key.rawValue }.map { pair in
            WiltedMacPreparedOfferInput(
                entryID: pair.key, audio: pair.value, fileSize: Self.fileSize(pair.value.fileURL))
        }
        let projection = WiltedMacOfferProjection.project(
            inputs: inputs, existing: availableOffers, maximumByteCount: Self.maximumByteCount
        ) { eligible in
            var offers: [String: LibraryMediaOffer] = [:]
            for input in eligible {
                let audio = input.audio
                offers[input.entryID.rawValue] = try? LibraryMediaOffer(
                    entryID: input.entryID, revisionID: audio.revisionID, contentHash: audio.contentHash,
                    byteCount: audio.byteCount, mediaType: audio.mediaType, durationSeconds: audio.durationSeconds,
                    state: .available, preparation: audio.preparation)
            }
            return offers
        }
        let desired = projection.offers
        availableOffers = desired
        var succeeded = true
        // A `notReady` offer answers a request rather than describing the Larder, so it is left alone.
        for (raw, offer) in offered.sorted(by: { $0.key < $1.key }) where desired[raw] == nil && offer.state != .notReady {
            do {
                await withdrawTranscript(for: raw)
                try await transport.publishMedia(offer: .notReady(entryID: offer.entryID), fileURL: URL(fileURLWithPath: "/dev/null"))
                let changed = dropBooks(for: raw)
                offered[raw] = .notReady(entryID: offer.entryID)
                if changed { persistLogged() }
                offersLog.notice("Withdrew the offer for \(raw, privacy: .public): it left the Larder or is no longer prepared")
            } catch {
                succeeded = false
                offersLog.error("Could not withdraw the offer for \(raw, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
        for (raw, want) in desired.sorted(by: { $0.key < $1.key }) {
            if let current = offered[raw], current.revisionID == want.revisionID,
               current.contentHash == want.contentHash, current.byteCount == want.byteCount,
               current.mediaType == want.mediaType, current.preparation == want.preparation {
                if current.state == .available { continue }
                if current.state == .ready, published[raw] == want.revisionID?.rawValue { continue }
            }
            do {
                try await transport.publishMedia(offer: want, fileURL: URL(fileURLWithPath: "/dev/null"))
                // A transcript belongs to its revision; a republish of the same revision keeps it.
                if publishedTranscripts[raw] != want.revisionID?.rawValue { await withdrawTranscript(for: raw) }
                let changed = dropBooks(for: raw)
                offered[raw] = want
                if changed { persistLogged() }
            } catch {
                succeeded = false
                offersLog.error("Could not publish the available offer for \(raw, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
        await publishMissingTranscripts(for: desired)
        if succeeded {
            do {
                try await updatePreuploadTargets()
            } catch {
                succeeded = false
                lastFailure = String(describing: error)
                offersLog.error("Could not update pre-upload targets: \(String(describing: error), privacy: .public)")
            }
        }
        persistLogged()
        // Reconcile has now filled `availableOffers`: withdrawals may run, and a sweep catches
        // the entries they skipped until now.
        if !reconciledThisLaunch {
            reconciledThisLaunch = true
            scheduleSweep()
        }
        if succeeded {
            lastFailure = nil
            kickPreuploadPump()
        }
        return succeeded
    }

    /// Publishes the transcript of every prepared Larder entry that has one and is not yet published
    /// at its revision, without a request. A phone that downloaded audio before transcripts existed
    /// never asks again, so this is the only way it gets one. Entries without a transcript are left
    /// alone; a failure is logged and retried by the next reconcile.
    private func publishMissingTranscripts(for desired: [String: LibraryMediaOffer]) async {
        var pending: [ItemID: RevisionID] = [:]
        for (raw, offer) in desired {
            guard let revisionID = offer.revisionID, publishedTranscripts[raw] != revisionID.rawValue else { continue }
            pending[offer.entryID] = revisionID
        }
        guard !pending.isEmpty else { return }
        let found: [ItemID: LibraryTranscript]
        do { found = try await source.transcripts(for: pending) } catch {
            offersLog.error("Could not read transcripts to publish: \(String(describing: error), privacy: .public)")
            return
        }
        for (entryID, transcript) in found.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            guard transcript.revisionID == pending[entryID] else { continue }
            do {
                try await transport.publishTranscript(transcript)
                publishedTranscripts[entryID.rawValue] = transcript.revisionID.rawValue
                offersLog.notice("Published the transcript for \(entryID.rawValue, privacy: .public) without a request")
            } catch {
                offersLog.error("Transcript for \(entryID.rawValue, privacy: .public) was not published: \(String(describing: error), privacy: .public)")
            }
        }
    }

    // MARK: - Transcript (published with the audio, withdrawn with it)

    /// Publishes the Mac's transcript for `revisionID` once. A missing transcript, or a failure,
    /// never affects the audio: the transcript is retried by the next request for the entry.
    func publishTranscript(for entryID: ItemID, revisionID: RevisionID) async {
        if publishedTranscripts[entryID.rawValue] == revisionID.rawValue { return }
        do {
            guard let transcript = try await source.transcript(for: entryID, revisionID: revisionID) else {
                // A transcript left over from an older revision would never be asked for; drop it.
                await withdrawTranscript(for: entryID.rawValue)
                return
            }
            try await transport.publishTranscript(transcript)
            publishedTranscripts[entryID.rawValue] = revisionID.rawValue
            try persist()
            offersLog.notice("Published the transcript for \(entryID.rawValue, privacy: .public)")
        } catch {
            offersLog.error("Transcript for \(entryID.rawValue, privacy: .public) was not published: \(String(describing: error), privacy: .public)")
        }
    }

    /// Withdraws a held transcript, logging rather than failing; the audio flow must not depend on it.
    func withdrawTranscript(for entryID: String) async {
        do { try await removeTranscriptIfHeld(for: entryID) } catch {
            offersLog.error("Could not withdraw the transcript for \(entryID, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    func removeTranscriptIfHeld(for entryID: String) async throws {
        guard publishedTranscripts[entryID] != nil else { return }
        try await transport.removeTranscript(entryID: try ItemID(rawValue: entryID))
        publishedTranscripts[entryID] = nil
        try persist()
    }
}

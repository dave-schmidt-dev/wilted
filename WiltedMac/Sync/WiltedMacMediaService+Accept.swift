import Foundation
import OSLog
import WiltedDomain
import WiltedLibrary

#if canImport(WiltedProducer)
import WiltedProducer
#endif

private let acceptLog = Logger(subsystem: "com.zerodelta.wilted", category: "MacMedia")

extension WiltedMacMediaService {
    /// How long an applied acknowledgment id is kept. Longer than `maximumIntentAge`, so an id this
    /// Mac forgot is already too old to apply again.
    static let acceptedAckRetention: TimeInterval = 30 * 24 * 60 * 60

    /// One acknowledgment this Mac has applied, kept in the accounting file.
    struct AcceptedAck: Codable, Sendable, Equatable {
        var intentID: String
        var key: AssetKey
        var deviceID: String
        var acceptedAt: Date
    }

    /// Applies one `mediaCached` acknowledgment and saves it, or throws with nothing changed.
    ///
    /// Runs directly on the actor and never behind an upload, so the ack is durable before the
    /// caller records the intent in the ledger. The ack, the `delivered` mark and the accepted-ack
    /// entry change and are saved in one synchronous step with no await in it, so no other
    /// accounting change can interleave. An id already accepted, or older than
    /// `maximumIntentAge`, is skipped without a write: a replay can neither complete a later upload
    /// nor undo a withdrawal. An ack for an upload that has not booked yet is still accepted;
    /// `uploadAndBook` applies it when it books. Withdrawal is left to a sweep.
    func accept(_ intent: LibraryIntent) throws {
        guard case let .mediaCached(entryID, revisionID, deviceID) = intent.action else { return }
        let current = now()
        guard current.timeIntervalSince(intent.createdAt) <= Self.maximumIntentAge else {
            acceptLog.notice("Ignored ack \(intent.id, privacy: .public): older than the intent age limit")
            return
        }
        guard !acceptedAcks.contains(where: { $0.intentID == intent.id }) else {
            // A replay: the entry may have landed in a file whose folder sync was never confirmed
            // (an uncertain accept, then a restart). The caller records the ledger on success, so confirm first.
            try confirmAccountingDurable()
            return
        }
        let key = AssetKey(entryID: entryID.rawValue, revisionID: revisionID.rawValue)
        let saved = (records: records, delivered: delivered, acceptedAcks: acceptedAcks)
        delivered[entryID.rawValue] = revisionID.rawValue
        if var record = records[key] {
            record.acked.insert(deviceID)
            records[key] = record
        } else {
            acceptLog.notice("Ack from \(deviceID, privacy: .public) for \(entryID.rawValue, privacy: .public) matches no held asset yet")
        }
        let retained = current.addingTimeInterval(-Self.acceptedAckRetention)
        acceptedAcks.removeAll { $0.acceptedAt < retained }
        acceptedAcks.append(AcceptedAck(intentID: intent.id, key: key, deviceID: deviceID, acceptedAt: current))
        do { try persist(requireDurable: true) } catch {
            (records, delivered, acceptedAcks) = saved
            acceptLog.error("Ack \(intent.id, privacy: .public) was not saved and is not accepted: \(String(describing: error), privacy: .public)")
            throw error
        }
    }

    /// Marks `record` acknowledged by every device whose ack for its key was accepted after the
    /// upload began. An ack accepted before then belongs to an earlier copy and is left alone.
    func applyAcceptedAcks(to record: inout AssetRecord, uploadStartedAt started: Date) {
        for ack in acceptedAcks where ack.key == record.key && ack.acceptedAt > started {
            record.acked.insert(ack.deviceID)
        }
    }
}

import Foundation

/// What the worker's `cloud.execution` progress event says one execution cost.
struct WiltedCloudExecutionReport: Equatable, Sendable {
    static let stage = "cloud.execution"

    let executionName: String
    let seconds: Double
    /// True when the execution succeeded, so a result object was written and
    /// the job is paid for whether or not the transcript was saved locally.
    var succeeded = false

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
        return WiltedCloudExecutionReport(
            executionName: name, seconds: seconds, succeeded: object["state"] as? String == "succeeded")
    }
}

/// What one worker progress event tells the ledger about a Cloud job.
struct WiltedCloudJobNote: Equatable, Sendable {
    var executionName: String?
    var requestID: String?
    /// The episode's source hash and the admitted image digest, from the job's start record.
    var sourceHash: String?
    var imageDigest: String?
    /// The worker saved the transcript (`cloud.saved`).
    var saved = false
    /// The execution succeeded (from the `cloud.execution` report).
    var succeeded = false

    /// A request ID the worker made (`uuid4`), or nil.
    private static func validRequestID(_ text: String?) -> String? {
        text.flatMap { $0.wholeMatch(of: #/[0-9A-Fa-f-]{36}/#) != nil ? $0 : nil }
    }

    /// Reads the worker's structured Cloud records. `cloud.run` is the job's start: its
    /// request ID is a field, and its detail is JSON with the source hash and image digest
    /// (free text, such as a poll line, is never read). `cloud.submitted` carries the
    /// execution name and request ID as fields; `cloud.submit-unconfirmed` and `cloud.saved`
    /// carry the request ID; `cloud.execution` carries them in its JSON detail. Any other
    /// stage is nil.
    static func parse(
        stage: String, detail: String, executionName: String? = nil, requestID: String? = nil
    ) -> WiltedCloudJobNote? {
        let id = validRequestID(requestID)
        switch stage {
        case "cloud.run":
            var note = WiltedCloudJobNote(executionName: nil, requestID: id)
            if detail.hasPrefix("{"), detail.utf8.count <= 1_024,
               let object = (try? JSONSerialization.jsonObject(with: Data(detail.utf8))) as? [String: Any] {
                note.sourceHash = (object["sourceHash"] as? String).flatMap(boundedHash)
                note.imageDigest = (object["imageDigest"] as? String).flatMap {
                    $0.wholeMatch(of: #/sha256:[0-9a-f]{64}/#) != nil ? $0 : nil
                }
            }
            return note
        case "cloud.submitted":
            let name = executionName.flatMap { $0.wholeMatch(of: #/[a-z][a-z0-9-]{0,62}/#) != nil ? $0 : nil }
            return WiltedCloudJobNote(executionName: name, requestID: id)
        case "cloud.submit-unconfirmed":
            return WiltedCloudJobNote(executionName: nil, requestID: id)
        case "cloud.saved":
            return WiltedCloudJobNote(executionName: nil, requestID: id, saved: true)
        case WiltedCloudExecutionReport.stage:
            guard let report = WiltedCloudExecutionReport.parse(detail: detail) else { return nil }
            let object = (try? JSONSerialization.jsonObject(with: Data(detail.utf8))) as? [String: Any]
            let reported = validRequestID(object?["requestID"] as? String)
            return WiltedCloudJobNote(
                executionName: report.executionName, requestID: reported, succeeded: report.succeeded)
        default:
            return nil
        }
    }

    /// Merges the notes of one run, newest first, into one note (the first value of each field wins).
    static func merged(_ notes: [WiltedCloudJobNote]) -> WiltedCloudJobNote {
        var merged = WiltedCloudJobNote(executionName: nil, requestID: nil)
        for note in notes.reversed() {
            merged.executionName = merged.executionName ?? note.executionName
            merged.requestID = merged.requestID ?? note.requestID
            merged.sourceHash = merged.sourceHash ?? note.sourceHash
            merged.imageDigest = merged.imageDigest ?? note.imageDigest
            merged.saved = merged.saved || note.saved
            merged.succeeded = merged.succeeded || note.succeeded
        }
        return merged
    }

    /// A source hash from the worker: short, printable, no spaces.
    private static func boundedHash(_ text: String) -> String? {
        guard !text.isEmpty, text.count <= 128,
              text.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 32 && $0.value < 127 }) else { return nil }
        return text
    }
}

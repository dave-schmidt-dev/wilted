import Foundation

/// Coalesces loudness beats and tracks the journal writes for one run.
///
/// A progress callback must never block the worker, so each write is enqueued
/// rather than awaited where it is reported. The run drains them along with
/// the last buffered beat before announcing its outcome.
final class JournalWrites: @unchecked Sendable {
    /// Stages the worker re-emits on a timer, listed from the worker sources:
    /// - "ads.model.wait" (gpu_admission.py)
    /// - "ads.cut.render.progress" (cue_timing.py)
    /// - "audio.silence.detect.progress" (silence_trim.py)
    /// - "transcript.glossary.progress" (glossary.py)
    /// - "summary.wait" (transcript_summary.py)
    /// - "summary.model.verify" (transcript_summary.py)
    /// - "summary.load" (transcript_summary.py)
    /// - "summary.generate" (transcript_summary.py)
    static let heartbeatStages: Set<String> = [
        "ads.model.wait",
        "ads.cut.render.progress",
        "audio.silence.detect.progress",
        "transcript.glossary.progress",
        "summary.wait",
        "summary.model.verify",
        "summary.load",
        "summary.generate",
        "transcript.correct.wait",
    ]

    private static let loudnessPasses: Set<String> = [
        "audio.loudness.measure.progress",
        "audio.loudness.measure.level.progress",
        "audio.loudness.render.progress",
        "audio.loudness.verify.progress",
        "audio.loudness.correct.progress",
        "audio.loudness.verify.final.progress",
    ]
    private static let loudnessCheckpointInterval: TimeInterval = 15

    typealias Write = @Sendable (String) async -> Void

    private struct LoudnessPass {
        let stage: String
        let id: String
        var checkpointAt: Date
        var lastWrite: Task<Void, Never>
        var buffered: Write?
    }

    private let lock = NSLock()
    private var pending: [Task<Void, Never>] = []
    private var nextOrdinal = 0
    private var loudnessPass: LoudnessPass?
    private var closed = false

    func enqueue(stage: String, at emittedAt: Date, write: @escaping Write) {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        if var pass = loudnessPass, pass.stage == stage {
            if emittedAt.timeIntervalSince(pass.checkpointAt) >= Self.loudnessCheckpointInterval {
                pass.lastWrite = start(write, id: pass.id, after: pass.lastWrite)
                pass.checkpointAt = emittedAt
                pass.buffered = nil
            } else {
                pass.buffered = write
            }
            loudnessPass = pass
            return
        }

        // Diagnostic logs are independent of pass boundaries.
        if !stage.hasPrefix("log.") { finishLoudnessPass() }
        if Self.heartbeatStages.contains(stage) {
            start(write, id: "\(stage)#heartbeat")
            return
        }
        nextOrdinal += 1
        let id = "\(stage)#\(nextOrdinal)"
        let task = start(write, id: id)
        if Self.loudnessPasses.contains(stage) {
            loudnessPass = LoudnessPass(stage: stage, id: id, checkpointAt: emittedAt, lastWrite: task)
        }
    }

    // Called with the lock held. The task runs the write and publication outside the lock.
    @discardableResult
    private func start(_ write: @escaping Write, id: String, after previous: Task<Void, Never>? = nil) -> Task<Void, Never> {
        let task = Task {
            // Preserve emission order for updates to the same loudness row,
            // even if two emitted timestamps are identical.
            if let previous { await previous.value }
            await write(id)
        }
        pending.append(task)
        return task
    }

    private func finishLoudnessPass() {
        if let pass = loudnessPass, let buffered = pass.buffered {
            start(buffered, id: pass.id, after: pass.lastWrite)
        }
        loudnessPass = nil
    }

    func drain() async {
        for write in take() { await write.value }
    }

    private func take() -> [Task<Void, Never>] {
        lock.lock(); defer { lock.unlock() }
        closed = true
        finishLoudnessPass()
        let writes = pending
        pending = []
        return writes
    }
}

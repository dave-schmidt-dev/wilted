import Foundation

extension LibraryPlayer {
    /// Syncs the readout with the engine; the timer calls this while playing.
    func refreshPosition() {
        // A spoken bulletin holds the position as the checkpoint and its time is not listening time.
        guard item != nil, !isRemoteSeeking, speechHold == nil, !holdsOwnPosition else { return }
        guard status == .playing else { return }
        if !engine.isPlaying {
            if engineStoppedAt == nil {
                engineStoppedAt = ContinuousClock.now
                accrueListening()
                lastAccrual = nil
            }
            // Do not copy a stopped engine's stale or reset playhead into the saved checkpoint.
            guard let stoppedAt = engineStoppedAt,
                  stoppedAt.duration(to: .now) >= engineStopGrace else { return }
            pauseAfterEngineStopGrace()
            return
        }
        if engineStoppedAt != nil { lastAccrual = .now }
        engineStoppedAt = nil
        accrueListening()
        position = min(max(0, engine.currentTime), duration)
    }

    /// Reports listening time and caps gaps caused by a suspended app.
    func accrueListening() {
        guard status == .playing, let last = lastAccrual else { return }
        let now = ContinuousClock.now
        lastAccrual = now
        let gap = last.duration(to: now).components
        let wall = min(Double(gap.seconds) + Double(gap.attoseconds) / 1e18, Self.maxAccrual)
        onListened?(wall, rate)
    }
}

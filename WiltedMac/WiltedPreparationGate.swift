import Foundation

/// Admits one podcast preparation at a time and queues the rest in order.
///
/// Preparations share one GPU for transcription and the local summary. Two
/// preparations that both want it do not politely queue: each evicts the
/// other's resident model and then retries, and the one that loses the race
/// fails outright when its admission budget runs out. Three episodes
/// downloaded together would contend and fail while they knocked each other
/// down.
///
/// So the app admits one and makes the others wait. The waiting is explicit
/// rather than incidental: a queued caller suspends here, and its row says
/// `Queued` instead of sitting on `Preparing…` with nothing happening.
@MainActor
final class WiltedPreparationGate {
    /// One caller's place in line. `reserve(sequence:)` hands it out
    /// synchronously, so the order is fixed before the caller awaits anything.
    @MainActor final class Reservation {
        enum State { case waiting, granted, consumed }

        /// The request's persisted place in the click order. Reservations are
        /// kept sorted by this, so a run admitted after a relaunch still yields
        /// to the requests that were clicked before it.
        let sequence: Int
        fileprivate var state: State = .waiting
        fileprivate var continuation: CheckedContinuation<Bool, Never>?

        fileprivate init(sequence: Int) { self.sequence = sequence }
    }

    private var admitted = false
    private var waiters: [Reservation] = []

    /// True when a preparation holds the slot, so a new caller will wait.
    var isBusy: Bool { admitted }

    /// How many reservations are waiting behind the admitted one.
    var queueDepth: Int { waiters.count }

    /// Takes a place in line now, without suspending.
    ///
    /// `sequence` is the preparation request's persisted number. The waiting
    /// set is kept ordered by it rather than by arrival, because arrival here
    /// is download-completion order and the reader's requests were made in
    /// click order. A free slot is granted to the first reservation made on
    /// it: the sequence orders the waiters, it does not hold the slot for a
    /// request that has not asked yet.
    ///
    /// Every reservation must be consumed by `admit(_:)` or given back with
    /// `discard(_:)`, or it strands the slot or its place in line.
    func reserve(sequence: Int = 0) -> Reservation {
        let reservation = Reservation(sequence: sequence)
        if !admitted {
            admitted = true
            reservation.state = .granted
        } else {
            // Stable insertion: a later arrival with an equal sequence
            // queues behind the ones already waiting.
            let index = waiters.firstIndex { $0.sequence > sequence } ?? waiters.endIndex
            waiters.insert(reservation, at: index)
        }
        return reservation
    }

    /// Suspends until this reservation owns the only slot, and consumes it.
    ///
    /// Throws `CancellationError` if the caller is cancelled while queued, and
    /// leaves the queue at that moment rather than when the run ahead of it
    /// finishes: a cancelled row must clear now, not in ten minutes.
    func admit(_ reservation: Reservation) async throws {
        guard reservation.state != .consumed else { throw CancellationError() }
        if Task.isCancelled {
            discard(reservation)
            throw CancellationError()
        }
        if reservation.state == .waiting {
            let granted = await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    reservation.continuation = continuation
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.abandon(reservation) }
            }
            guard granted else {
                reservation.state = .consumed
                throw CancellationError()
            }
        }
        reservation.state = .consumed
        if Task.isCancelled {
            // The slot arrived for a caller that is already going away. Hand it
            // to the next in line rather than stranding it until the app quits.
            release()
            throw CancellationError()
        }
    }

    /// Reserves and awaits in one step, for a caller with nothing to do between.
    func admit(sequence: Int = 0) async throws {
        try await admit(reserve(sequence: sequence))
    }

    /// Gives a reservation back without running: leaves the line, or returns
    /// the slot if it was already granted.
    func discard(_ reservation: Reservation) {
        switch reservation.state {
        case .consumed: return
        case .granted:
            reservation.state = .consumed
            release()
        case .waiting:
            reservation.state = .consumed
            waiters.removeAll { $0 === reservation }
            reservation.continuation?.resume(returning: false)
            reservation.continuation = nil
        }
    }

    /// Gives the slot up, handing it directly to the longest-waiting caller.
    func release() {
        guard !waiters.isEmpty else {
            admitted = false
            return
        }
        // `admitted` stays true across the handover: the slot is never free
        // between these two lines, so a caller arriving now still queues.
        let next = waiters.removeFirst()
        next.state = .granted
        next.continuation?.resume(returning: true)
        next.continuation = nil
    }

    private func abandon(_ reservation: Reservation) {
        guard reservation.state == .waiting, reservation.continuation != nil else { return }
        discard(reservation)
    }
}

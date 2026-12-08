import Foundation
import XCTest
@testable import WiltedMac

@MainActor
final class WiltedPreparationGateTests: XCTestCase {
    func testOneCallerIsAdmittedAndTheRestQueueInOrder() async throws {
        // Three episodes downloaded together used to start three preparations,
        // which fought over the GPU until two of them failed. Now two wait.
        let gate = WiltedPreparationGate()
        var admitted: [String] = []

        try await gate.admit()
        admitted.append("first")

        let second = Task { @MainActor in
            try await gate.admit()
            admitted.append("second")
        }
        let third = Task { @MainActor in
            try await gate.admit()
            admitted.append("third")
        }
        await settle()

        XCTAssertEqual(admitted, ["first"])
        XCTAssertTrue(gate.isBusy)
        XCTAssertEqual(gate.queueDepth, 2)

        gate.release()
        try await second.value
        XCTAssertEqual(admitted, ["first", "second"])
        XCTAssertEqual(gate.queueDepth, 1)
        // The slot is never free between holders, so a caller arriving during
        // the handover queues rather than running alongside the one admitted.
        XCTAssertTrue(gate.isBusy)

        gate.release()
        try await third.value
        XCTAssertEqual(admitted, ["first", "second", "third"])

        gate.release()
        XCTAssertFalse(gate.isBusy)
        XCTAssertEqual(gate.queueDepth, 0)
    }

    func testCancellingAQueuedCallerLeavesTheQueueWithoutWaitingForTheRunAhead() async throws {
        // A cancelled row has to clear now. Chaining each waiter onto the task
        // ahead of it would be FIFO for free and would leave this row saying
        // `Queued` until a ten-minute preparation it no longer cares about is
        // finished, so the waiter is removed from the queue instead.
        let gate = WiltedPreparationGate()
        try await gate.admit()

        let queued = Task { @MainActor () -> Bool in
            do {
                try await gate.admit()
                return false
            } catch {
                return error is CancellationError
            }
        }
        await settle()
        XCTAssertEqual(gate.queueDepth, 1)

        queued.cancel()
        let cancelled = await queued.value

        XCTAssertTrue(cancelled)
        XCTAssertEqual(gate.queueDepth, 0)
        // The holder still holds: cancelling a waiter must not free the slot.
        XCTAssertTrue(gate.isBusy)
        gate.release()
        XCTAssertFalse(gate.isBusy)
    }

    func testAnAlreadyCancelledCallerNeverTakesTheSlot() async {
        let gate = WiltedPreparationGate()
        let task = Task { @MainActor () -> Bool in
            // Cancelled before it ever suspends; the free slot must survive it.
            while !Task.isCancelled { await Task.yield() }
            do {
                try await gate.admit()
                return false
            } catch {
                return error is CancellationError
            }
        }
        task.cancel()
        let cancelled = await task.value

        XCTAssertTrue(cancelled)
        XCTAssertFalse(gate.isBusy)
    }

    func testTheSlotIsHandedOnWhenItsWinnerHasAlreadyBeenCancelled() async throws {
        // The slot arrives for a caller that is going away. Handing it to the
        // next in line is the difference between one lost preparation and
        // every remaining one stranded at `Queued` until the app quits.
        let gate = WiltedPreparationGate()
        try await gate.admit()

        var reached: [String] = []
        let doomed = Task { @MainActor () -> Bool in
            do {
                try await gate.admit()
                reached.append("doomed")
                return false
            } catch {
                return error is CancellationError
            }
        }
        let next = Task { @MainActor in
            try await gate.admit()
            reached.append("next")
        }
        await settle()
        XCTAssertEqual(gate.queueDepth, 2)

        // Cancel and release in the same turn, so the doomed waiter is resumed
        // with the slot it can no longer use.
        doomed.cancel()
        gate.release()

        _ = await doomed.value
        try await next.value
        XCTAssertEqual(reached, ["next"])
        gate.release()
        XCTAssertFalse(gate.isBusy)
    }

    func testAFreeSlotAdmitsAHigherSequenceWithoutWaitingForALowerOneToArrive() async throws {
        // Every existing test here calls `admit()` at its default `sequence: 0`,
        // so none of them exercise a free slot receiving a non-zero sequence
        // while a lower one is still outstanding. The gate has no visibility
        // into a sequence that never calls `admit`, so a free slot goes to
        // whichever eligible caller reaches it -- sequence only orders the
        // waiters already at the gate, it does not hold the slot open for a
        // number that has not shown up yet.
        let gate = WiltedPreparationGate()
        try await gate.admit(sequence: 5)
        XCTAssertTrue(gate.isBusy)
        XCTAssertEqual(gate.queueDepth, 0, "the higher sequence took the free slot immediately")

        var admitted: [Int] = []
        let lower = Task { @MainActor in
            try await gate.admit(sequence: 1)
            admitted.append(1)
        }
        await settle()
        XCTAssertEqual(gate.queueDepth, 1, "the lower sequence queues behind the one already admitted")
        XCTAssertTrue(admitted.isEmpty)

        gate.release()
        try await lower.value
        XCTAssertEqual(admitted, [1])
    }

    func testReservationsFixTheOrderBeforeAnyCallerAwaits() async throws {
        // Three requests reserve in one synchronous burst, out of sequence
        // order, then reach `admit` in yet another order. The reservation, not
        // the arrival at `admit`, decides who runs next.
        let gate = WiltedPreparationGate()
        let holder = gate.reserve(sequence: 0)
        try await gate.admit(holder)

        let late = gate.reserve(sequence: 30)
        let early = gate.reserve(sequence: 10)
        let middle = gate.reserve(sequence: 20)
        XCTAssertEqual(gate.queueDepth, 3, "a reservation is a place in line from the moment it is made")

        var admitted: [Int] = []
        let tasks = [middle, late, early].map { reservation in
            Task { @MainActor in
                try await gate.admit(reservation)
                admitted.append(reservation.sequence)
            }
        }
        await settle()
        XCTAssertTrue(admitted.isEmpty)

        for _ in tasks {
            gate.release()
            await settle()
        }
        for task in tasks { try await task.value }
        XCTAssertEqual(admitted, [10, 20, 30])
    }

    func testAReservationOnAFreeSlotOwnsItBeforeItAwaits() async throws {
        let gate = WiltedPreparationGate()
        let first = gate.reserve(sequence: 4)
        XCTAssertTrue(gate.isBusy)
        let second = gate.reserve(sequence: 1)
        XCTAssertEqual(gate.queueDepth, 1, "the free slot belongs to the first reservation made on it")

        try await gate.admit(first)
        gate.release()
        try await gate.admit(second)
        gate.release()
        XCTAssertFalse(gate.isBusy)
    }

    func testCancellingBeforeAdmitReturnsTheSlotOrTheQueuePlace() async throws {
        let gate = WiltedPreparationGate()
        let owner = gate.reserve(sequence: 1)
        let waiting = gate.reserve(sequence: 2)

        // The owner is cancelled before it reaches `admit`: the slot passes on.
        let cancelledOwner = Task { @MainActor () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            do { try await gate.admit(owner); return false } catch { return error is CancellationError }
        }
        let cancelled = await cancelledOwner.value
        XCTAssertTrue(cancelled)
        try await gate.admit(waiting)
        XCTAssertEqual(gate.queueDepth, 0)
        gate.release()
        XCTAssertFalse(gate.isBusy)

        // Discarding a queued reservation removes it without freeing the slot.
        let holder = gate.reserve(sequence: 1)
        let queued = gate.reserve(sequence: 2)
        gate.discard(queued)
        XCTAssertEqual(gate.queueDepth, 0)
        XCTAssertTrue(gate.isBusy)
        try await gate.admit(holder)
        gate.release()
        XCTAssertFalse(gate.isBusy)
    }

    /// Lets every already-spawned task reach its suspension point.
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }
}

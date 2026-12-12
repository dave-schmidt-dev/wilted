import Foundation
import XCTest
@testable import WiltedLibrary

/// The intervals pin sync cadence. A change to any of them is a decision about how hard the
/// app hits CloudKit, so each is pinned here and must be changed on purpose.
final class SyncCadenceTests: XCTestCase {
    /// One table of every literal interval and count. Each case names itself in its failure message, and a
    /// failing case does not stop the others.
    func testEveryDeviceHasOneThirtySecondTick() {
        let seconds: [(String, TimeInterval, TimeInterval)] = [
            ("tickInterval", SyncCadence.tickInterval, 30),
            // Everything periodic is the tick or a multiple of it; nothing is faster.
            ("pollInterval equals the tick", SyncCadence.pollInterval, SyncCadence.tickInterval),
            ("playingPublishInterval equals the tick", SyncCadence.playingPublishInterval, SyncCadence.tickInterval),
            ("phoneObserveInterval equals the tick", SyncCadence.phoneObserveInterval, SyncCadence.tickInterval),
            ("pollInterval", SyncCadence.pollInterval, 30),
            ("phoneIdleInterval", SyncCadence.phoneIdleInterval, 3600),
            ("playingPublishInterval", SyncCadence.playingPublishInterval, 30),
            ("phoneObserveInterval", SyncCadence.phoneObserveInterval, 30),
            ("storedPositionRefreshInterval", SyncCadence.storedPositionRefreshInterval, 60),
            ("macTickInterval", SyncCadence.macTickInterval, 2),
            ("backoffBase", SyncCadence.backoffBase, 5),
            ("backoffCap", SyncCadence.backoffCap, 300),
        ]
        for (label, actual, expected) in seconds {
            XCTAssertEqual(actual, expected, label)
        }
        let counts: [(String, Int, Int)] = [
            ("phoneStateEveryRounds", SyncCadence.phoneStateEveryRounds, 10),
            ("rediscoverEveryCyclesWithPeers", SyncCadence.rediscoverEveryCyclesWithPeers, 40),
            ("rediscoverEveryCycles", SyncCadence.rediscoverEveryCycles, 4),
        ]
        for (label, actual, expected) in counts {
            XCTAssertEqual(actual, expected, label)
        }
    }

    func testPinnedIdleRoundBudgets() {
        XCTAssertEqual(SyncCadence.macIdleRequestsPerHour, 120)
        XCTAssertEqual(SyncCadence.phoneIdlePushRoundsPerHour, 12)
        XCTAssertEqual(SyncCadence.phoneIdleTimerRoundsPerHour, 1)
        XCTAssertEqual(Int(3600 / SyncCadence.pollInterval), SyncCadence.macIdleRequestsPerHour)
        XCTAssertEqual(Int(3600 / SyncCadence.phoneIdlePushInterval), SyncCadence.phoneIdlePushRoundsPerHour)
        XCTAssertEqual(Int(3600 / SyncCadence.phoneIdleInterval), SyncCadence.phoneIdleTimerRoundsPerHour)
    }

    /// The intentional idle-cadence change: the phone's idle timer rounds once an hour, while the
    /// five-minute idle push spacing and paused-car check stay separate.
    func testThePhonesIdleTimerIsOneRoundAnHour() {
        XCTAssertEqual(SyncCadence.phoneIdleInterval, 3600)
        XCTAssertEqual(SyncCadence.phoneIdlePushInterval, 300)
        XCTAssertEqual(SyncCadence.phoneCarPlayPausedInterval, 300)
        XCTAssertEqual(SyncCadence.phoneIdleTimerRoundsPerHour, 1)
    }

    func testAPlayingRecordIsDeadOnlyAfterThreePublishCadences() {
        XCTAssertEqual(SyncCadence.staleAfter, 90)
        XCTAssertEqual(HandoffResolver.staleAfter, SyncCadence.staleAfter)
        XCTAssertGreaterThan(SyncCadence.staleAfter, SyncCadence.playingPublishInterval * 2)
    }

    func testAdvancingAPlayingPositionIsBoundedByOneAndAHalfCadences() {
        XCTAssertEqual(SyncCadence.maxPlayingAdvance, 45)
        XCTAssertLessThan(SyncCadence.maxPlayingAdvance, SyncCadence.staleAfter)
    }

    func testTheCoordinatorPublishesOnTheCadence() {
        XCTAssertEqual(HandoffCoordinator.Configuration().publishInterval, SyncCadence.playingPublishInterval)
        XCTAssertEqual(HandoffCoordinator.Configuration().settleDelay, SyncCadence.takeoverSettleDelay)
    }
}

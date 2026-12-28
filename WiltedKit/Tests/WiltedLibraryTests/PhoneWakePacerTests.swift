import Foundation
import XCTest
@testable import WiltedLibrary

final class PhoneWakePacerTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    func testANewPacerStartsWithAPendingWakeDueAtOnce() {
        let pacer = PhoneWakePacer()
        XCTAssertTrue(pacer.isPending)
        XCTAssertNil(pacer.lastWakeAt)
        XCTAssertTrue(pacer.isDue(at: start))
    }

    func testASentWakeIsNotDueAtEveryLaterTimeWithNoNewChange() {
        var pacer = PhoneWakePacer()
        pacer.recordWakeSent(at: start)
        XCTAssertFalse(pacer.isPending)
        for offset in [0.0, 1, 1199, 1200, 3600, 86_400] as [TimeInterval] {
            XCTAssertFalse(pacer.isDue(at: start.addingTimeInterval(offset)), "offset \(offset)")
        }
    }

    func testAChangeBeforeTheSpacingIsNotDueUntilTheSpacingPasses() {
        var pacer = PhoneWakePacer()
        pacer.recordWakeSent(at: start)
        pacer.recordChange()
        XCTAssertTrue(pacer.isPending)
        XCTAssertFalse(pacer.isDue(at: start.addingTimeInterval(1199)))
        XCTAssertTrue(pacer.isDue(at: start.addingTimeInterval(1200)))
        XCTAssertTrue(pacer.isDue(at: start.addingTimeInterval(1201)))
    }

    func testLearningAnExistingWakeKeepsThePendingWakeAndSpacesTheNextOne() {
        var pacer = PhoneWakePacer()
        let existing = start.addingTimeInterval(-300)
        pacer.learnLastWake(at: existing)
        XCTAssertTrue(pacer.isPending)
        XCTAssertFalse(pacer.isDue(at: start))
        XCTAssertFalse(pacer.isDue(at: start.addingTimeInterval(899)))
        XCTAssertTrue(pacer.isDue(at: start.addingTimeInterval(900)))
    }

    func testTheCadencePinsPhoneWakePacing() {
        XCTAssertEqual(SyncCadence.phoneWakeMinimumSpacing, 1200)
        XCTAssertEqual(SyncCadence.phoneWakesPerHour, 3)
        XCTAssertEqual(SyncCadence.phoneWakeRequestTimeout, 10)
        XCTAssertEqual(Int(3600 / SyncCadence.phoneWakeMinimumSpacing), SyncCadence.phoneWakesPerHour)
    }
}

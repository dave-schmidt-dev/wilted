import Foundation
import XCTest
@testable import WiltedMac

@MainActor
final class WiltedBackgroundClockHandoffTests: XCTestCase {
    func testContendedLockProbeNamesTheActualBlockingLock() throws {
        let directory = wiltedTemporaryDirectory("background-clock-contended-lock")
        try WiltedBackgroundOwner.prepareDirectory(directory)

        let installation = try XCTUnwrap(WiltedBackgroundOwner.tryInstallationLock(in: directory))
        let blockedByInstall = WiltedBackgroundOwner(directory: directory)
        XCTAssertFalse(try blockedByInstall.tryBackgroundOwnership())
        XCTAssertEqual(try blockedByInstall.contendedBackgroundLockName(), WiltedBackgroundOwner.installationLockName)
        installation.release()

        let library = try XCTUnwrap(WiltedBackgroundOwner.tryLibraryLock(in: directory))
        let blockedByLibrary = WiltedBackgroundOwner(directory: directory)
        XCTAssertFalse(try blockedByLibrary.tryBackgroundOwnership())
        XCTAssertEqual(try blockedByLibrary.contendedBackgroundLockName(), WiltedBackgroundOwner.libraryLockName)
        library.release()
    }

    func testOneOffMainWaiterCoalescesAndReleasesBeforeRetry() async throws {
        let directory = wiltedTemporaryDirectory("background-clock-lock-wait")
        let blocker = WiltedBackgroundOwner(directory: directory)
        XCTAssertTrue(try blocker.tryBackgroundOwnership())
        let handoff = WiltedBackgroundClockHandoff(directory: directory)

        let first = Task { @MainActor in
            await handoff.waitForRelease(of: WiltedBackgroundOwner.libraryLockName)
        }
        await Task.yield()
        let second = Task { @MainActor in
            await handoff.waitForRelease(of: WiltedBackgroundOwner.libraryLockName)
        }
        await Task.yield()
        blocker.release()

        let firstResult = await first.value
        let secondResult = await second.value
        XCTAssertTrue(firstResult)
        XCTAssertTrue(secondResult)
        let retryLock = try XCTUnwrap(WiltedBackgroundOwner.tryLibraryLock(in: directory))
        retryLock.release()
    }

    func testParkedOwnerDoesNotBlockIndependentAlarmsOrAccumulatePreviousDays() async throws {
        let directory = wiltedTemporaryDirectory("background-clock-parked")
        let blocker = WiltedBackgroundOwner(directory: directory)
        XCTAssertTrue(try blocker.tryBackgroundOwnership())
        let handoff = WiltedBackgroundClockHandoff(directory: directory)
        let opening = Date()
        let report = opening.addingTimeInterval(3600)
        let finished = expectation(description: "latest two alarms handed back")
        finished.expectedFulfillmentCount = 2
        var resumed: [WiltedScheduleClock.Event] = []
        let resume: @MainActor (WiltedScheduleClock.Event) async -> Void = { event in
            resumed.append(event)
            finished.fulfill()
        }
        handoff.enqueue(.offPeak(opening: opening.addingTimeInterval(-86400)),
                        blockedBy: WiltedBackgroundOwner.installationLockName, resume: resume)
        await Task.yield()
        handoff.enqueue(.report(scheduled: report), blockedBy: WiltedBackgroundOwner.libraryLockName, resume: resume)
        handoff.enqueue(.offPeak(opening: opening), blockedBy: WiltedBackgroundOwner.libraryLockName, resume: resume)
        handoff.enqueue(.offPeak(opening: opening), blockedBy: WiltedBackgroundOwner.libraryLockName, resume: resume)
        XCTAssertTrue(resumed.isEmpty)
        blocker.release()
        await fulfillment(of: [finished], timeout: 3)
        XCTAssertEqual(resumed, [.offPeak(opening: opening), .report(scheduled: report)])
    }

    func testInvalidationMakesAWaiterResultStale() async throws {
        let directory = wiltedTemporaryDirectory("background-clock-stale-wait")
        let blocker = WiltedBackgroundOwner(directory: directory)
        XCTAssertTrue(try blocker.tryBackgroundOwnership())
        let handoff = WiltedBackgroundClockHandoff(directory: directory)
        let result = Task { @MainActor in
            await handoff.waitForRelease(of: WiltedBackgroundOwner.libraryLockName)
        }
        await Task.yield()
        handoff.invalidate()
        blocker.release()

        let accepted = await result.value
        XCTAssertFalse(accepted)
    }
}

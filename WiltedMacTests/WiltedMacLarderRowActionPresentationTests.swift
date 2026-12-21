import XCTest
@testable import WiltedMac

final class WiltedMacLarderRowActionPresentationTests: XCTestCase {
    func testDeferredRowOffersPrepareNowAndSaysItIsWaitingForOffPeak() {
        let row = WiltedMacLarderRowActionPresentation(kind: .deferredForOffPeak, location: "Google Cloud")
        XCTAssertEqual(row.buttonTitle, "Prepare now")
        XCTAssertEqual(row.statusLine, "Waiting for off-peak · Google Cloud")
        XCTAssertEqual(row.accessibilityLabel(episodeTitle: "Ep"), "Prepare Ep now")
        XCTAssertFalse(row.help.isEmpty)
    }

    func testPlainQueuedRowOffersCancelAndSaysItIsQueued() {
        let row = WiltedMacLarderRowActionPresentation(kind: .queued, location: "On this Mac")
        XCTAssertEqual(row.buttonTitle, "Cancel")
        XCTAssertEqual(row.statusLine, "Queued · On this Mac")
        XCTAssertEqual(row.accessibilityLabel(episodeTitle: "Ep"), "Cancel preparing Ep")
        XCTAssertFalse(row.help.isEmpty)
    }

    func testStatusLinesDifferAndNeverRepeatTheButtonTitle() {
        let deferred = WiltedMacLarderRowActionPresentation(kind: .deferredForOffPeak, location: "Google Cloud")
        let queued = WiltedMacLarderRowActionPresentation(kind: .queued, location: "Google Cloud")
        XCTAssertNotEqual(deferred.statusLine, queued.statusLine)
        for row in [deferred, queued] {
            XCTAssertNotEqual(row.statusLine, row.buttonTitle)
            XCTAssertFalse(row.statusLine.hasPrefix(row.buttonTitle))
        }
    }

    func testQueuedStatusMatchesTheLocationQueuedLabel() {
        let row = WiltedMacLarderRowActionPresentation(
            kind: .queued, location: WiltedTranscriptionLocation.googleCloud.settingsControlLabel)
        XCTAssertEqual(row.statusLine, WiltedTranscriptionLocation.googleCloud.queuedLabel)
    }
}

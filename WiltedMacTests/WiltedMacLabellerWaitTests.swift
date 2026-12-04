import Foundation
import XCTest
import WiltedDomain
import WiltedLibrary
import WiltedProducer
@testable import WiltedMac

/// Pure wording for labelling waits: published detail, Mac row, and stamp lines.
final class WiltedMacLabellerWaitTests: XCTestCase {
    private let retry = Date(timeIntervalSince1970: 1_700_000_000)
    private let formatTime: (Date) -> String = { _ in "9:41 AM" }
    private let longTime: (Date) -> String = { _ in
        String(repeating: "x", count: 80) + " AM"
    }

    private let providerReasons: [(WorkTicketDeferralReason, String)] = [
        (.providerRateLimited, "Too many requests"), (.providerUnavailable, "Service unavailable"),
        (.providerUsageLimit, "Provider usage limit")
    ]

    func testProviderWaitsCarryTimeAndCountInPublishedDetailAndStamp() {
        for (reason, label) in providerReasons {
            for count in [0, 1, 4] {
                let detail = WiltedMacLabellerWait.publishedDetail(
                    reason: reason, retryAt: retry, waitCount: count, formatTime: formatTime)
                XCTAssertTrue(detail.hasPrefix("\(label). Retrying at 9:41 AM."),
                              "\(reason) count \(count): \(detail)")
                switch count {
                case 0: XCTAssertFalse(detail.contains("Tried"))
                case 1: XCTAssertTrue(detail.hasSuffix(" Tried once so far."))
                default: XCTAssertTrue(detail.hasSuffix(" Tried \(count) times so far."))
                }
                XCTAssertLessThanOrEqual(detail.utf8.count, LibraryPreparationStatus.maximumDetailBytes)

                let wait = LabellingWait(
                    state: .deferred, failureKind: reason.rawValue,
                    nextEligibleAt: Timestamp(retry), deferralCount: count
                )!
                let stamp = WiltedMacPreparationStamp.make(
                    outcome: nil, readyRevisionID: nil, runs: [],
                    labellingWait: wait, formatTime: formatTime
                )
                XCTAssertEqual(stamp?.labellingWait, detail)
                XCTAssertEqual(stamp?.phoneNote, WiltedMacLabellerWait.phoneNote)
                XCTAssertEqual(
                    stamp?.displayText,
                    detail + "\n" + WiltedMacLabellerWait.phoneNote
                )
            }
        }
    }

    func testDailyCapWaitOmitsCountAndUsesItsOwnSentence() {
        for count in [0, 1, 9] {
            let detail = WiltedMacLabellerWait.publishedDetail(
                reason: .dailyRequestCap, retryAt: retry, waitCount: count, formatTime: formatTime)
            XCTAssertEqual(
                detail,
                "Daily ad-check limit reached. Retrying at 9:41 AM."
            )
            XCTAssertFalse(detail.contains("Tried"))
        }
    }

    func testPublishedDetailStaysWithinByteLimitForLongLocaleTime() {
        let detail = WiltedMacLabellerWait.publishedDetail(
            reason: .providerUnavailable, retryAt: retry, waitCount: 12, formatTime: longTime)
        XCTAssertLessThanOrEqual(detail.utf8.count, LibraryPreparationStatus.maximumDetailBytes)
        XCTAssertTrue(detail.contains("Service unavailable."))
    }

    func testRowLabelsStayShortAndDistinctByReason() {
        for (reason, label) in providerReasons {
            XCTAssertEqual(WiltedMacLabellerWait.rowLabel(
                reason: reason, retryAt: retry, formatTime: formatTime), "\(label) · retrying 9:41 AM")
            XCTAssertEqual(WiltedMacModel.preparationLabel(for: .init(
                stage: "ads.label.wait", detail: label)), label)
        }
        XCTAssertEqual(
            WiltedMacLabellerWait.rowLabel(
                reason: .dailyRequestCap, retryAt: retry, formatTime: formatTime),
            "Daily ad-check limit reached · retrying 9:41 AM"
        )
    }

    func testPublicationMapsLabellingDeferralToWaitingAndOffPeakStaysQueued() throws {
        let now = Timestamp(retry)
        let wait = LabellingWait(
            state: .deferred, failureKind: WorkTicketDeferralReason.providerUsageLimit.rawValue,
            nextEligibleAt: now, deferralCount: 1
        )!
        let waiting = try XCTUnwrap(WiltedMacPreparationPublication.status(
            .init(requestSequence: 4, attemptCount: 2, state: .deferred, updatedAt: now,
                  labellingWait: wait),
            formatTime: formatTime
        ))
        XCTAssertEqual(waiting.state, .waiting)
        XCTAssertEqual(waiting.stage, "ads.label.wait")
        XCTAssertEqual(waiting.attemptID, "generation-4-2")
        XCTAssertEqual(
            waiting.detail,
            "Provider usage limit. Retrying at 9:41 AM. Tried once so far."
        )
        XCTAssertFalse(waiting.detail.contains(WiltedMacLabellerWait.phoneNote))

        let offPeak = try XCTUnwrap(WiltedMacPreparationPublication.status(
            .init(requestSequence: 4, attemptCount: 2, state: .deferred, updatedAt: now)
        ))
        XCTAssertEqual(offPeak.state, .queued)
        XCTAssertEqual(offPeak.detail, "Waiting to prepare.")
    }

    @MainActor
    func testStaleOrNonDeferredTicketShowsNoWaitingStampLines() throws {
        XCTAssertNil(WiltedMacPreparationStamp.make(
            outcome: nil, readyRevisionID: nil, runs: [], labellingWait: nil),
                     "an off-peak deferral with no run at all shows no waiting stamp")
        let itemID = try ItemID(rawValue: "item-" + String(repeating: "b", count: 64))
        let requestID = WiltedMacModel.podcastRequestPrefix + itemID.rawValue
        let when = Timestamp(retry)
        let staleWait = PreparationJournalEntry(
            id: requestID + "|wait", itemID: itemID, requestID: requestID,
            status: try PreparationStatus(
                stage: .assembling, detail: "old wait", cancellable: true,
                emittedAt: when, step: "ads.label.wait"))
        let run = PreparationRunSummary(
            requestID: requestID, itemID: itemID, startedAt: when, updatedAt: when,
            stage: .assembling, detail: "old wait", fraction: nil, isTerminal: false,
            outcome: nil, failure: nil, entries: [staleWait])
        let stamp = WiltedMacPreparationStamp.make(
            outcome: nil, readyRevisionID: nil, runs: [run], labellingWait: nil)
        XCTAssertNil(stamp?.labellingWait)
        XCTAssertNil(stamp?.phoneNote)
        XCTAssertNil(stamp)
    }
}

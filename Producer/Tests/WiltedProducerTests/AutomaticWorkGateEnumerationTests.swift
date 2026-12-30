import Foundation
import XCTest

/// Walks the Mac app's source and checks that every start of a download or a
/// preparation is either the owner's own action (listed below, with the reason)
/// or marked automatic, and that the automatic marker reaches the one gate that
/// leaves a possible-duplicate flag alone. A new call site fails here until it
/// is classified, so a new automatic path cannot slip past the flag.
final class AutomaticWorkGateEnumerationTests: XCTestCase {
    /// Every function that starts a transfer or a preparation, directly or in bulk. Recovery of a
    /// claim an earlier launch left (`startClaimedDownload`) and the two settings-driven bulk
    /// actions are here too, because they are where an automatic marker is most easily dropped.
    private static let sinks = [
        "downloadEpisode", "prepareEpisode", "prepareDeferredEpisodeNow", "startClaimedDownload",
        "downloadAllAvailableLarderEpisodes", "prepareAllDownloadedLarderEpisodes",
        // Starts transfers whose claims were taken already. It carries no automatic marker, so every
        // caller is listed below and must hold a claim the flag-aware store took.
        "startClaimedDownloads",
    ]

    /// Calls made because the owner pressed something, or that carry a store
    /// claim already taken through the flag-aware claim. Count per file and call.
    private static let ownerOrClaimed: [String: Int] = [
        // A download the store already claimed through the flag-aware claim.
        "EpisodeAdmissionService.swift|downloadEpisode": 1,
        // The Larder's "Download all" and "Prepare all" buttons. The settings call the same two
        // actions with the automatic marker, in WiltedMacModel+Automation.swift.
        "WiltedMacLarderView+Sections.swift|downloadAllAvailableLarderEpisodes": 1,
        "WiltedMacLarderView+Sections.swift|prepareAllDownloadedLarderEpisodes": 1,
        // Buttons on a Larder row: Download, Prepare, Retry, and the Queued override.
        "WiltedMacLarderView+Rows.swift|downloadEpisode": 1,
        "WiltedMacLarderView+Rows.swift|prepareEpisode": 2,
        "WiltedMacLarderView+Rows.swift|prepareDeferredEpisodeNow": 1,
        // `wilted-ctl download` and `wilted-ctl prepare`: the owner's command, naming one episode.
        // Prepare starts a downloaded episode, or a kept one Google Cloud downloads itself.
        "WiltedMacControlCommands+Episodes.swift|downloadEpisode": 1,
        "WiltedMacControlCommands+Episodes.swift|prepareEpisode": 2,
        // The Queued override itself; the bulk pass skips a flagged row before it.
        "WiltedMacModel+Downloads.swift|prepareEpisode": 1,
        "WiltedMacModel+LarderBulkWork.swift|prepareDeferredEpisodeNow": 1,
        // Retry from the activity list.
        "WiltedMacModel+PreparationDispatch.swift|prepareEpisode": 1,
        // Work > Retry revalidates the failed queued episode before the explicit restart.
        "WiltedMacModel+PreparationProgress.swift|prepareEpisode": 1,
        "WiltedMacModel+PrepareAgain.swift|prepareEpisode": 1,
        // The owner's Prepare on a kept episode with no local audio; `prepareEpisode` only comes
        // here when the call is not automatic.
        "WiltedMacModel+CloudKeepActions.swift|downloadEpisode": 1,
        // Retry and Download again from a row.
        "WiltedMacModel+Subscriptions.swift|downloadEpisode": 2,
        // Callers of the plural start. Each one's claim came from a store call that checks the flag
        // itself (a refresh, a feed rule, a policy change, the slots a Skip freed, or the catch-up
        // after the owner's own "Different"), so the start needs no marker of its own.
        "WiltedMacModel+Episodes.swift|startClaimedDownloads": 2,
        "WiltedMacModel+FeedRules.swift|startClaimedDownloads": 1,
        "WiltedMacModel+PossibleDuplicates.swift|startClaimedDownloads": 3,
        "EpisodeAdmissionService.swift|startClaimedDownloads": 1,
    ]

    private var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    private func macSources() throws -> [(name: String, text: String)] {
        let base = root.appendingPathComponent("WiltedMac")
        let walker = try XCTUnwrap(FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil))
        return try (walker.allObjects as? [URL] ?? []).filter { $0.pathExtension == "swift" }.map {
            ($0.lastPathComponent, try String(contentsOf: $0, encoding: .utf8))
        }
    }

    /// Every call of a sink: its file, its name, and the text between the parentheses.
    private func calls(in sources: [(name: String, text: String)]) -> [(file: String, name: String, args: String)] {
        let pattern = try! NSRegularExpression(pattern: "\\b(" + Self.sinks.joined(separator: "|") + ")\\(")
        var found: [(String, String, String)] = []
        for (file, text) in sources {
            let ns = text as NSString
            for match in pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let before = ns.substring(with: NSRange(location: max(0, match.range.location - 12),
                                                        length: min(12, match.range.location)))
                if before.range(of: "func\\s+$", options: .regularExpression) != nil { continue }
                var depth = 1
                var index = match.range.location + match.range.length
                while depth > 0, index < ns.length {
                    let ch = ns.character(at: index)
                    if ch == 40 { depth += 1 } else if ch == 41 { depth -= 1 }
                    index += 1
                }
                let start = match.range.location + match.range.length
                found.append((file, ns.substring(with: match.range(at: 1)),
                              ns.substring(with: NSRange(location: start, length: max(0, index - 1 - start)))))
            }
        }
        return found
    }

    func testEveryStartOfDownloadOrPreparationIsOwnerChosenOrAutomaticAndGated() throws {
        let sources = try macSources()
        XCTAssertGreaterThan(sources.count, 100, "the scan must really read the Mac sources")
        var unmarked: [String: Int] = [:]
        for call in calls(in: sources) {
            // A run that waited for the Cloud limit keeps the marker it was first started with.
            let marked = ["automatic: true", "automatic: automatic", "automatic: waiter.automatic"]
                .contains { call.args.contains($0) }
            if !marked { unmarked["\(call.file)|\(call.name)", default: 0] += 1 }
        }
        XCTAssertEqual(
            unmarked, Self.ownerOrClaimed,
            "a start of a download or preparation is neither marked automatic nor on the owner's list"
        )
    }

    func testTheGateIsReachedAtEverySink() throws {
        let sources = Dictionary(uniqueKeysWithValues: try macSources().map { ($0.name, $0.text) })
        func source(_ name: String) throws -> String { try XCTUnwrap(sources[name], name) }

        let gate = try source("WiltedMacModel+AutomaticWorkGate.swift")
        XCTAssertTrue(gate.contains("automaticWorkGate(episodeID) != .clear"), "unknown blocks like held")
        XCTAssertTrue(gate.contains("guard let held = possibleDuplicateHeldIDs else { return store != nil ? .unknown : .clear }"),
                      "an unreadable list is unknown, not clear")
        XCTAssertTrue(gate.contains("?? true"), "a failed fresh read blocks")
        XCTAssertTrue(gate.contains("guard automaticWorkGate(episodeID) == .held else { return }"),
                      "an unreadable list gives up no waiting work")

        // Recovery of a claim an earlier launch left behind goes through the gate twice: the list
        // it offers leaves flagged episodes out, and the start itself asks again.
        let library = try source("WiltedMacModel+Library.swift")
        XCTAssertTrue(
            library.contains("if automatic, await automaticWorkIsHeldFresh(episodeID) {\n            throw WiltedAutomationFault.downloadHeld(episodeID)\n        }"),
            "the freshly read flag guard throws the held fault: a held claim is reported as not started, never as a completed download"
        )
        let automation = try source("WiltedMacModel+Automation.swift")
        XCTAssertTrue(automation.contains("guard let held = await refreshPossibleDuplicateHolds(from: store) else { return [] }"))
        XCTAssertTrue(automation.contains(".filter { !held.contains($0) }"))

        let preparation = try source("WiltedMacModel+Preparation.swift")
        XCTAssertEqual(preparation.components(separatedBy: "if automatic, automaticWorkIsHeld(episode.id)").count - 1, 2,
                       "both prepare entry points ask the gate")

        let downloads = try source("WiltedMacModel+Downloads.swift")
        XCTAssertTrue(downloads.contains("if automatic, automaticWorkIsHeld(episode.id) { return }"))
        XCTAssertTrue(downloads.contains("scope: automatic ? .automaticNotInFlight : .notInFlight"))
        XCTAssertTrue(downloads.contains("guard let held = await refreshPossibleDuplicateHolds(from: store) else { return .unknown }"),
                      "a landing download asks the store afresh, and a failed read is unknown")
        XCTAssertTrue(downloads.contains("await self.applyArrivalPreparationVerdict(for: episode)"),
                      "a landing download decides its preparation through the verdict")
        XCTAssertTrue(downloads.contains("if held.contains(episode.id) { return .suppressed }"),
                      "a positive match on the flag list suppresses; an unreadable list is not a match")
        let arrival = try XCTUnwrap(downloads.range(of: "func applyArrivalPreparationVerdict(for episode: WiltedMacEpisode) async {"))
        let arrivalBody = String(downloads[arrival.upperBound...].prefix(1_100))
        let unknownAt = try XCTUnwrap(arrivalBody.range(of: "if verdict == .unknown {"))
        let withdrawAt = try XCTUnwrap(arrivalBody.range(of: "withdrawPreparationRequest"))
        XCTAssertLessThan(unknownAt.lowerBound, withdrawAt.lowerBound,
                          "an unreadable flag list is handled before any request is withdrawn")
        XCTAssertTrue(arrivalBody.contains("arrivalPreparationsAwaitingFlagList.insert(episode.id)"),
                      "an unreadable flag list is remembered so the ticker asks again")
        XCTAssertTrue(try source("WiltedMacModel+Automation.swift").contains("await self.retryArrivalPreparationsAwaitingFlagList()"),
                      "the ticker retries those arrivals")
        let admit = try XCTUnwrap(downloads.range(of: "func admitAutomaticPreparation("))
        XCTAssertTrue(downloads[admit.upperBound...].prefix(200).contains("automaticWorkIsHeld(episode.id)"),
                      "automatic admission asks the gate first")

        let admission = try source("EpisodeAdmissionService.swift")
        XCTAssertEqual(admission.components(separatedBy: "podcastEpisodeIdentityReviewHeldIDs").count - 1, 2,
                       "automatic admission and the Keep download both read the flags")
        XCTAssertTrue(try source("WiltedMacModel+FeedRules.swift").contains("podcastEpisodeIdentityReviewHeldIDs"),
                      "Apply Rules leaves flagged rows alone")
    }
}

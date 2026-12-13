import Foundation
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

/// Traces the method that reached each decision through the real journal and in-memory transport.
extension LibraryJournalTests {
    private func waitForJournalLine(
        _ description: String, containing fragments: [String],
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> String {
        for _ in 0..<200 {
            if let match = try journalLines().last(where: { text in fragments.allSatisfy { text.contains($0) } }) {
                return match
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let joined = (try? journalLines().joined(separator: "\n")) ?? "<unreadable>"
        XCTFail("timed out waiting for \(description):\n\(joined)", file: file, line: line)
        return ""
    }

    private func expectedLogName(for command: LibraryRemoteCommand) -> String {
        switch command {
        case .play: "play"
        case .pause: "pause"
        case .togglePlayPause: "togglePlayPause"
        case .skipForward: "skipForward"
        case .skipBackward: "skipBackward"
        case .seek: "seek"
        case .setRate: "setRate"
        case .beginSeeking: "beginSeeking"
        case .endSeeking: "endSeeking"
        }
    }

    private func sentIntent(_ action: LibraryIntent.Action) async throws -> LibraryIntent {
        let intents = try await mac.listIntents()
        return try XCTUnwrap(intents.last { $0.action == action })
    }

    func testDecisionJournalDistinguishesAutomaticVoiceVisibleRemovalRestoreAndUnknownOrigins() async throws {
        let episodes = ["a", "b", "c", "d", "e", "f", "g"]
        try await seed(episodes)
        let capture = JournalLogCapture()
        let rig = await launch(autoPlayNext: false, logLine: { capture.append($0) })
        await rig.model.refresh()

        // 1. Automatic playout (`LibraryAppModel.markPlayedOut`)
        try await start(rig, "a")
        rig.engine.finishNaturally()
        _ = try await waitForJournalLine(
            "automatic finish sent",
            containing: ["decision-sent", "action=markDone", "item=\(tag("a"))", "method=markPlayedOut"])
        let autoIntent = try await sentIntent(.markDone(entryID: id("a")))
        try await mac.publishIntentOutcome(.applied(for: autoIntent, at: clock.now))
        await rig.model.refresh()
        try await macPush([.entry(try entry("a", removal: .retired)), .slotRemoved(entryID: id("a"))])
        await rig.model.refresh()

        // 2. Siri / voice explicit completion (`LibraryVoiceTarget`) + Restore (`LibraryListView`)
        let voice = LibraryVoiceTarget(model: rig.model, player: rig.player)
        let voiceOutcome = await voice.perform(.markCompleted(id("b")))
        XCTAssertEqual(voiceOutcome, .done)
        let voiceIntent = try await sentIntent(.markDone(entryID: id("b")))
        try await mac.publishIntentOutcome(.applied(for: voiceIntent, at: clock.now))
        await rig.model.refresh()
        try await macPush([.entry(try entry("b", removal: .retired)), .slotRemoved(entryID: id("b"))])
        await rig.model.refresh()
        XCTAssertEqual(rig.model.undoableCompletion, id("b"))

        let listView = LibraryListView(model: rig.model)
        listView.restoreCompletion(id("b"))
        _ = try await waitForJournalLine(
            "restore sent",
            containing: ["decision-sent", "action=restore", "item=\(tag("b"))", "method=restoreCompletion"])
        let restoreIntent = try await sentIntent(.restore(entryID: id("b")))
        try await mac.publishIntentOutcome(.applied(for: restoreIntent, at: clock.now))
        await rig.model.refresh()
        try await macPush([.entry(try entry("b")), .slot(try QueueSlot(entryID: id("b"), sortKey: 1))])
        await rig.model.refresh()

        // 3. Episode row button removal + Mac rejection resolution (`decision-declined`)
        listView.performRowDecision(.removeFromLarder, entryID: id("c"))
        _ = try await waitForJournalLine(
            "row removal sent",
            containing: ["decision-sent", "action=removeFromLarder", "item=\(tag("c"))", "method=episodeRow"])
        let rowIntent = try await sentIntent(.removeFromLarder(entryID: id("c")))
        let explanation = "notApplicable for \"The Show\""
        try await mac.publishIntentOutcome(.rejected(for: rowIntent, reason: explanation, at: clock.now))
        await rig.model.refresh()

        // 4. Swipe confirmation completion (`LibraryListView.confirmSwipe`)
        listView.confirmSwipe(.markCompleted(id("d")))
        _ = try await waitForJournalLine(
            "swipe confirmation sent",
            containing: ["decision-sent", "action=markDone", "item=\(tag("d"))", "method=swipeConfirmation"])

        // 5. Player controls removal (`LibraryPlayerCompletion.confirm`)
        LibraryPlayerCompletion(model: rig.model, entryID: id("e")).confirm(.removeFromLarder(id("e")))
        _ = try await waitForJournalLine(
            "player controls removal sent",
            containing: ["decision-sent", "action=removeFromLarder", "item=\(tag("e"))", "method=playerControls"])

        // 6. Episode detail completion (`LibraryEpisodeDetailView.performDetailDecision`)
        LibraryEpisodeDetailView(model: rig.model, entryID: id("f")).performDetailDecision(.markDone, entryID: id("f"))
        _ = try await waitForJournalLine(
            "episode detail completion sent",
            containing: ["decision-sent", "action=markDone", "item=\(tag("f"))", "method=episodeDetail"])

        // 7. Unattributed direct model call (`unknown` fallback)
        await rig.model.decide(.removeFromLarder, entryID: id("g"))

        let lines = try journalLines()
        let autoBegun = try XCTUnwrap(lines.first { $0.contains("decision-begun") && $0.contains("item=\(tag("a"))") })
        let voiceBegun = try XCTUnwrap(lines.first { $0.contains("decision-begun") && $0.contains("item=\(tag("b"))") && $0.contains("action=markDone") })
        XCTAssertNotEqual(autoBegun, voiceBegun)
        XCTAssertTrue(autoBegun.contains("action=markDone item=\(tag("a")) method=markPlayedOut silent=true"), autoBegun)
        XCTAssertTrue(voiceBegun.contains("action=markDone item=\(tag("b")) method=voiceTarget silent=false"), voiceBegun)
        let declined = try XCTUnwrap(lines.first { $0.contains("decision-declined") })
        XCTAssertTrue(declined.hasSuffix("action=removeFromLarder item=\(tag("c")) method=episodeRow"), declined)

        assertInOrder(lines, [
            ("automatic begun", ["decision-begun action=markDone item=\(tag("a")) method=markPlayedOut silent=true"]),
            ("automatic sent", ["decision-sent action=markDone item=\(tag("a")) method=markPlayedOut"]),
            ("automatic applied", ["decision-applied action=markDone item=\(tag("a")) method=markPlayedOut"]),
            ("automatic forgotten", ["decision-forgotten action=markDone item=\(tag("a")) method=markPlayedOut why=library-shows-it"]),
            ("voice begun", ["decision-begun action=markDone item=\(tag("b")) method=voiceTarget silent=false"]),
            ("voice sent", ["decision-sent action=markDone item=\(tag("b")) method=voiceTarget"]),
            ("voice applied", ["decision-applied action=markDone item=\(tag("b")) method=voiceTarget"]),
            ("voice forgotten", ["decision-forgotten action=markDone item=\(tag("b")) method=voiceTarget why=library-shows-it"]),
            ("restore begun", ["decision-begun action=restore item=\(tag("b")) method=restoreCompletion silent=false"]),
            ("restore sent", ["decision-sent action=restore item=\(tag("b")) method=restoreCompletion"]),
            ("restore applied", ["decision-applied action=restore item=\(tag("b")) method=restoreCompletion"]),
            ("restore forgotten", ["decision-forgotten action=restore item=\(tag("b")) method=restoreCompletion why=library-shows-it"]),
            ("row begun", ["decision-begun action=removeFromLarder item=\(tag("c")) method=episodeRow silent=false"]),
            ("row sent", ["decision-sent action=removeFromLarder item=\(tag("c")) method=episodeRow"]),
            ("row declined", ["decision-declined action=removeFromLarder item=\(tag("c")) method=episodeRow"]),
            ("row declined forgotten", ["decision-forgotten action=removeFromLarder item=\(tag("c")) method=episodeRow why=declined"]),
            ("swipe confirmation", ["confirmation-confirmed action=markDone item=\(tag("d")) method=swipeConfirmation"]),
            ("swipe begun", ["decision-begun action=markDone item=\(tag("d")) method=swipeConfirmation silent=false"]),
            ("swipe sent", ["decision-sent action=markDone item=\(tag("d")) method=swipeConfirmation"]),
            ("player confirmation", ["confirmation-confirmed action=removeFromLarder item=\(tag("e")) method=playerControls"]),
            ("player begun", ["decision-begun action=removeFromLarder item=\(tag("e")) method=playerControls silent=false"]),
            ("player sent", ["decision-sent action=removeFromLarder item=\(tag("e")) method=playerControls"]),
            ("detail begun", ["decision-begun action=markDone item=\(tag("f")) method=episodeDetail silent=false"]),
            ("detail sent", ["decision-sent action=markDone item=\(tag("f")) method=episodeDetail"]),
            ("unknown fallback begun", ["decision-begun action=removeFromLarder item=\(tag("g")) method=unknown silent=false"]),
            ("unknown fallback sent", ["decision-sent action=removeFromLarder item=\(tag("g")) method=unknown"])
        ])

        let combined = lines.joined(separator: "\n") + "\n" + capture.lines.joined(separator: "\n")
        for forbidden in ["Title ", "The Show", "Mark completed?", "Remove from the Larder?", "fixture-owner", "notApplicable"] {
            XCTAssertFalse(combined.contains(forbidden), "journal output must redact \(forbidden)")
        }
        let publicJoined = capture.lines.joined(separator: "\n")
        XCTAssertFalse(publicJoined.contains("item="))
        XCTAssertFalse(publicJoined.contains("method="))
        XCTAssertFalse(publicJoined.contains("action="))
    }

    func testNewEpisodeChoicesAndCancellationIdentifyTheMethodWithoutLoggingTitles() async throws {
        try await seed()
        try await macPush([.entry(try entry("offered-a")), .entry(try entry("offered-b"))])
        try await mac.publishStats(LibraryStats(supportedIntentActions: ["decideNewEpisode"]))
        let rig = await launch()
        await rig.model.refresh()
        await rig.model.chooseNewEpisode(.keep, entryID: id("offered-a"))
        await rig.model.chooseNewEpisode(.skip, entryID: id("offered-b"))
        rig.model.cancelDecision(entryID: id("offered-b"), origin: .episodeDetail)
        let lines = try journalLines()
        assertInOrder(lines, [
            ("keep", ["decision-begun action=decideNewEpisode item=\(tag("offered-a")) method=chooseNewEpisode choice=keep"]),
            ("skip", ["decision-begun action=decideNewEpisode item=\(tag("offered-b")) method=chooseNewEpisode choice=skip"]),
            ("cancel", ["decision-cancelled item=\(tag("offered-b")) method=episodeDetail"])
        ])
        XCTAssertFalse(lines.contains { $0.contains("offered-") || $0.contains("Title ") })
    }

    func testRemoteCommandJournalPreservesEveryEmittedCommandNameAndRedactsUnknownOrPrivateValues() async throws {
        try await seed()
        let capture = JournalLogCapture()
        let rig = await launch(logLine: { capture.append($0) })
        await rig.model.refresh()
        try await start(rig, "a")
        let handler = try XCTUnwrap(rig.remote.handler)

        let commands: [LibraryRemoteCommand] = [
            .pause,
            .play,
            .togglePlayPause,
            .togglePlayPause,
            .seek(to: 120),
            .skipForward(30),
            .skipBackward(15),
            .setRate(1.75),
            .beginSeeking(.forward),
            .endSeeking(.forward),
            .beginSeeking(.backward),
            .endSeeking(.backward)
        ]

        for command in commands {
            XCTAssertEqual(command.logName, expectedLogName(for: command))
            XCTAssertTrue(handler(command), "expected \(command.logName) to be handled")
            await rig.player.admissionTask?.value
        }

        rig.journal.note(
            "remote-command command=steeringWheelButton loaded=true result=handled entry=private-raw-ep device=\"Owner Car\" speed=1.75 token=secret-tok")

        let lines = try journalLines()
        let remoteLines = lines.filter { $0.contains("schema=2 remote-command") }
        let expectedNames = [
            "pause", "play", "togglePlayPause", "togglePlayPause", "seek",
            "skipForward", "skipBackward", "setRate",
            "beginSeeking", "endSeeking", "beginSeeking", "endSeeking"
        ]
        XCTAssertEqual(remoteLines.count, expectedNames.count + 1)
        for (offset, name) in expectedNames.enumerated() {
            let entry = remoteLines[offset]
            XCTAssertTrue(entry.contains("command=\(name)"), "line \(offset) missing command=\(name): \(entry)")
            XCTAssertTrue(entry.contains("loaded=true result=handled item=\(tag("a"))"), entry)
            XCTAssertFalse(entry.contains("1.75"), entry)
        }

        let sanitizedUnknown = try XCTUnwrap(remoteLines.last)
        XCTAssertFalse(sanitizedUnknown.contains("command="), sanitizedUnknown)
        XCTAssertTrue(sanitizedUnknown.contains("loaded=true result=handled item=\(tag("private-raw-ep"))"), sanitizedUnknown)
        for forbidden in ["steeringWheelButton", "private-raw-ep", "Owner Car", "speed=", "secret-tok"] {
            XCTAssertFalse((lines + capture.lines).joined(separator: "\n").contains(forbidden), "must redact \(forbidden)")
        }
    }

    func testDecoderFinishJournalContractKeepsPrivateFieldsAndScrubsPublicLog() throws {
        let capture = JournalLogCapture()
        let raw = "synthetic-decoder-ep-9"
        let expectedTag = tag(raw)
        let journal = LibraryJournal(
            url: journalURL,
            now: { Date(timeIntervalSince1970: 1_700_000_000) },
            logLine: { capture.append($0) })

        journal.note("decoder-finish method=audioPlayerDidFinishPlaying result=premature entry=\(raw) position=47.2 duration=1800.0 error=\"decoder fault\" url=file:///private/audio.m4a")
        journal.note("decoder-finish method=audioPlayerDidFinishPlaying result=stale entry=none position=47.2")
        journal.note("decoder-finish method=arbitraryCallback result=unknownOutcome entry=\(raw) duration=-5")

        let lines = try journalLines()
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[0].hasSuffix("schema=2 decoder-finish method=audioPlayerDidFinishPlaying result=premature item=\(expectedTag) position=47.2 duration=1800.0"), lines[0])
        XCTAssertTrue(lines[1].hasSuffix("schema=2 decoder-finish method=audioPlayerDidFinishPlaying result=stale position=47.2"), lines[1])
        XCTAssertFalse(lines[1].contains("item="), "a stale callback without a known item must not attribute an item")
        XCTAssertTrue(lines[2].hasSuffix("schema=2 decoder-finish item=\(expectedTag)"), lines[2])

        XCTAssertEqual(capture.lines, [
            "schema=2 source=phone event=decoder-finish result=premature",
            "schema=2 source=phone event=decoder-finish result=stale",
            "schema=2 source=phone event=decoder-finish"
        ])
        let allOutput = (lines + capture.lines).joined(separator: "\n")
        for forbidden in [raw, "decoder fault", "file://", "arbitraryCallback", "unknownOutcome"] {
            XCTAssertFalse(allOutput.contains(forbidden), "must redact \(forbidden)")
        }
        XCTAssertFalse(capture.lines.joined(separator: "\n").contains("duration="))
        XCTAssertFalse(capture.lines.joined(separator: "\n").contains("position="))
        XCTAssertFalse(capture.lines.joined(separator: "\n").contains(expectedTag))
    }
}

import Foundation
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

// MARK: - Tests

@MainActor
final class LibraryPlayerInterruptionTests: XCTestCase {
    private let suite = "library-interruption-tests"
    private var defaults: UserDefaults!

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() async throws { defaults.removePersistentDomain(forName: suite) }

    func testHeadlineAndExtremeAlertWaitForPreparedAdBreakWithoutTranscriptCues() async {
        let rig = makeInterruptionRig(channel: headlineChannel(alerts: true), defaults: defaults)
        await rig.play(at: 42)
        await rig.controller.syncTick()
        XCTAssertEqual(rig.speaker.preparedAudioRefreshes, 1)
        XCTAssertEqual(rig.speaker.preparedBulletins.map(\.id), ["headline-1"])
        let urgentAlert = try! Bulletin(
            id: "alert-urgent", kind: .alert, text: "Spoken text for alert-urgent.", severity: .extreme,
            issuedAt: Date(timeIntervalSinceNow: -600), expiresAt: Date(timeIntervalSinceNow: 3_600))
        rig.controller.alertArrived(urgentAlert)
        XCTAssertEqual(rig.speaker.preparedBulletins.map(\.id), ["headline-1", "alert-urgent"])

        XCTAssertTrue(rig.speaker.spoken.isEmpty, "channel arrival and extreme severity never interrupt playback")
        XCTAssertTrue(rig.engine.isPlaying)
        rig.crossAdBreak()

        XCTAssertEqual(rig.speaker.spoken, ["Spoken text for alert-urgent."])
        XCTAssertTrue(rig.player.isHoldingForSpeech)
        rig.speaker.completeSpeech()
        XCTAssertEqual(rig.speaker.spoken, ["Spoken text for alert-urgent.", "Spoken text for headline-1."])
    }

    func testSeekingAcrossAnAdSeamDoesNotTriggerSpeechOrConsumeThatSeam() async {
        let rig = makeInterruptionRig(
            channel: headlineChannel(), defaults: defaults, adBreakSeams: [42.5, 80])
        await rig.play(at: 42)
        await rig.controller.syncTick()
        rig.player.skipForward()
        XCTAssertEqual(rig.player.position, 72)
        XCTAssertTrue(rig.speaker.spoken.isEmpty, "a seek across a prepared cut is not an ad-break arrival")

        rig.crossAdBreak(to: 79.5)
        XCTAssertTrue(rig.speaker.spoken.isEmpty)
        rig.crossAdBreak(to: 80.25)
        XCTAssertEqual(rig.speaker.spoken, ["Spoken text for headline-1."])
    }

    func testDelayedContinuousSamplesCoalesceCrossedSeamsAtNormalAndDoubleRate() async {
        var now = Date(timeIntervalSince1970: 1_000)
        let normal = makeInterruptionRig(
            channel: headlineChannel(), defaults: defaults, adBreakSeams: [42.5, 43.5, 44.5],
            now: { now })
        await normal.play(at: 42)
        await normal.controller.syncTick()
        now.addTimeInterval(3.5)
        normal.crossAdBreak(to: 45.5)
        XCTAssertEqual(normal.speaker.spoken.count, 1, "one delayed observation coalesces every crossed seam")

        normal.speaker.completeSpeech()
        now.addTimeInterval(0.5)
        normal.crossAdBreak(to: 46)
        XCTAssertEqual(normal.speaker.spoken.count, 1, "the next sample does not replay a missed seam backlog")

        var doubleRateNow = Date(timeIntervalSince1970: 2_000)
        let doubleRate = makeInterruptionRig(
            channel: headlineChannel(), defaults: defaults, adBreakSeams: [42.5],
            now: { doubleRateNow })
        await doubleRate.play(at: 42)
        doubleRate.player.setRate(2)
        doubleRate.player.position = 42
        await doubleRate.controller.syncTick()
        doubleRateNow.addTimeInterval(3.5)
        doubleRate.crossAdBreak(to: 49)
        XCTAssertEqual(doubleRate.speaker.spoken.count, 1, "elapsed time is interpreted at the active 2x rate")
    }

    func testRateChangeStartsANewSeamContinuityInterval() async {
        var now = Date(timeIntervalSince1970: 3_000)
        let rig = makeInterruptionRig(
            channel: headlineChannel(), defaults: defaults, adBreakSeams: [42.5, 47],
            now: { now })
        await rig.play(at: 42)
        await rig.controller.syncTick()

        rig.player.setRate(2)
        now.addTimeInterval(3.5)
        rig.crossAdBreak(to: 45.5)
        XCTAssertTrue(rig.speaker.spoken.isEmpty, "a rate change cannot inherit the prior interval")

        now.addTimeInterval(1.75)
        rig.crossAdBreak(to: 49)
        XCTAssertEqual(rig.speaker.spoken.count, 1, "subsequent movement at the new rate is recognized")
    }

    func testZeroSecondAdSeamRequiresInitialForwardPlaybackAndIsNotReplayedAfterResumeOrSeek() async {
        let rig = makeInterruptionRig(channel: headlineChannel(), defaults: defaults, adBreakSeams: [0])
        await rig.play(at: 0)
        await rig.controller.syncTick()
        XCTAssertTrue(rig.speaker.spoken.isEmpty, "opening at zero does not start a batch")

        rig.crossAdBreak(to: 0.25)
        XCTAssertEqual(rig.speaker.spoken, ["Spoken text for headline-1."],
                       "continuous forward playback from the actual start crosses the zero seam")
        rig.speaker.completeSpeech()

        rig.player.pause()
        XCTAssertTrue(rig.player.play())
        rig.crossAdBreak(to: 0.5)
        XCTAssertEqual(rig.speaker.spoken.count, 1, "resuming does not replay a start seam")

        rig.player.seek(to: 0)
        rig.crossAdBreak(to: 0.25)
        XCTAssertEqual(rig.speaker.spoken.count, 1, "seeking back to zero does not replay a start seam")
    }

    func testZeroSecondAdSeamLoadedAfterPlaybackPassedItDoesNotTriggerLate() async {
        var preparedSeams: [Double] = []
        let rig = makeInterruptionRig(
            channel: headlineChannel(), defaults: defaults, adBreakSeams: [],
            adBreakSeamProvider: { preparedSeams })
        await rig.play(at: 0)
        await rig.controller.syncTick()
        rig.crossAdBreak(to: 0.25)
        preparedSeams = [0]
        rig.crossAdBreak(to: 0.5)

        XCTAssertTrue(rig.speaker.spoken.isEmpty, "a late transcript load does not announce a passed cut")
    }

    /// Also holds `testFinishedSpeechRestoresAndResumes`, whose flow is the first half of this one: finished
    /// speech releases the hold, restores the playhead and resumes the engine.
    func testBulletinsArrivingDuringABatchWaitForTheFollowingAdBreak() async {
        let rig = makeInterruptionRig(
            channel: headlineChannel(alerts: true), defaults: defaults, adBreakSeams: [42.5, 80])
        await rig.play(at: 42)
        await rig.controller.syncTick()
        rig.crossAdBreak()
        XCTAssertEqual(rig.speaker.spoken, ["Spoken text for headline-1."])

        rig.controller.alertArrived(interruptionBulletin("alert-1", kind: .alert))
        rig.speaker.completeSpeech()
        XCTAssertEqual(rig.speaker.spoken, ["Spoken text for headline-1."])
        XCTAssertFalse(rig.player.isHoldingForSpeech)
        XCTAssertTrue(rig.engine.isPlaying, "finished speech resumes the engine")
        XCTAssertEqual(rig.player.position, 42.75, "and restores the playhead")

        rig.crossAdBreak(to: 79.5)
        rig.crossAdBreak(to: 80.25)
        XCTAssertEqual(rig.speaker.spoken, ["Spoken text for headline-1.", "Spoken text for alert-1."])
    }

    func testDisablingSpokenBulletinsDropsTheQueuedBatchBeforeTheNextBreak() async {
        let rig = makeInterruptionRig(channel: headlineChannel(alerts: true), defaults: defaults)
        await rig.play(at: 42)
        await rig.controller.syncTick()
        LibraryInterruptionPreferences(defaults: defaults).speaks = false
        rig.crossAdBreak()

        XCTAssertTrue(rig.speaker.spoken.isEmpty)
        XCTAssertFalse(rig.player.isHoldingForSpeech)
        XCTAssertTrue(rig.engine.isPlaying)
    }

    func testTestBulletinUsesTheSpeakerOnceWithoutChangingPlayerState() {
        let rig = makeInterruptionRig(channel: nil, defaults: defaults)
        let position = rig.player.position
        let status = rig.player.status
        let activations = rig.session.activations

        rig.controller.speakTestBulletin()

        XCTAssertEqual(rig.previewSpeaker.spoken, ["This is a test bulletin."])
        XCTAssertTrue(rig.speaker.spoken.isEmpty, "the live bulletin speaker remains untouched")
        XCTAssertEqual(rig.player.position, position)
        XCTAssertEqual(rig.player.status, status)
        XCTAssertFalse(rig.player.isHoldingForSpeech)
        XCTAssertEqual(rig.session.activations, activations)
        XCTAssertEqual(rig.speaker.stops, 0)
    }

    func testTestBulletinUsesThePlayingSessionWithoutPausingTheEpisode() async {
        let rig = makeInterruptionRig(channel: nil, defaults: defaults)
        await rig.play(at: 42)
        let activations = rig.session.activations

        rig.controller.speakTestBulletin()

        XCTAssertEqual(rig.playingPreviewSpeaker.spoken, ["This is a test bulletin."])
        XCTAssertEqual(rig.previewSpeaker.spoken, [])
        XCTAssertEqual(rig.speaker.spoken, [])
        XCTAssertTrue(rig.player.status == .playing)
        XCTAssertTrue(rig.engine.isPlaying)
        XCTAssertEqual(rig.player.position, 42)
        XCTAssertEqual(rig.session.activations, activations)
    }

    func testPlaybackResumesAtTheStoredPositionAfterSkip() async {
        let rig = makeInterruptionRig(channel: headlineChannel(), defaults: defaults)
        await rig.play(at: 42)
        await rig.controller.syncTick()
        XCTAssertFalse(rig.player.isHoldingForSpeech, "a newly synced headline waits for an ad break")
        rig.crossAdBreak()
        XCTAssertEqual(rig.speaker.spoken, ["Spoken text for headline-1."])
        XCTAssertTrue(rig.player.isHoldingForSpeech)
        XCTAssertEqual(rig.player.status, .playing)
        XCTAssertFalse(rig.engine.isPlaying)
        XCTAssertEqual(rig.nowPlaying.infos.last?.title, "News headline")
        rig.player.skipSpeech()
        XCTAssertFalse(rig.player.isHoldingForSpeech)
        XCTAssertTrue(rig.engine.isPlaying)
        XCTAssertEqual(rig.engine.currentTime, 42.75)
        XCTAssertEqual(rig.player.position, 42.75)
        XCTAssertEqual(rig.speaker.stops, 1 + 1, "stopped before speaking and once more for the skip")
        XCTAssertEqual(rig.nowPlaying.infos.last?.title, "Episode One")
    }

    func testNowPlayingHeadlineTracksTheSpokenCandidateAndRetainsItAfterSpeech() async throws {
        let now = Date()
        let earlier = try Bulletin(
            id: "headline:older-story", kind: .headline, text: "Example Dispatch: The older story",
            severity: .unknown, issuedAt: now.addingTimeInterval(-3_600), expiresAt: now.addingTimeInterval(3_600),
            storyID: "older-story", publisherID: "example-dispatch", publisherName: "Example Dispatch",
            headline: "The older story", link: URL(string: "https://example.com/older-story"),
            publishedAt: now.addingTimeInterval(-3_600))
        let newer = try Bulletin(
            id: "headline:newer-story", kind: .headline, text: "Newer Daily: The newer story",
            severity: .unknown, issuedAt: now, expiresAt: now.addingTimeInterval(3_600),
            storyID: "newer-story", publisherID: "newer-daily", publisherName: "Newer Daily",
            headline: "The newer story", link: URL(string: "https://example.com/newer-story"), publishedAt: now)
        // The newer candidate remains in the channel, but the first normal headline is the one read.
        let channel = try LibraryBulletins(
            alertsEnabled: false, headlinesEnabled: true, headlines: [earlier, newer], updatedAt: now)
        let rig = makeInterruptionRig(channel: channel, defaults: defaults)
        await rig.play(at: 42)
        await rig.controller.syncTick()
        XCTAssertFalse(rig.player.isHoldingForSpeech)
        XCTAssertNil(rig.controller.nowPlayingHeadline)
        rig.crossAdBreak()
        XCTAssertEqual(rig.speaker.spoken, ["Example Dispatch: The older story"])
        XCTAssertEqual(rig.controller.activeSpokenHeadline?.headline, "The older story")
        XCTAssertEqual(rig.controller.activeSpokenHeadline?.publisherName, "Example Dispatch")
        XCTAssertEqual(rig.controller.activeSpokenHeadline?.link?.absoluteString, "https://example.com/older-story")
        XCTAssertEqual(rig.controller.nowPlayingHeadline?.storyID, "older-story")

        rig.speaker.completeSpeech()

        XCTAssertEqual(rig.speaker.spoken, ["Example Dispatch: The older story", "Newer Daily: The newer story"])
        XCTAssertEqual(rig.controller.activeSpokenHeadline?.storyID, "newer-story")
        XCTAssertEqual(rig.controller.lastSpokenHeadline?.storyID, "newer-story")
        XCTAssertEqual(rig.controller.nowPlayingHeadline?.headline, "The newer story")
        XCTAssertEqual(rig.controller.nowPlayingHeadline?.publisherName, "Newer Daily")
        XCTAssertEqual(rig.controller.nowPlayingHeadline?.link?.absoluteString, "https://example.com/newer-story")

        rig.speaker.completeSpeech()

        XCTAssertNil(rig.controller.activeSpokenHeadline)
        XCTAssertEqual(rig.controller.lastSpokenHeadline?.storyID, "newer-story")
        XCTAssertEqual(rig.controller.nowPlayingHeadline?.headline, "The newer story")
    }

    func testMediaInterruptionAfterHeadlineResumesFromPostBulletinPosition() async throws {
        let rig = makeInterruptionRig(channel: headlineChannel(), defaults: defaults)
        let journalURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("interruption-resume-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: journalURL) }
        rig.player.journal = LibraryJournal(url: journalURL)
        await rig.play(at: 42)
        await rig.controller.syncTick()
        rig.crossAdBreak()
        rig.speaker.completeSpeech()
        rig.engine.currentTime = 48
        rig.player.refreshPosition()

        rig.events.send(.interruptionBegan)
        XCTAssertEqual(rig.player.status, .paused)
        XCTAssertEqual(rig.player.position, 48)
        rig.events.send(.interruptionEnded(shouldResume: true))

        XCTAssertEqual(rig.player.status, .playing)
        XCTAssertTrue(rig.engine.isPlaying)
        XCTAssertEqual(rig.engine.currentTime, 48)

        let journal = try String(contentsOf: journalURL, encoding: .utf8)
        XCTAssertTrue(journal.contains("source=phone event=bulletin-resume"))
        XCTAssertTrue(journal.contains("result=started"))
        XCTAssertTrue(journal.contains("audio-session event=interruption-began"))
        XCTAssertTrue(journal.contains("audio-session event=interruption-ended should-resume=true resume-requested=true"))
        XCTAssertFalse(journal.contains("Spoken text for headline-1"), "journal records outcomes, never bulletin content")
    }

    func testNextTrackAdvancesAsBeforeWhenNothingIsSpokenAndSkipsOnlyWhileSpeaking() async throws {
        let rig = makeInterruptionRig(channel: headlineChannel(), defaults: defaults, adBreakSeams: [40.5])
        await rig.play(at: 10)
        let handler = try XCTUnwrap(rig.remote.handler)
        XCTAssertTrue(handler(.skipForward(30)))
        XCTAssertEqual(rig.player.position, 40, "next-track outside speech moves on as before")
        await rig.controller.syncTick()
        XCTAssertFalse(rig.player.isHoldingForSpeech)
        rig.crossAdBreak(to: 40.75)
        XCTAssertTrue(rig.player.isHoldingForSpeech)
        XCTAssertTrue(handler(.skipForward(30)))
        XCTAssertFalse(rig.player.isHoldingForSpeech)
        XCTAssertEqual(rig.player.position, 40.75, "while speaking it skips the bulletin and does not seek")
        XCTAssertTrue(rig.engine.isPlaying)
    }

    func testRouteLossDuringSpeechLeavesPlaybackPausedAtTheCheckpoint() async {
        let rig = makeInterruptionRig(channel: headlineChannel(), defaults: defaults)
        let journalURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("route-loss-journal-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: journalURL) }
        rig.player.journal = LibraryJournal(url: journalURL)
        await rig.play(at: 42)
        await rig.controller.syncTick()
        rig.crossAdBreak()
        XCTAssertTrue(rig.player.isHoldingForSpeech)
        rig.events.send(.routeLost)
        XCTAssertEqual(rig.player.status, .paused)
        XCTAssertFalse(rig.player.isHoldingForSpeech)
        XCTAssertFalse(rig.engine.isPlaying)
        XCTAssertEqual(rig.player.position, 42.75)
        XCTAssertEqual(rig.engine.currentTime, 42.75)
        XCTAssertEqual(rig.speaker.stops, 2)
        let journal = (try? String(contentsOf: journalURL, encoding: .utf8)) ?? ""
        XCTAssertTrue(journal.contains("source=phone event=route-lost"), journal)
        XCTAssertTrue(journal.contains("cause=route-loss result=paused"), journal)
        XCTAssertTrue(journal.contains("speech-held=true"), journal)
    }

    func testSpeechThatCannotStartIsRetriedAtTheNextBreak() async {
        let rig = makeInterruptionRig(
            channel: headlineChannel(), defaults: defaults, adBreakSeams: [42.5, 80])
        rig.speaker.canStart = false
        await rig.play(at: 42)
        await rig.controller.syncTick()
        rig.crossAdBreak()
        XCTAssertFalse(rig.player.isHoldingForSpeech)
        XCTAssertEqual(rig.player.status, .playing)
        XCTAssertTrue(rig.engine.isPlaying)
        XCTAssertEqual(rig.player.position, 42.75)
        XCTAssertNil(rig.controller.nowPlayingHeadline, "a failed speech start is not shown as a story read")

        rig.speaker.canStart = true
        rig.crossAdBreak(to: 79.5)
        rig.crossAdBreak(to: 80.25)
        XCTAssertEqual(rig.speaker.spoken, ["Spoken text for headline-1."],
                       "a failed start is not marked read and remains queued for the next break")
        XCTAssertEqual(rig.controller.activeSpokenHeadline?.id, "headline-1")
    }

    func testUnavailablePreparedAudioLeavesPlaybackRunningAndRequeuesStory() async {
        let rig = makeInterruptionRig(
            channel: headlineChannel(), defaults: defaults, adBreakSeams: [42.5, 80])
        rig.speaker.canSpeakBulletins = false
        await rig.play(at: 42)
        await rig.controller.syncTick()
        rig.crossAdBreak()

        XCTAssertEqual(rig.player.status, .playing)
        XCTAssertFalse(rig.player.isHoldingForSpeech)
        XCTAssertTrue(rig.engine.isPlaying)
        XCTAssertEqual(rig.player.position, 42.75, "an unavailable story must not rewind playback to the seam")
        XCTAssertTrue(rig.speaker.spokenBulletins.isEmpty)

        rig.speaker.canSpeakBulletins = true
        rig.crossAdBreak(to: 79.5)
        rig.crossAdBreak(to: 80.25)
        XCTAssertEqual(rig.speaker.spokenBulletins.map(\.id), ["headline-1"])
        XCTAssertTrue(rig.player.isHoldingForSpeech)
    }

    func testMediaInterruptionDuringBulletinResumesOnlyWhenSystemAllows() async {
        let rig = makeInterruptionRig(channel: headlineChannel(), defaults: defaults)
        await rig.play(at: 42)
        await rig.controller.syncTick()
        rig.crossAdBreak()
        XCTAssertTrue(rig.player.isHoldingForSpeech)

        rig.events.send(.interruptionBegan)
        XCTAssertEqual(rig.player.status, .paused)
        XCTAssertFalse(rig.player.isHoldingForSpeech)
        XCTAssertEqual(rig.speaker.stops, 2)
        rig.events.send(.interruptionEnded(shouldResume: true))
        XCTAssertEqual(rig.player.status, .playing)
        XCTAssertTrue(rig.engine.isPlaying)
        XCTAssertEqual(rig.engine.currentTime, 42.75)

        rig.events.send(.interruptionBegan)
        rig.events.send(.interruptionEnded(shouldResume: false))
        XCTAssertEqual(rig.player.status, .paused, "a later media interruption obeys iOS's no-resume decision")
        XCTAssertFalse(rig.engine.isPlaying)
    }

    func testStatusStaysPlayingAndListeningDoesNotGrowDuringSpeechWithTheRealTimer() async throws {
        let seam = 0.15
        let rig = makeInterruptionRig(
            channel: headlineChannel(), defaults: defaults, tick: .milliseconds(10), adBreakSeams: [seam])
        var listened = 0.0
        rig.player.onListened = { wall, _ in listened += wall }
        await rig.play(at: 0)
        try await Task.sleep(for: .milliseconds(60))
        rig.engine.currentTime = 0.1
        rig.player.position = 0.1
        await rig.controller.syncTick()
        XCTAssertFalse(rig.player.isHoldingForSpeech, "the timer never starts a bulletin")
        XCTAssertGreaterThan(listened, 0)
        rig.engine.currentTime = 0.2
        rig.player.position = 0.2
        XCTAssertTrue(rig.player.isHoldingForSpeech)
        XCTAssertGreaterThanOrEqual(rig.player.position, seam, "continuous playback crossed the prepared ad seam")
        let atHold = listened
        XCTAssertGreaterThan(atHold, 0)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(rig.player.status, .playing, "the engine-stop inference must not flip the status")
        XCTAssertEqual(listened, atHold, "speech time is not listening time")
        rig.speaker.completeSpeech()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertGreaterThan(listened, atHold)
    }

    func testAlertMonitorStartsAtThisPhonesCoordinatesOnlyWhilePlayingWithAlertsOn() async throws {
        // Alerts off in the channel: no monitor is ever made.
        let off = makeInterruptionRig(channel: headlineChannel(alerts: false), defaults: defaults)
        await off.play()
        await off.controller.syncTick()
        await off.controller.settleMonitor()
        XCTAssertEqual(off.monitorsMade(), 0)
        XCTAssertEqual(off.location.fixRequests, 0)

        let rig = makeInterruptionRig(channel: headlineChannel(alerts: true), defaults: defaults)
        await rig.controller.syncTick()
        XCTAssertEqual(rig.monitorsMade(), 0, "nothing is playing yet")
        await rig.play()
        await rig.controller.syncTick()
        XCTAssertEqual(rig.location.fixRequests, 1)
        rig.location.onFix?(39.7456, -97.0892, Date())
        rig.controller.appBecameActive()
        await rig.controller.settleMonitor()
        XCTAssertEqual(rig.monitor.events, ["coords 39.75,-97.09", "start"])
        rig.player.pause()
        await rig.controller.settleMonitor()
        XCTAssertEqual(rig.monitor.events.suffix(2), ["stop", "clear"])
    }

    func testHandoffOwnershipAndTheSyncTickStayActiveDuringASpokenBulletin() async throws {
        let rig = try await HandoffSpeechRig.make(defaults: defaults)
        defer { try? FileManager.default.removeItem(at: rig.scratch) }
        await rig.model.waitForHandoff()
        XCTAssertTrue(rig.model.handoffState.reportedPlaying)
        XCTAssertNotNil(rig.model.tickState.tick)
        let activations = rig.rig.session.activations
        await rig.rig.controller.syncTick()
        rig.rig.crossAdBreak()
        XCTAssertTrue(rig.rig.player.isHoldingForSpeech)
        await rig.model.sceneBecameBackground()
        await rig.model.syncRound(.timer)
        await rig.model.waitForHandoff()
        XCTAssertTrue(rig.model.handoffState.reportedPlaying, "speech is a hold, not a pause")
        XCTAssertNotNil(rig.model.tickState.tick, "the tick keeps its playing cadence in the background")
        XCTAssertEqual(rig.rig.session.deactivations, 0)
        XCTAssertGreaterThanOrEqual(rig.rig.session.activations, activations)
        let record = try await rig.phoneRecord()
        XCTAssertTrue(record.isPlaying)
        XCTAssertEqual(record.positionSeconds, 42, accuracy: 1)
        rig.rig.speaker.completeSpeech()
        XCTAssertTrue(rig.model.handoffState.reportedPlaying)
    }

    func testAReportRowNamesMorningReportInsteadOfAnUnknownShow() throws {
        let id = try ItemID(rawValue: "report-1")
        let entry = try LibraryEntry(
            id: id, kind: .report, sourceID: id, title: "Morning report, Oct 10", summary: "",
            publishedAt: Date(timeIntervalSince1970: 0), durationSeconds: 240)
        XCTAssertEqual(LibraryRowBuilder.showTitle(entry, sources: [:]), "Morning report")
    }

    func testBulletinSpeakerSkipsWithoutVerifiedAudioAndNeverFallsBackToSystemVoice() async throws {
        let handoff = try await HandoffSpeechRig.make(defaults: defaults)
        defer { try? FileManager.default.removeItem(at: handoff.scratch) }
        let speaker = LibraryBulletinAudioSpeaker(model: handoff.model)
        let bulletin = interruptionBulletin()
        var finished = false

        speaker.prepare(bulletin)
        await speaker.refreshPreparedAudio()
        XCTAssertFalse(speaker.canSpeak(bulletin), "no verified, owner-scoped audio is cached for this bulletin")
        XCTAssertFalse(speaker.speak(bulletin) { finished = true })
        XCTAssertFalse(speaker.speak("This is a test bulletin.") { finished = true },
                       "generic preview text has no approved narration clip")
        XCTAssertFalse(finished, "unavailable audio must not announce completion or substitute system speech")
    }
}

import Foundation
import XCTest
import WiltedLibrary
import WiltedProducer
@testable import WiltedMac

@MainActor
final class WiltedMacNarrationAvailabilityTests: XCTestCase {
    func testHeadlineVoiceAvailabilityCheckDoesNotBlockTheMainActor() async throws {
        let availability = BlockingVoiceAvailability()
        let renderedVoices = NarrationAvailabilityVoiceCapture()
        let now = Date()
        let bulletin = try Bulletin(
            id: "headline:availability-main-actor", kind: .headline, text: "City Wire. Service expands.",
            issuedAt: now, expiresAt: now.addingTimeInterval(3_600), storyID: "availability-main-actor")
        let narration = WiltedMacHeadlineNarration(
            render: { _, voiceID, outputURL in
                await renderedVoices.record(voiceID)
                return ArticleNarrationAudio(
                    audioURL: outputURL, duration: 1,
                    voiceRevision: ArticleNarrationCoordinator.shortTextVoiceRevision(for: voiceID))
            },
            availability: { _ in availability.check() },
            now: { now })
        defer {
            availability.resumeCheck()
            narration.shutdown()
        }

        narration.update(
            current: [bulletin], newlyPublished: [bulletin], enabled: true,
            selectedVoice: .heart, accountIdentity: "test-owner", isEligible: { _ in true })

        let checkStarted = await availability.waitForCheck()
        XCTAssertTrue(checkStarted)
        let mainActorResponse = await Task { @MainActor in "responsive" }.value
        XCTAssertEqual(mainActorResponse, "responsive")
        XCTAssertFalse(availability.checkHasFinished,
                       "voice-file checks can take time while the Mac main actor remains available")
        XCTAssertFalse(availability.ranOnMainThread)
        availability.resumeCheck()

        await WiltedMacHeadless.eventually("the headline starts rendering after the voice check") {
            narration.readyBulletins.contains(where: { $0.id == bulletin.id })
        }
        let voices = await renderedVoices.values()
        XCTAssertEqual(voices, [.heart])
    }

    func testWeatherVoiceAvailabilityCheckDoesNotBlockTheMainActor() async throws {
        let availability = BlockingVoiceAvailability()
        let renderedVoices = NarrationAvailabilityVoiceCapture()
        let now = Date()
        let alert = try Bulletin(
            id: "alert:availability-main-actor", kind: .alert, text: "A weather alert is active.",
            severity: .severe, issuedAt: now, expiresAt: now.addingTimeInterval(3_600))
        let narration = WiltedMacWeatherAlertNarration(
            render: { _, voiceID, outputURL in
                await renderedVoices.record(voiceID)
                try Data(repeating: 0x58, count: 128).write(to: outputURL)
                return ArticleNarrationAudio(
                    audioURL: outputURL, duration: 1,
                    voiceRevision: ArticleNarrationCoordinator.shortTextVoiceRevision(for: voiceID))
            },
            availability: { _ in availability.check() },
            now: { now })
        defer {
            availability.resumeCheck()
            narration.shutdown()
        }

        narration.update(current: [alert], enabled: true, selectedVoice: .heart)

        let checkStarted = await availability.waitForCheck()
        XCTAssertTrue(checkStarted)
        let mainActorResponse = await Task { @MainActor in "responsive" }.value
        XCTAssertEqual(mainActorResponse, "responsive")
        XCTAssertFalse(availability.checkHasFinished,
                       "voice-file checks can take time while the Mac main actor remains available")
        XCTAssertFalse(availability.ranOnMainThread)
        availability.resumeCheck()

        await WiltedMacHeadless.eventually("the weather alert starts rendering after the voice check") {
            narration.readyBulletins.contains(where: { $0.id == alert.id })
        }
        let voices = await renderedVoices.values()
        XCTAssertEqual(voices, [.heart])
    }

    func testHeadlineThatExpiresDuringVoiceCheckIsDiscardedWithoutRendering() async throws {
        let clock = NarrationAvailabilityClock(Date())
        let availability = BlockingVoiceAvailability()
        let renderedVoices = NarrationAvailabilityVoiceCapture()
        let expiresAt = clock.read().addingTimeInterval(30)
        let bulletin = try Bulletin(
            id: "headline:availability-expiry", kind: .headline, text: "City Wire. Service expands.",
            issuedAt: clock.read(), expiresAt: expiresAt, storyID: "availability-expiry")
        let narration = WiltedMacHeadlineNarration(
            render: { _, voiceID, outputURL in
                await renderedVoices.record(voiceID)
                return ArticleNarrationAudio(
                    audioURL: outputURL, duration: 1,
                    voiceRevision: ArticleNarrationCoordinator.shortTextVoiceRevision(for: voiceID))
            },
            availability: { _ in availability.check() },
            now: { clock.read() })
        defer {
            availability.resumeCheck()
            narration.shutdown()
        }

        narration.update(
            current: [bulletin], newlyPublished: [bulletin], enabled: true,
            selectedVoice: .heart, accountIdentity: "test-owner", isEligible: { _ in true })

        let checkStarted = await availability.waitForCheck()
        XCTAssertTrue(checkStarted)
        let mainActorResponse = await Task { @MainActor in "responsive" }.value
        XCTAssertEqual(mainActorResponse, "responsive")
        clock.set(expiresAt.addingTimeInterval(1))
        availability.resumeCheck()

        let discarded = await WiltedMacHeadless.eventually("the expired headline is discarded") {
            narration.states[bulletin.id] == nil
        }
        XCTAssertTrue(discarded)
        let voices = await renderedVoices.values()
        XCTAssertTrue(voices.isEmpty, "an expired headline must not be rendered after the voice check")
    }

    private static let voiceKeys = [
        WiltedMacReadingVoiceSelection.preferenceKey,
        WiltedMacReadingVoiceSelection.headlinePreferenceKey,
        WiltedMacReadingVoiceSelection.weatherPreferenceKey,
        WiltedMacReadingVoiceSelection.morningReportPreferenceKey,
    ]

    func testInitRewritesRetiredAndUnknownVoicesToHeartInAllFourKeys() {
        for stored in ["casey-kasem", "wolfman-jack", "paul-harvey", "rod-serling", "not-a-voice"] {
            let preferences = WiltedMacTestPreferences.ephemeral()
            for key in Self.voiceKeys { preferences.set(stored, forKey: key) }

            let selection = WiltedMacReadingVoiceSelection(preferences: preferences)

            XCTAssertEqual(selection.selectedReadingVoiceID, "kokoro-af-heart", stored)
            XCTAssertEqual(selection.headlineVoiceID, .heart, stored)
            XCTAssertEqual(selection.weatherVoiceID, .heart, stored)
            XCTAssertEqual(selection.morningReportVoiceID, .heart, stored)
            for key in Self.voiceKeys {
                XCTAssertEqual(preferences.string(forKey: key), "kokoro-af-heart", "\(stored) in \(key)")
            }
        }
    }

    func testUnsetVoicesDefaultToHeart() {
        let selection = WiltedMacReadingVoiceSelection(preferences: WiltedMacTestPreferences.ephemeral())
        XCTAssertEqual(selection.selectedReadingVoiceID, "kokoro-af-heart")
        XCTAssertEqual(selection.headlineVoiceID, .heart)
        XCTAssertEqual(selection.weatherVoiceID, .heart)
        XCTAssertEqual(selection.morningReportVoiceID, .heart)
    }

    func testApprovedNonHeartVoiceInEachKeySurvivesRecreation() {
        let preferences = WiltedMacTestPreferences.ephemeral()
        let chosen: [(String, ApprovedReadingVoiceID)] = [
            (WiltedMacReadingVoiceSelection.preferenceKey, .george),
            (WiltedMacReadingVoiceSelection.headlinePreferenceKey, .bella),
            (WiltedMacReadingVoiceSelection.weatherPreferenceKey, .fenrir),
            (WiltedMacReadingVoiceSelection.morningReportPreferenceKey, .emma),
        ]
        for (key, voice) in chosen { preferences.set(voice.rawValue, forKey: key) }

        let selection = WiltedMacReadingVoiceSelection(preferences: preferences)

        XCTAssertEqual(selection.selectedReadingVoiceID, ApprovedReadingVoiceID.george.rawValue)
        XCTAssertEqual(selection.headlineVoiceID, .bella)
        XCTAssertEqual(selection.weatherVoiceID, .fenrir)
        XCTAssertEqual(selection.morningReportVoiceID, .emma)
        for (key, voice) in chosen { XCTAssertEqual(preferences.string(forKey: key), voice.rawValue) }
    }

    func testSettersStoreTheChosenVoice() {
        let preferences = WiltedMacTestPreferences.ephemeral()
        let selection = WiltedMacReadingVoiceSelection(preferences: preferences)

        selection.select(ApprovedReadingVoiceID.puck.rawValue)
        selection.selectHeadlineVoice(.nicole)
        selection.selectWeatherVoice(.isabella)
        selection.selectMorningReportVoice(.fable)

        XCTAssertEqual(selection.selectedVoice, .puck)
        XCTAssertEqual(selection.headlineVoiceID, .nicole)
        XCTAssertEqual(selection.weatherVoiceID, .isabella)
        XCTAssertEqual(selection.morningReportVoiceID, .fable)
        XCTAssertEqual(preferences.string(forKey: WiltedMacReadingVoiceSelection.preferenceKey), "kokoro-am-puck")
        XCTAssertEqual(preferences.string(forKey: WiltedMacReadingVoiceSelection.headlinePreferenceKey), "kokoro-af-nicole")
        XCTAssertEqual(preferences.string(forKey: WiltedMacReadingVoiceSelection.weatherPreferenceKey), "kokoro-bf-isabella")
        XCTAssertEqual(preferences.string(forKey: WiltedMacReadingVoiceSelection.morningReportPreferenceKey), "kokoro-bm-fable")

        let reopened = WiltedMacReadingVoiceSelection(preferences: preferences)
        XCTAssertEqual(reopened.selectedVoice, .puck)
        XCTAssertEqual(reopened.morningReportVoiceID, .fable)
    }

    func testApprovedVoiceListMatchesTheThirteenKokoroVoicesGroupedByAccent() {
        let expected = [
            "kokoro-af-heart", "kokoro-af-bella", "kokoro-af-nicole", "kokoro-af-aoede", "kokoro-af-kore",
            "kokoro-af-sarah", "kokoro-am-michael", "kokoro-am-fenrir", "kokoro-am-puck",
            "kokoro-bf-emma", "kokoro-bf-isabella", "kokoro-bm-george", "kokoro-bm-fable",
        ]
        XCTAssertEqual(ApprovedReadingVoiceID.allCases.map(\.rawValue), expected)
        XCTAssertEqual(ApprovedReadingVoiceID.voices(in: .american).count, 9)
        XCTAssertEqual(ApprovedReadingVoiceID.voices(in: .british).map(\.displayName),
                       ["Emma", "Isabella", "George", "Fable"])
        XCTAssertEqual(ApprovedReadingVoiceID.allCases.map(\.displayName).count, Set(ApprovedReadingVoiceID.allCases.map(\.displayName)).count)
    }
}

private actor NarrationAvailabilityVoiceCapture {
    private var rendered: [ApprovedReadingVoiceID] = []

    func record(_ voice: ApprovedReadingVoiceID) { rendered.append(voice) }
    func values() -> [ApprovedReadingVoiceID] { rendered }
}

/// Pauses the synthetic filesystem probe while the test exercises UI work on the main actor.
final class BlockingVoiceAvailability: @unchecked Sendable {
    private let lock = NSLock()
    private let resume = DispatchSemaphore(value: 0)
    private var startedOnMain: Bool?
    private var finished = false

    var ranOnMainThread: Bool { lock.withLock { startedOnMain == true } }
    var checkHasFinished: Bool { lock.withLock { finished } }

    func check() -> ArticleVoiceAvailability {
        lock.withLock { startedOnMain = Thread.isMainThread }
        _ = resume.wait(timeout: .now() + .seconds(5))
        lock.withLock { finished = true }
        return .available
    }

    func waitForCheck() async -> Bool {
        for _ in 0..<300 {
            if lock.withLock({ startedOnMain != nil }) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    func resumeCheck() { resume.signal() }
}

private final class NarrationAvailabilityClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date

    init(_ date: Date) { self.date = date }

    func read() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return date
    }

    func set(_ date: Date) {
        lock.lock()
        self.date = date
        lock.unlock()
    }
}

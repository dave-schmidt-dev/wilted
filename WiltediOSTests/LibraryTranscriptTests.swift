import CryptoKit
import Combine
import Foundation
import SwiftUI
import UIKit
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

/// The transcript on the phone: the follow-along rules, the cache beside the audio, and the
/// model's best-effort load.
@MainActor
final class LibraryTranscriptTests: XCTestCase {
    private var scratch: URL!
    private let server = InMemoryLibraryServer(writerDeviceID: "mac")
    private lazy var mac = InMemoryLibraryTransport(deviceID: "mac", server: server, verifiedOwnerToken: "fixture-owner")
    private let suite = "library-transcript-tests"
    private var defaults: UserDefaults!

    override func setUp() async throws {
        await HostedAccessibility.prepare()
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("library-transcript-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: scratch)
    }

    // MARK: fixtures

    private func id(_ raw: String) -> ItemID { try! ItemID(rawValue: raw) }
    private func revision(_ raw: String) -> RevisionID { try! RevisionID(rawValue: raw) }
    private func cues(_ starts: [Double]) -> [LibraryTranscriptCue] {
        starts.enumerated().map { LibraryTranscriptCue(start: $1, end: $1 + 1, text: "cue \($0)") }
    }

    private func timed(_ raw: String, revision rev: String = "rev-a", starts: [Double] = [0, 5, 10]) throws -> LibraryTranscript {
        try LibraryTranscript(entryID: id(raw), revisionID: revision(rev), cues: cues(starts))
    }

    private func makeCache() -> FileMediaCache { FileMediaCache(rootURL: scratch.appendingPathComponent("cache")) }

    private func cacheEpisode(_ cache: FileMediaCache, _ raw: String, revision rev: String = "rev-a") async throws {
        let data = Data(repeating: 7, count: 500)
        let hash = MediaHash.prefix + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let offer = try PreparedMediaFixture.certified(LibraryMediaOffer(
            entryID: id(raw), revisionID: revision(rev), contentHash: hash, byteCount: 500,
            mediaType: "audio/mp4", durationSeconds: 60))
        let file = scratch.appendingPathComponent(UUID().uuidString)
        try data.write(to: file)
        _ = try await PreparedMediaFixture.adopt(into: cache, verifiedFile: file, for: offer, owner: "fixture-owner")
    }

    private func makeModel(cache: FileMediaCache) -> LibraryAppModel {
        LibraryAppModel(
            transport: InMemoryLibraryTransport(deviceID: "phone", server: server, verifiedOwnerToken: "fixture-owner"), store: FileLibraryStore(url: scratch.appendingPathComponent("mirror-" + UUID().uuidString + ".json")), deviceID: "phone",
            mediaCache: cache, preferences: defaults, timeZone: TimeZone(identifier: "UTC")!)
    }

    // MARK: follow-along rules

    func testCurrentIndexIsTheLastCueThatHasStarted() {
        let list = cues([0, 5, 10])
        XCTAssertEqual(LibraryTranscriptFollow.currentIndex(in: list, at: 0), 0)
        XCTAssertEqual(LibraryTranscriptFollow.currentIndex(in: list, at: 4.99), 0)
        XCTAssertEqual(LibraryTranscriptFollow.currentIndex(in: list, at: 5), 1)
        XCTAssertEqual(LibraryTranscriptFollow.currentIndex(in: list, at: 9999), 2)
    }

    func testCurrentIndexIsNilBeforeTheFirstCueWithoutAPositionOrWithNoCues() {
        XCTAssertNil(LibraryTranscriptFollow.currentIndex(in: cues([2, 5]), at: 1))
        XCTAssertNil(LibraryTranscriptFollow.currentIndex(in: cues([0]), at: nil))
        XCTAssertNil(LibraryTranscriptFollow.currentIndex(in: cues([0]), at: .nan))
        XCTAssertNil(LibraryTranscriptFollow.currentIndex(in: [], at: 3))
    }

    func testCurrentIndexAgreesWithTheKitsCueLookup() throws {
        let transcript = try timed("a", starts: [0, 3, 3, 8, 20])
        for seconds in stride(from: 0.0, through: 25.0, by: 0.5) {
            let index = LibraryTranscriptFollow.currentIndex(in: transcript.cues, at: seconds)
            XCTAssertEqual(index.map { transcript.cues[$0] }, transcript.cue(at: seconds), "at \(seconds)")
        }
    }

    func testDragPausesFollowingUntilTheReaderTakesItOver() {
        var follow = LibraryTranscriptFollowState()
        XCTAssertTrue(follow.shouldAutoScroll, "following starts on")

        follow.readerTookOver()
        XCTAssertFalse(follow.shouldAutoScroll, "a finger on the list stops playback moving it")
        XCTAssertFalse(follow.isFollowing, "lifting the finger does not hand the list back")

        follow.setFollowing(true)
        XCTAssertTrue(follow.shouldAutoScroll, "the Follow playback switch is the way back")
    }

    func testVoiceOverFocusKeepsTheReadersPlaceUntilExplicitResume() {
        var follow = LibraryTranscriptFollowState()

        follow.accessibilityFocusChanged(to: 4, currentCue: 2)
        XCTAssertFalse(follow.isFollowing, "moving VoiceOver focus to a line takes the list over")
        XCTAssertFalse(follow.shouldAutoScroll)

        follow.accessibilityFocusChanged(to: nil, currentCue: 2)
        XCTAssertFalse(follow.isFollowing, "leaving the list does not restart following")

        follow.setFollowing(true)
        XCTAssertTrue(follow.shouldAutoScroll)
    }

    func testRestoredFocusOnCurrentCueKeepsFollowUntilPlaybackMovesPastIt() {
        var follow = LibraryTranscriptFollowState()

        follow.accessibilityFocusChanged(to: 4, currentCue: 4)
        XCTAssertTrue(follow.isFollowing, "restoring focus to the current line does not take over")

        follow.playbackAdvanced(to: 5, focusedCue: 4)
        XCTAssertFalse(follow.isFollowing, "the next cue cannot move VoiceOver off its reading line")
    }

    func testChangingEpisodeResumesFollowing() {
        var follow = LibraryTranscriptFollowState()
        follow.readerTookOver()
        XCTAssertFalse(follow.isFollowing)

        follow.reset()
        XCTAssertTrue(follow.isFollowing, "a new episode starts by following its own line")
    }

    func testReduceMotionRemovesTheScrollAnimationWithoutStoppingTheScroll() {
        XCTAssertFalse(
            LibraryTranscriptFollow.shouldAnimateAutoScroll(reduceMotion: true),
            "the list still moves to the new line, without the travel")
        XCTAssertTrue(LibraryTranscriptFollow.shouldAnimateAutoScroll(reduceMotion: false))
    }

    func testTappingACueSeeksOnlyWhenThatEpisodeIsPlaying() {
        let cue = LibraryTranscriptCue(start: 42, end: 45, text: "x")
        XCTAssertEqual(LibraryTranscriptFollow.seekTarget(for: cue, isPlayingItem: true), 42)
        XCTAssertNil(LibraryTranscriptFollow.seekTarget(for: cue, isPlayingItem: false))
    }

    // MARK: follow control

    func testOnlyAPlayingTimedTranscriptOffersFollowPlayback() throws {
        let playing = HostedView(LibraryTranscriptView(
            transcript: try timed("a"), position: 1, onSeek: { _ in }, height: 400))
        let toggle = try XCTUnwrap(playing.element("wilted-library-transcript-follow"))
        XCTAssertEqual(toggle.label, "Follow playback", "the switch is labelled in plain words")
        XCTAssertNotNil(toggle.value, "the native switch reports whether it is on")

        let notPlaying = HostedView(LibraryTranscriptView(transcript: try timed("a"), height: 400))
        XCTAssertNil(notPlaying.element("wilted-library-transcript-follow"),
                     "nothing is playing, so there is nothing to follow")

        let prose = try LibraryTranscript(
            entryID: id("a"), revisionID: revision("rev-a"), plainText: "Hello there.")
        let prosePlaying = HostedView(LibraryTranscriptView(
            transcript: prose, position: 1, onSeek: { _ in }, height: 400))
        XCTAssertNil(prosePlaying.element("wilted-library-transcript-follow"),
                     "prose has no cue list to follow")
    }

    func testInitialCurrentCueIsFullyVisibleAtNormalRowHeight() throws {
        let hosted = HostedView(LibraryTranscriptView(
            transcript: try timed("a", starts: (0..<20).map { Double($0 * 5) }),
            position: 20, onSeek: { _ in }, height: 220),
            size: CGSize(width: 390, height: 360))
        let scrollView = try XCTUnwrap(findTranscriptScrollView(in: hosted.window))
        let viewport = scrollView.convert(scrollView.bounds, to: nil)
        let currentCue = try XCTUnwrap(hosted.element("wilted-library-transcript-cue-4"))
        let followValue = hosted.element("wilted-library-transcript-follow")?.value ?? "missing"
        attach(hosted.window, name: "iphone-transcript-cue4-follow-on-entry")

        XCTAssertTrue(
            viewport.contains(currentCue.frame),
            "on entry, the current cue must not be clipped: viewport \(viewport), cue \(currentCue.frame), "
                + "offset \(scrollView.contentOffset), Follow playback \(followValue)")
        XCTAssertGreaterThan(
            scrollView.contentOffset.y, 0,
            "initial follow must actually scroll to cue 4; offset \(scrollView.contentOffset), "
                + "cue \(currentCue.frame), viewport \(viewport), Follow playback \(followValue)")
    }

    func testMountedEntryChangeResetsFollowAndRevealsNewCurrentCue() throws {
        let playback = TranscriptPlaybackHarness(
            transcript: try timed("a", starts: (0..<20).map { Double($0 * 5) }), position: 70)
        let hosted = HostedView(
            LiveTranscriptFollowHost(playback: playback, height: 220),
            size: CGSize(width: 390, height: 360))
        let scrollView = try XCTUnwrap(findTranscriptScrollView(in: hosted.window))
        let follow = try XCTUnwrap(hosted.element("wilted-library-transcript-follow"))
        XCTAssertTrue(follow.activate())
        hosted.settle()
        XCTAssertEqual(hosted.element("wilted-library-transcript-follow")?.value, "0")

        playback.transcript = try timed("b", starts: (0..<20).map { Double($0 * 5) })
        playback.position = 20
        hosted.settle()

        let newCue = try XCTUnwrap(hosted.element("wilted-library-transcript-cue-4"))
        let viewport = scrollView.convert(scrollView.bounds, to: nil)
        XCTAssertEqual(hosted.element("wilted-library-transcript-follow")?.value, "1",
                       "a mounted new entry starts following again")
        XCTAssertTrue(viewport.contains(newCue.frame),
                      "the new entry's current cue is visible: offset \(scrollView.contentOffset), cue \(newCue.frame), viewport \(viewport)")
        XCTAssertLessThan(scrollView.contentOffset.y, 700,
                          "the new entry scrolls from the old cue 14 position: \(scrollView.contentOffset)")
    }

    func testExplicitOffPersistsAfterSeekingAndOnResumesRenderedFollowing() throws {
        let transcript = try timed("a", starts: (0..<20).map { Double($0 * 5) })
        let playback = TranscriptPlaybackHarness(transcript: transcript, position: 70)
        let hosted = HostedView(
            LiveTranscriptFollowHost(playback: playback, height: 220),
            size: CGSize(width: 390, height: 360))
        let scrollView = try XCTUnwrap(findTranscriptScrollView(in: hosted.window))
        let followingOffset = scrollView.contentOffset.y
        XCTAssertGreaterThan(followingOffset, 100,
                             "on entry, following must reveal a cue well below the initial viewport")
        let visibleBounds = scrollView.convert(scrollView.bounds, to: nil)
        let beforeSeekRow = try XCTUnwrap(hosted.element("wilted-library-transcript-cue-14"))
        XCTAssertTrue(
            visibleBounds.contains(CGPoint(x: beforeSeekRow.frame.midX, y: beforeSeekRow.frame.midY)),
            "the current cue must be in the visible viewport after initial following")

        let on = try XCTUnwrap(hosted.element("wilted-library-transcript-follow")?.value)

        XCTAssertTrue(try XCTUnwrap(hosted.element("wilted-library-transcript-follow")).activate())
        hosted.settle()
        let off = try XCTUnwrap(hosted.element("wilted-library-transcript-follow")?.value)
        XCTAssertNotEqual(off, on, "the switch takes the list out of playback's hands")

        XCTAssertTrue(try XCTUnwrap(hosted.element("wilted-library-transcript-cue-15")).activate())
        hosted.settle()
        XCTAssertEqual(playback.sought, [75], "cue seeking still works while following is off")
        XCTAssertEqual(hosted.element("wilted-library-transcript-follow")?.value, off,
                       "a seek must not override the reader's explicit Off choice")
        XCTAssertEqual(playback.position, 75)

        let readerOffset = scrollView.contentOffset.y
        playback.position = 0
        hosted.settle()
        XCTAssertEqual(hosted.element("wilted-library-transcript-follow")?.value, off)
        XCTAssertEqual(scrollView.contentOffset.y, readerOffset, accuracy: 3,
                       "playback leaves the reader's scroll offset alone while Off")

        XCTAssertTrue(try XCTUnwrap(hosted.element("wilted-library-transcript-follow")).activate())
        hosted.settle()
        XCTAssertEqual(hosted.element("wilted-library-transcript-follow")?.value, on,
                       "the Follow playback switch explicitly resumes following")
        let followedRow = try XCTUnwrap(hosted.element("wilted-library-transcript-cue-0"))
        let updatedBounds = scrollView.convert(scrollView.bounds, to: nil)
        XCTAssertTrue(updatedBounds.contains(CGPoint(x: followedRow.frame.midX, y: followedRow.frame.midY)),
                       "resuming puts the current playback line in the rendered viewport")
        XCTAssertLessThan(scrollView.contentOffset.y, readerOffset - 100,
                          "resuming must scroll back to the distant current cue")
    }

    private func findTranscriptScrollView(in view: UIView) -> UIScrollView? {
        if let scrollView = view as? UIScrollView, scrollView.contentSize.height > scrollView.bounds.height {
            return scrollView
        }
        for child in view.subviews {
            if let scrollView = findTranscriptScrollView(in: child) { return scrollView }
        }
        return nil
    }

    private func attach(_ window: UIWindow, name: String) {
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { context in
            window.layer.render(in: context.cgContext)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // MARK: cache

    /// A timed transcript and a plain-text one, each stored beside its own cached audio and read back.
    func testCacheStoresAndLoadsATranscriptBesideItsAudio() async throws {
        let cache = makeCache()
        let cases: [(label: String, raw: String, transcript: () throws -> LibraryTranscript, timed: Bool)] = [
            ("timed transcript", "a", { try self.timed("a") }, true),
            ("plain text transcript", "p", {
                try LibraryTranscript(entryID: self.id("p"), revisionID: self.revision("rev-a"), plainText: "Hello there.", isTruncated: true)
            }, false),
        ]
        for testCase in cases {
            try await cacheEpisode(cache, testCase.raw)
            let transcript = try testCase.transcript()
            await cache.storeTranscript(transcript)
            let loaded = await cache.cachedTranscript(entryID: id(testCase.raw), revisionID: revision("rev-a"))
            XCTAssertEqual(loaded, transcript, testCase.label)
            guard testCase.timed else { continue }
            let other = await cache.cachedTranscript(entryID: id(testCase.raw), revisionID: revision("rev-b"))
            XCTAssertNil(other, testCase.label)
            let entries = await cache.cachedEntries()
            XCTAssertEqual(entries[id(testCase.raw)]?.revisionID, revision("rev-a"),
                           "\(testCase.label): the transcript file is not mistaken for audio")
        }
    }

    func testCacheIgnoresATranscriptWhoseAudioIsNotCached() async throws {
        let cache = makeCache()
        await cache.storeTranscript(try timed("a"))
        let loaded = await cache.cachedTranscript(entryID: id("a"), revisionID: revision("rev-a"))
        XCTAssertNil(loaded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.appendingPathComponent("cache/a").path))
    }

    func testRemovingTheAudioRemovesTheTranscript() async throws {
        let cache = makeCache()
        try await cacheEpisode(cache, "a")
        await cache.storeTranscript(try timed("a"))
        try await cache.remove(entryID: id("a"))
        let loaded = await cache.cachedTranscript(entryID: id("a"), revisionID: revision("rev-a"))
        XCTAssertNil(loaded)
        await cache.storeTranscript(try timed("a"))
        let stillNone = await cache.cachedTranscript(entryID: id("a"), revisionID: revision("rev-a"))
        XCTAssertNil(stillNone, "a late store after removal writes nothing")
    }

    // MARK: model

    func testPrepareFetchesTheTranscriptForCachedAudioAndCachesIt() async throws {
        let cache = makeCache()
        try await cacheEpisode(cache, "a")
        let transcript = try timed("a")
        try await mac.publishTranscript(transcript)
        let model = makeModel(cache: cache)

        await model.prepareTranscript(entryID: id("a"))
        XCTAssertEqual(model.transcript(for: id("a")), transcript)
        let stored = await cache.cachedTranscript(entryID: id("a"), revisionID: revision("rev-a"))
        XCTAssertEqual(stored, transcript)
    }

    func testAFreshLaunchLoadsTheCachedTranscriptWithoutTheNetwork() async throws {
        let cache = makeCache()
        try await cacheEpisode(cache, "a")
        let transcript = try timed("a")
        await cache.storeTranscript(transcript)
        let model = makeModel(cache: cache) // the server holds no transcript

        await model.prepareTranscript(entryID: id("a"))
        XCTAssertEqual(model.transcript(for: id("a")), transcript)
    }

    func testAMissingTranscriptIsRetriedOncePerSessionAndNeverTouchesAudio() async throws {
        let cache = makeCache()
        try await cacheEpisode(cache, "a")
        let model = makeModel(cache: cache)

        await model.prepareTranscript(entryID: id("a"))
        XCTAssertNil(model.transcript(for: id("a")))
        try await mac.publishTranscript(try timed("a"))

        await model.prepareTranscript(entryID: id("a"))
        XCTAssertNil(model.transcript(for: id("a")), "the first open was the one retry for this session")
        let audio = await cache.cachedEntries()
        XCTAssertNotNil(audio[id("a")])

        let nextSession = makeModel(cache: cache)
        await nextSession.prepareTranscript(entryID: id("a"))
        XCTAssertNotNil(nextSession.transcript(for: id("a")), "a new session retries once more")
    }

    func testAnAlreadyCachedEpisodeGetsTheTranscriptTheMacPublishesLater() async throws {
        let cache = makeCache()
        try await cacheEpisode(cache, "a") // downloaded before transcripts shipped
        let clock = TranscriptTestClock()
        let model = LibraryAppModel(
            transport: InMemoryLibraryTransport(deviceID: "phone", server: server, verifiedOwnerToken: "fixture-owner"), store: FileLibraryStore(url: scratch.appendingPathComponent("mirror-" + UUID().uuidString + ".json")), deviceID: "phone",
            mediaCache: cache, preferences: defaults, now: { clock.now }, timeZone: TimeZone(identifier: "UTC")!)

        await model.prepareTranscript(entryID: id("a"))
        XCTAssertNil(model.transcript(for: id("a")), "the Mac has published nothing yet")

        // The Mac starts syncing and publishes it for the prepared entry without a request.
        try await mac.publishTranscript(try timed("a"))
        clock.advance(LibraryAppModel.transcriptRetryInterval - 1)
        await model.prepareTranscript(entryID: id("a"))
        XCTAssertNil(model.transcript(for: id("a")), "retries are spaced, not one per open")

        clock.advance(2)
        await model.prepareTranscript(entryID: id("a"))
        XCTAssertNotNil(model.transcript(for: id("a")), "the same session picks it up once the gap has passed")
        let stored = await cache.cachedTranscript(entryID: id("a"), revisionID: revision("rev-a"))
        XCTAssertNotNil(stored)
    }

    func testATranscriptForAnotherRevisionIsNotUsed() async throws {
        let cache = makeCache()
        try await cacheEpisode(cache, "a", revision: "rev-a")
        try await mac.publishTranscript(try timed("a", revision: "rev-b"))
        let model = makeModel(cache: cache)

        await model.prepareTranscript(entryID: id("a"))
        XCTAssertNil(model.transcript(for: id("a")))
    }

    func testNoAudioMeansNoTranscript() async throws {
        try await mac.publishTranscript(try timed("a"))
        let model = makeModel(cache: makeCache())
        await model.prepareTranscript(entryID: id("a"))
        XCTAssertNil(model.transcript(for: id("a")))
    }

    func testRemovingFromPhoneAndRemoveAllDropTheTranscript() async throws {
        let cache = makeCache()
        try await cacheEpisode(cache, "a")
        try await cacheEpisode(cache, "b")
        try await mac.publishTranscript(try timed("a"))
        let model = makeModel(cache: cache)
        await model.prepareTranscript(entryID: id("a"))
        XCTAssertNotNil(model.transcript(for: id("a")))

        await model.removeFromPhone(entryID: id("a"))
        XCTAssertNil(model.transcript(for: id("a")))
        let gone = await cache.cachedTranscript(entryID: id("a"), revisionID: revision("rev-a"))
        XCTAssertNil(gone)

        try await mac.publishTranscript(try timed("b"))
        await model.prepareTranscript(entryID: id("b"))
        XCTAssertNotNil(model.transcript(for: id("b")))
        _ = await model.removeAllDownloadedAudio(keeping: nil)
        XCTAssertNil(model.transcript(for: id("b")))
        let none = await cache.cachedTranscript(entryID: id("b"), revisionID: revision("rev-a"))
        XCTAssertNil(none)
    }
}

private final class TranscriptTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

@MainActor
private final class TranscriptPlaybackHarness: ObservableObject {
    @Published var transcript: LibraryTranscript
    @Published var position: Double
    private(set) var sought: [Double] = []

    init(transcript: LibraryTranscript, position: Double) {
        self.transcript = transcript
        self.position = position
    }

    func seek(_ position: Double) {
        sought.append(position)
        self.position = position
    }
}

private struct LiveTranscriptFollowHost: View {
    @ObservedObject var playback: TranscriptPlaybackHarness
    let height: CGFloat

    var body: some View {
        LibraryTranscriptView(
            transcript: playback.transcript,
            position: playback.position,
            onSeek: playback.seek,
            height: height)
    }
}

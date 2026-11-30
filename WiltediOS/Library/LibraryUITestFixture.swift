#if DEBUG
import CryptoKit
import Foundation
import AppIntents
import MediaPlayer
import SwiftUI
import WiltedDomain
import WiltedLibrary
import WiltedPlayback

/// What the production-root UI fixture makes the phone's dependencies do, chosen by
/// `--wilted-library-root-scenario=<rawValue>` beside `LibraryUITestFixture.argument`.
enum LibraryUITestScenario: String, Sendable {
    /// Seeded episodes on the phone; the engine plays and the in-memory Mac answers every call.
    case normal
    /// Every cache lookup, the one a start makes before the engine included, waits `startDelay` first.
    case delayedStart = "delayed-start"
    /// The engine refuses to play, as a backend that rejects the start does.
    case startError = "start-error"
    /// The first library fetch succeeds; every later read is answered "rate limited" by iCloud.
    case throttled
    /// Pixel baselines: the normal stack with a fixed clock (so "Fetched" shows one fixed time) and a
    /// second feed, so grouping by feed has two sections.
    case pixel
    /// The pixel scenario plus an article and an audiobook volume with chapters, for the kind filter,
    /// the book row and Now Playing chapters. Kept apart so the plain pixel baselines do not move.
    case pixelBooks = "pixel-books"
    /// The pixel scenario plus a Morning report row. Once the player plays, a stub speaker that never
    /// finishes is handed a headline, so Now Playing holds in the bulletin state without any audio.
    case pixelInterruptions = "pixel-interruptions"
    /// A visible Mac story card while headline speech is disabled and the player is idle.
    case headlines
    /// Two mixed headlines: the older first candidate is spoken while the newer catalog card stays visible.
    case spokenHeadlines = "spoken-headlines"
    /// A real held phone mirror and downloads; the fixture Mac now has an empty queue.
    case heldAccount = "held-account"
    /// Stable catalog fixtures for the iOS 27 App Intents system runner.
    case siri
    /// A long cached transcript for exercising real simulator scrolling.
    case transcriptFollow = "transcript-follow"
}

extension LibraryUITestScenario {
    /// Any pixel scenario: fixed clock, time zone and About version.
    var isPixel: Bool { self == .pixel || self == .pixelBooks || self == .pixelInterruptions }
}

/// DEBUG-only deterministic dependencies for the production `LibraryRoot`.
///
/// A launch with `--wilted-library-root-fixture` renders the real `LibraryRoot` over an in-memory
/// Mac, a scratch media cache, a fake audio engine and an isolated defaults suite, injected together
/// so `LibraryRoot` never reads `LibraryRuntime.shared`. Nothing here touches CloudKit, an account,
/// the network or the standard defaults the live stack keeps its device id in.
@MainActor
enum LibraryUITestFixture {
    static let argument = "--wilted-library-root-fixture"
    static let scenarioPrefix = "--wilted-library-root-scenario="
    /// The production-root marker: present only when the fixture host rendered `LibraryRoot`.
    static let rootMarker = "wilted-library-root-fixture"
    /// Shown while the fixture seeds its in-memory Mac, before `LibraryRoot` exists.
    static let loadingMarker = "wilted-library-root-fixture-loading"
    /// How long a delayed-start cache lookup waits.
    static let startDelay: Duration = .seconds(3)
    static let suiteName = "wilted-library-root-fixture"
    static let episodeIDs = ["fixture-episode-1", "fixture-episode-2"]
    /// The `pixelBooks` scenario's audiobook volume and article.
    static let bookID = "fixture-book-1"
    static let articleID = "fixture-article-1"
    /// The `pixelInterruptions` scenario's Morning report.
    static let reportID = "fixture-report-1"
    static let siriCompletionEpisodeID = "siri-completion-episode"
    static let siriEpisodeIDs = [
        "siri-twin-a-old", "siri-twin-a-new", "siri-twin-b-episode", "siri-twin-c-episode",
        "siri-latest-old", "siri-latest-new", siriCompletionEpisodeID,
    ]
    /// The pixel scenario's clock: 2026-10-03 12:00 UTC.
    nonisolated static let pixelClock = Date(timeIntervalSince1970: 1_791_028_800)

    static let appearancePrefix = "--wilted-library-root-appearance="

    /// The scheme a launch pins with `--wilted-library-root-appearance=light|dark`; nil follows the system.
    static func colorScheme(arguments: [String] = ProcessInfo.processInfo.arguments) -> ColorScheme? {
        switch arguments.first(where: { $0.hasPrefix(appearancePrefix) })?.dropFirst(appearancePrefix.count) {
        case "light": .light
        case "dark": .dark
        default: nil
        }
    }

    /// The pixel scenario's time zone: a fixed offset, so no daylight-saving change or host setting moves a date.
    nonisolated static let pixelTimeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
    /// The About version the pixel scenario shows in place of the bundle's, so a release bump moves no baseline.
    nonisolated static let pixelVersion = "0.0.0 (fixture)"

    /// The pinned About version for this launch, or nil outside the pixel scenario.
    static var pinnedVersion: String? { scenario()?.isPixel == true ? pixelVersion : nil }

    /// Pins the Larder, detail and Settings date formatters (`LibraryDateFormat`) for the pixel scenario;
    /// the model's own zone covers the clock formatter.
    static func pinProcessTimeZone() {
        LibraryDateFormat.timeZone = pixelTimeZone
    }

    /// The model's clock: fixed for the pixel scenario, the real one otherwise.
    nonisolated static func clock(for scenario: LibraryUITestScenario) -> @Sendable () -> Date {
        if scenario.isPixel { return { pixelClock } }
        return { Date() }
    }

    /// The scenario this launch asked for, or nil for any other launch.
    static func scenario(arguments: [String] = ProcessInfo.processInfo.arguments) -> LibraryUITestScenario? {
        guard arguments.contains(argument) else { return nil }
        let raw = arguments.first { $0.hasPrefix(scenarioPrefix) }?.dropFirst(scenarioPrefix.count)
        return raw.flatMap { LibraryUITestScenario(rawValue: String($0)) } ?? .normal
    }

    /// Live library constructions seen since launch. `LibraryEnvironment.makeModel`, the only builder of the
    /// live transport (and what `LibraryRuntime.shared` and a default `LibraryRoot` call), always ensures
    /// the per-install device id in the standard defaults first. The fixture removes that key at launch,
    /// so the key's presence means a live transport was constructed in this process.
    static var liveTransportConstructions: Int {
        UserDefaults.standard.string(forKey: LibraryEnvironment.deviceIDKey) == nil ? 0 : 1
    }

    /// The one fixture stack of this process, built by `launch(_:)`.
    private(set) static var stack: Stack?

    /// Builds the fixture stack before any scene exists. Clears the spy's key and the fixture's own
    /// defaults and scratch files, then points the voice intents at the fixture objects so a system
    /// query from Siri or Shortcuts cannot build `LibraryRuntime.shared`.
    static func launch(_ scenario: LibraryUITestScenario) {
        guard stack == nil else { return }
        if scenario.isPixel { pinProcessTimeZone() }
        UserDefaults.standard.removeObject(forKey: LibraryEnvironment.deviceIDKey)
        UserDefaults().removePersistentDomain(forName: suiteName)
        let built = Stack(scenario: scenario)
        stack = built
        VoiceRuntime.provider = {
            LibraryVoiceTarget(model: built.model, player: built.player, settings: built.settings)
        }
    }

    /// The injected model, player and settings, with the in-memory Mac that seeds them.
    @MainActor
    final class Stack {
        let scenario: LibraryUITestScenario
        let model: LibraryAppModel
        let player: LibraryPlayer
        let settings: LibrarySettingsStore
        let nowPlaying: LibraryUITestNowPlaying
        let outboxURL: URL
        let finishedHereURL: URL
        private let server = InMemoryLibraryServer(writerDeviceID: "mac")
        private let cache: FileMediaCache
        private let phone: InMemoryLibraryTransport
        private let heldStore: FileLibraryStore?
        private let mirror: FileLibraryStore
        private let scratch: URL
        private let defaultsSuite: String
        private var seedTask: Task<Void, Never>?
        private let defaults: UserDefaults
        /// Fixture interruption controller, kept alive for the life of the process.
        private var interruptions: LibraryInterruptionController?

        init(scenario: LibraryUITestScenario) {
            self.scenario = scenario
            scratch = FileManager.default.temporaryDirectory.appendingPathComponent("wilted-library-root-fixture-\(UUID())", isDirectory: true)
            try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            defaultsSuite = LibraryUITestFixture.suiteName + "-" + UUID().uuidString
            let defaults = UserDefaults(suiteName: defaultsSuite)!
            self.defaults = defaults
            if scenario == .headlines {
                defaults.set(false, forKey: LibraryInterruptionPreferences.speakKey)
            }
            // The fixture's Mac has already linked the phone, so every scenario starts with downloads on offer.
            defaults.set(try? JSONEncoder().encode(LibrarySavedMacLink(deviceID: "phone", ownerToken: "fixture-owner")),
                         forKey: LibraryAppModel.savedMacLinkKey)
            // The one-time direct-download step is answered, so its sheet never covers the Larder.
            defaults.set(true, forKey: LibrarySettingsStore.directDownloadsOnboardingShownKey)
            cache = FileMediaCache(rootURL: scratch.appendingPathComponent("media", isDirectory: true))
            phone = InMemoryLibraryTransport(
                deviceID: "phone", server: server,
                verifiedOwnerToken: "fixture-owner")
            let storeURL = scratch.appendingPathComponent("library-state.json")
            outboxURL = scratch.appendingPathComponent("siri-outbox.json")
            finishedHereURL = scratch.appendingPathComponent("siri-finished-here.json")
            let store = FileLibraryStore(url: storeURL)
            mirror = store
            let savedStore = scenario == .heldAccount ? store : nil
            heldStore = savedStore
            let recovery = savedStore.map { saved in
                LibraryAccountRecovery(quarantineEvents: AsyncStream { $0.finish() }) {
                    try await saved.discard()
                    return FileLibraryStore(url: storeURL)
                }
            }
            let transport: any LibraryTransport
            if scenario == .throttled {
                transport = LibraryUITestPressureTransport(inner: phone)
            } else if scenario == .siri {
                transport = LibraryUITestSiriTransport(inner: phone)
            } else {
                transport = phone
            }
            let mediaCache: any LibraryMediaCache = scenario == .delayedStart
                ? LibraryUITestDelayedCache(inner: cache, delay: LibraryUITestFixture.startDelay) : cache
            model = LibraryAppModel(
                transport: transport, store: store, deviceID: "phone", recovery: recovery,
                mediaCache: mediaCache, preferences: defaults,
                ownPositionsURL: scratch.appendingPathComponent("own-positions.json"),
                outboxURL: outboxURL, finishedHereURL: finishedHereURL,
                now: LibraryUITestFixture.clock(for: scenario),
                timeZone: scenario.isPixel ? LibraryUITestFixture.pixelTimeZone : .current)
            let nowPlaying = LibraryUITestNowPlaying()
            self.nowPlaying = nowPlaying
            player = LibraryPlayer(
                engine: LibraryUITestEngine(
                    refusesPlay: scenario == .startError,
                    automaticallyAdvances: scenario == .spokenHeadlines || scenario == .pixelInterruptions),
                session: LibraryUITestSession(), nowPlaying: nowPlaying, remoteCommands: LibraryUITestRemote(),
                sessionEvents: LibraryUITestSessionEvents())
            settings = LibrarySettingsStore(defaults: defaults)
        }

        /// An article under its own feed and a four-chapter audiobook volume, queued after the episodes.
        private static func bookAndArticleChanges() throws -> [LibraryChange] {
            let feed = try ItemID(rawValue: "fixture-articles")
            let article = try ItemID(rawValue: LibraryUITestFixture.articleID)
            let book = try ItemID(rawValue: LibraryUITestFixture.bookID)
            let volume = AudiobookPayload.build(
                title: "The Fixture Garden", author: "Ada Fixture", durationSeconds: LibraryUITestEngine.length,
                chapters: [
                    AudiobookChapter(title: "Opening the Gate", startSeconds: 0),
                    AudiobookChapter(title: "Roots and Rain", startSeconds: 150),
                    AudiobookChapter(title: "The Long Harvest", startSeconds: 300),
                    AudiobookChapter(title: "Closing Notes", startSeconds: 450),
                ],
                sourceFormat: .epub)
            return [
                .source(LibrarySource(id: feed, kind: .articleFeed, title: "Fixture Articles")),
                .entry(try LibraryEntry(
                    id: book, kind: .audiobook, sourceID: book, title: "The Fixture Garden", summary: "Ada Fixture",
                    publishedAt: Date(timeIntervalSince1970: 1_700_000_003), durationSeconds: LibraryUITestEngine.length,
                    payload: try volume.encoded())),
                .slot(try QueueSlot(entryID: book, sortKey: 3)),
                .entry(try LibraryEntry(
                    id: article, kind: .article, sourceID: feed, title: "Fixture Article",
                    summary: "A saved article read aloud.", publishedAt: Date(timeIntervalSince1970: 1_700_000_004),
                    durationSeconds: LibraryUITestEngine.length)),
                .slot(try QueueSlot(entryID: article, sortKey: 4)),
            ]
        }

        /// Installs the interruption controller before playback can cross its fixture seam.
        func prepareFixtureBulletinController() async {
            guard scenario == .pixelInterruptions || scenario == .spokenHeadlines,
                  interruptions == nil else { return }
            do {
                let clock = scenario.isPixel ? LibraryUITestFixture.pixelClock : Date()
                let headlines: [Bulletin]
                if scenario == .spokenHeadlines {
                    let spokenAt = clock.addingTimeInterval(-3_600)
                    let spoken = try Bulletin(
                        id: "headline:fixture-story-spoken", kind: .headline,
                        text: "Example Dispatch: The story being spoken",
                        severity: .unknown, issuedAt: spokenAt, expiresAt: clock.addingTimeInterval(86_400),
                        storyID: "fixture-story-spoken", publisherID: "fixture-publisher-spoken",
                        publisherName: "Example Dispatch", headline: "The story being spoken",
                        link: URL(string: "https://example.com/spoken-story"), publishedAt: spokenAt)
                    let newer = try Bulletin(
                        id: "headline:fixture-story-newer", kind: .headline,
                        text: "Newer Daily: Newest headline in the Larder",
                        severity: .unknown, issuedAt: clock, expiresAt: clock.addingTimeInterval(86_400),
                        storyID: "fixture-story-newer", publisherID: "fixture-publisher-newer",
                        publisherName: "Newer Daily", headline: "Newest headline in the Larder",
                        link: URL(string: "https://example.com/newer-story"), publishedAt: clock)
                    headlines = [spoken, newer]
                } else {
                    headlines = [try Bulletin(
                        id: "fixture-headline", kind: .headline, text: "A fixture headline, never spoken aloud.",
                        severity: .extreme, issuedAt: clock, expiresAt: clock.addingTimeInterval(86_400))]
                }
                let channel = try LibraryBulletins(
                    alertsEnabled: false, headlinesEnabled: true, headlines: headlines, updatedAt: clock)
                // The controller must already know the current revision when playback starts.
                // Looking it up after the UI test taps Play can miss the short synthetic seam.
                let cachedRevisions = await cache.cachedEntries().mapValues(\.revisionID)
                let isSpokenHeadlineScenario = self.scenario == .spokenHeadlines
                // The fixture engine starts at zero. Keep these seams tied to its deterministic timeline.
                let firstSeam = 4.0
                // The journey skips the first spoken story with the player's 30-second Forward control.
                let laterSeam = firstSeam + Double(player.skipForwardSeconds) + 5
                let fixtureSeams = isSpokenHeadlineScenario ? [firstSeam, laterSeam] : [firstSeam]
                let speaker = LibraryUITestSpeaker()
                let controller = LibraryInterruptionController(
                    player: player,
                    dependencies: .init(
                        speaker: speaker, preferences: LibraryInterruptionPreferences(defaults: defaults),
                        fetchBulletins: { channel }, makeMonitor: { _ in LibraryUITestAlertMonitor() }, location: nil,
                        adBreakSeams: { _, _ in fixtureSeams },
                        revision: { cachedRevisions[$0] }, now: { clock },
                        isForeground: { true }, maximumSpeech: .seconds(86_400)))
                interruptions = controller
                model.attachPlayer(player, interruptions: controller)
            } catch {
                NSLog("Library UI fixture bulletin setup failed: %@", String(describing: error))
            }
        }

        /// Reads the seeded bulletin channel while playing until the synthetic seam is spoken.
        func speakFixtureBulletin() async {
            guard scenario == .pixelInterruptions || scenario == .spokenHeadlines else { return }
            await prepareFixtureBulletinController()
            guard let controller = interruptions else { return }
            for _ in 0..<50 {
                await controller.syncTick()
                if case .speaking = controller.state { return }
                try? await Task.sleep(for: .milliseconds(200))
            }
            NSLog("Library UI fixture bulletin did not reach an ad seam before timeout")
        }

        /// Queues the seeded episodes on the in-memory Mac and puts their audio on the phone. Runs once.
        func seed() async {
            if seedTask == nil { seedTask = Task { await performSeed() } }
            await seedTask?.value
        }

        /// Headless fixture teardown removes only this stack's isolated files and defaults.
        func closeFixture() async throws {
            await seedTask?.value
            try FileManager.default.removeItem(at: scratch)
            UserDefaults().removePersistentDomain(forName: defaultsSuite)
        }

        private func performSeed() async {
            let mac = InMemoryLibraryTransport(deviceID: "mac", server: server)
            do {
                let showID = try ItemID(rawValue: "fixture-show")
                var changes: [LibraryChange] = [.source(LibrarySource(id: showID, kind: .podcastFeed, title: "Fixture Show"))]
                for (index, raw) in LibraryUITestFixture.episodeIDs.enumerated() {
                    let id = try ItemID(rawValue: raw)
                    changes.append(.entry(try LibraryEntry(
                        id: id, kind: .podcastEpisode, sourceID: showID, title: "Fixture Episode \(index + 1)",
                        summary: "A local fixture episode.", publishedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index)),
                        durationSeconds: LibraryUITestEngine.length)))
                    changes.append(.slot(try QueueSlot(entryID: id, sortKey: Double(index))))
                }
                if scenario.isPixel {
                    let secondShow = try ItemID(rawValue: "fixture-show-2")
                    let third = try ItemID(rawValue: "fixture-episode-3")
                    changes.append(.source(LibrarySource(id: secondShow, kind: .podcastFeed, title: "Second Fixture Show")))
                    changes.append(.entry(try LibraryEntry(
                        id: third, kind: .podcastEpisode, sourceID: secondShow, title: "Fixture Episode 3",
                        summary: "A second local fixture episode.",
                        publishedAt: Date(timeIntervalSince1970: 1_700_000_002), durationSeconds: LibraryUITestEngine.length)))
                    changes.append(.slot(try QueueSlot(entryID: third, sortKey: 2)))
                }
                if scenario == .pixelBooks { changes += try Self.bookAndArticleChanges() }
                if scenario == .pixelInterruptions {
                    let report = try ItemID(rawValue: LibraryUITestFixture.reportID)
                    changes.append(.entry(try LibraryEntry(
                        id: report, kind: .report, sourceID: report, title: "Morning report, Oct 3", summary: "",
                        publishedAt: Date(timeIntervalSince1970: 1_791_025_200), durationSeconds: LibraryUITestEngine.length)))
                    changes.append(.slot(try QueueSlot(entryID: report, sortKey: 5)))
                }
                if scenario == .siri { changes += try Self.siriLibraryChanges() }
                let pending = changes.enumerated().map {
                    PendingLibraryChange(localSeq: UInt64($0.offset + 1), change: $0.element, baseVersion: 0)
                }
                _ = try await mac.push(changes: pending)
                try await mac.publishDeviceLink(LibraryDeviceLink(deviceID: "phone", linkedAt: LibraryUITestFixture.pixelClock))
                let audio = Data(repeating: 7, count: 512)
                let hash = MediaHash.prefix + SHA256.hash(data: audio).map { String(format: "%02x", $0) }.joined()
                try await cache.bindOwner(ownerToken: "fixture-owner", libraryScope: LibraryAppModel.mediaLibraryScope, held: false)
                var admittedOffers: [LibraryMediaOffer] = []
                for raw in LibraryUITestFixture.episodeIDs + (scenario.isPixel ? ["fixture-episode-3"] : [])
                    + (scenario == .pixelBooks ? [LibraryUITestFixture.bookID, LibraryUITestFixture.articleID] : [])
                    + (scenario == .pixelInterruptions ? [LibraryUITestFixture.reportID] : [])
                    + (scenario == .siri ? LibraryUITestFixture.siriEpisodeIDs : []) {
                    let offer = try LibraryMediaOffer(
                        entryID: try ItemID(rawValue: raw), revisionID: RevisionID(rawValue: "rev-1"), contentHash: hash,
                        byteCount: Int64(audio.count), mediaType: "audio/mp4", durationSeconds: LibraryUITestEngine.length,
                        preparation: LibraryMediaPreparation(preparedAt: Timestamp(Date(timeIntervalSince1970: 1_700_000_000))))
                    let file = scratch.appendingPathComponent(UUID().uuidString)
                    try audio.write(to: file)
                    guard let admission = await cache.admission(entryID: offer.entryID, ownerToken: "fixture-owner",
                        libraryScope: LibraryAppModel.mediaLibraryScope, transportGeneration: await phone.operationGeneration()) else {
                        throw LibraryTransportError.ownershipViolation("Fixture cache admission was refused")
                    }
                    _ = try await cache.adopt(verifiedFile: file, for: offer, admission: admission)
                    admittedOffers.append(offer)
                }
                if scenario == .transcriptFollow {
                    let entryID = try ItemID(rawValue: LibraryUITestFixture.episodeIDs[0])
                    let revisionID = try RevisionID(rawValue: "rev-1")
                    let transcript = try LibraryTranscript(
                        entryID: entryID,
                        revisionID: revisionID,
                        cues: (0..<32).map { index in
                            let start = Double(index * 5)
                            return LibraryTranscriptCue(
                                start: start,
                                end: start + 4,
                                text: "Transcript cue \(index). This line stays readable while you scroll.")
                        })
                    await cache.storeTranscript(transcript)
                }
                let installed = await LibraryReconciler(transport: phone, store: mirror).synchronize()
                if case let .failure(error) = installed { throw error }
                if scenario == .headlines || scenario == .spokenHeadlines {
                    let storyTime = Date()
                    let stories: [LibraryHeadlineStory]
                    if scenario == .spokenHeadlines {
                        let spokenAt = storyTime.addingTimeInterval(-3_600)
                        let spoken = try LibraryHeadlineStory(
                            id: "fixture-story-spoken", title: "The story being spoken",
                            publisherID: "fixture-publisher-spoken", publisherName: "Example Dispatch",
                            link: URL(string: "https://example.com/spoken-story"), publishedAt: spokenAt,
                            firstSeenAt: spokenAt, lastSeenAt: storyTime)
                        let newer = try LibraryHeadlineStory(
                            id: "fixture-story-newer", title: "Newest headline in the Larder",
                            publisherID: "fixture-publisher-newer", publisherName: "Newer Daily",
                            link: URL(string: "https://example.com/newer-story"), publishedAt: storyTime,
                            firstSeenAt: storyTime, lastSeenAt: storyTime)
                        stories = [newer, spoken]
                    } else {
                        stories = [try LibraryHeadlineStory(
                            id: "fixture-headline-story", title: "Fixture story with a clear Read link",
                            publisherID: "fixture-headline-publisher", publisherName: "Fixture Daily",
                            link: URL(string: "https://example.com/fixture-story"), publishedAt: storyTime,
                            firstSeenAt: storyTime, lastSeenAt: storyTime)]
                    }
                    let publishers = try stories.map {
                        try LibraryHeadlinePublisher(id: $0.publisherID, name: $0.publisherName, isMuted: false, revision: 0)
                    }
                    let projection = try LibraryHeadlineProjection(
                        revision: 1, updatedAt: storyTime, recent: stories, saved: [], publishers: publishers)
                    let local = await mirror.state()
                    guard let owner = local.ownerToken else {
                        throw LibraryTransportError.ownershipViolation("Fixture headline owner was not established")
                    }
                    let generation = await model.transport.operationGeneration()
                    model.headlinePhoneState.bindLocalOwner(owner, generation: generation, reviewHold: local.reviewHold)
                    model.headlinePhoneState.replaceProjection(projection, owner: owner, generation: generation)
                }
                if let heldStore {
                    let saved = await heldStore.state()
                    try await heldStore.recordDisplayOffers(admittedOffers, transport: phone,
                        expectedGeneration: await phone.operationGeneration(), expectedRevision: saved.revision)
                    try await heldStore.quarantine()
                    // Divergence is on the fake Mac only: normal startup must keep the held old rows.
                    let removals = try LibraryUITestFixture.episodeIDs.enumerated().map { index, raw in
                        let change = LibraryChange.slotRemoved(entryID: try ItemID(rawValue: raw))
                        return PendingLibraryChange(
                            localSeq: UInt64(changes.count + index + 1), change: change,
                            baseVersion: saved.versions[change.key] ?? 0)
                    }
                    let replacement = try await mac.push(changes: removals)
                    guard replacement.failures.isEmpty else {
                        throw LibraryTransportError.transport("Fixture empty replacement was refused")
                    }
                    let remote = await server.currentSnapshot
                    let reopened = await FileLibraryStore(url: scratch.appendingPathComponent("library-state.json")).state()
                    guard remote.queue.isEmpty, reopened.reviewHold,
                          reopened.content.queue.count == LibraryUITestFixture.episodeIDs.count,
                          reopened.displayPreparedIDs == Set(admittedOffers.map(\.entryID)) else {
                        throw LibraryTransportError.transport("Fixture saved hold did not retain its old queue")
                    }
                }
            } catch {
                assertionFailure("Library root fixture could not seed: \(error)")
            }
        }

    }
}

/// Seeds the fixture, then hosts the production `LibraryRoot` with the injected objects and the
/// production-root marker. Not a root view of its own: before seeding it shows only a progress marker.
struct LibraryUITestFixtureHost: View {
    let stack: LibraryUITestFixture.Stack
    @State private var isSeeded = false

    var body: some View {
        if isSeeded {
            LibraryRoot(model: stack.model, player: stack.player, settings: stack.settings)
                .overlay(alignment: .bottomLeading) { LibraryUITestFixtureMarker(scenario: stack.scenario) }
                .onReceive(stack.player.$status.filter { $0 == .playing }) { _ in
                    Task { await stack.speakFixtureBulletin() }
                }
                .preferredColorScheme(LibraryUITestFixture.colorScheme())
        } else {
            ProgressView()
                .accessibilityIdentifier(LibraryUITestFixture.loadingMarker)
                .task {
                    await stack.seed()
                    await stack.prepareFixtureBulletinController()
                    isSeeded = true
                }
        }
    }
}

/// A tiny, non-interactive element naming the production root and carrying the live-construction spy
/// as its value, re-read whenever the standard defaults change.
private struct LibraryUITestFixtureMarker: View {
    let scenario: LibraryUITestScenario
    @State private var liveConstructions = LibraryUITestFixture.liveTransportConstructions

    var body: some View {
        Color.clear
            .frame(width: 2, height: 2)
            .accessibilityElement()
            .accessibilityLabel("Library root fixture \(scenario.rawValue)")
            .accessibilityValue("\(liveConstructions)")
            .accessibilityIdentifier(LibraryUITestFixture.rootMarker)
            .allowsHitTesting(false)
            // The notification posts on whichever thread changed the defaults; the state is read on main.
            .onReceive(
                NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).receive(on: RunLoop.main)
            ) { _ in
                liveConstructions = LibraryUITestFixture.liveTransportConstructions
            }
    }
}

// MARK: - Fakes

/// An engine with no audio: a still clock that plays unless told to refuse.
final class LibraryUITestEngine: ListenerAudioEngine, LibraryRateAdjustable, @unchecked Sendable {
    static let length: Double = 600
    private let lock = NSLock()
    private let refusesPlay: Bool
    private let automaticallyAdvances: Bool
    private var time = 0.0
    private var playing = false
    private var timeAnchor = Date.timeIntervalSinceReferenceDate
    private var storedRate: Float = 1
    let duration = LibraryUITestEngine.length

    init(refusesPlay: Bool, automaticallyAdvances: Bool = false) {
        self.refusesPlay = refusesPlay
        self.automaticallyAdvances = automaticallyAdvances
    }

    var currentTime: Double {
        get {
            lock.withLock {
                guard automaticallyAdvances, playing else { return time }
                return time + (Date.timeIntervalSinceReferenceDate - timeAnchor) * Double(storedRate)
            }
        }
        set { lock.withLock { time = newValue; timeAnchor = Date.timeIntervalSinceReferenceDate } }
    }
    var rate: Float {
        get { lock.withLock { storedRate } }
        set { lock.withLock { storedRate = newValue } }
    }
    var isPlaying: Bool { lock.withLock { playing } }
    func load(url: URL) throws { lock.withLock { time = 0 } }
    func play() -> Bool {
        guard !refusesPlay else { return false }
        lock.withLock { playing = true; timeAnchor = Date.timeIntervalSinceReferenceDate }
        return true
    }
    func pause() {
        lock.withLock {
            if automaticallyAdvances, playing {
                time += (Date.timeIntervalSinceReferenceDate - timeAnchor) * Double(storedRate)
            }
            playing = false
        }
    }
}

final class LibraryUITestSession: ListenerAudioSession, @unchecked Sendable {
    func activate() throws {}
    func deactivate() {}
}

final class LibraryUITestNowPlaying: ListenerNowPlaying, @unchecked Sendable {
    private let lock = NSLock()
    private var entityIdentifiers: [EntityIdentifier] = []

    func update(title: String, duration: Double, position: Double, rate: Double) {}
    func update(_ info: ListenerNowPlayingInfo) {
        lock.lock()
        entityIdentifiers = info.appEntityIdentifiers
        lock.unlock()
    }
    func appEntityIdentifiers() -> [EntityIdentifier] {
        lock.lock()
        defer { lock.unlock() }
        return entityIdentifiers
    }
    func clear() {}
}

@MainActor final class LibraryUITestRemote: LibraryRemoteCommands {
    func install(handler: @escaping @MainActor (LibraryRemoteCommand) -> Bool) {}
}

@MainActor final class LibraryUITestSessionEvents: LibrarySessionEvents {
    func observe(_ handler: @escaping @MainActor (LibrarySessionEvent) -> Void) {}
}

/// A speaker that never speaks and never finishes, so a bulletin stays "being spoken" for a pixel capture.
@MainActor final class LibraryUITestSpeaker: LibrarySpeaking {
    func prepare(_ bulletin: Bulletin) {}
    func refreshPreparedAudio() async {}
    func canSpeak(_ bulletin: Bulletin) -> Bool { true }
    func speak(_ bulletin: Bulletin, onFinish: @escaping @MainActor () -> Void) -> Bool { true }
    func speak(_ text: String, onFinish: @escaping @MainActor () -> Void) -> Bool { true }
    func stop() {}
}

/// An alert monitor that watches nothing; the fixture's channel has alerts off.
final class LibraryUITestAlertMonitor: LibraryAlertMonitoring, @unchecked Sendable {
    func start() async {}
    func stop() async {}
    func setCoordinates(lat: Double, lon: Double) async {}
    func clearCoordinates() async {}
    var activeAlertIDs: Set<String> { get async { [] } }
}

/// The scratch cache, with every `cachedEntries()` (the lookup a start makes) held for `delay` first.
struct LibraryUITestDelayedCache: LibraryMediaCache {
    let inner: FileMediaCache
    let delay: Duration

    func cachedEntries() async -> [ItemID: CachedMedia] {
        try? await Task.sleep(for: delay)
        return await inner.cachedEntries()
    }
    func storedAudioByteCounts() async -> [ItemID: Int64] { await inner.storedAudioByteCounts() }
    func cachedTranscript(entryID: ItemID, revisionID: RevisionID) async -> LibraryTranscript? {
        await inner.cachedTranscript(entryID: entryID, revisionID: revisionID)
    }
    func storeTranscript(_ transcript: LibraryTranscript) async { await inner.storeTranscript(transcript) }
    func bindOwner(ownerToken: String?, libraryScope: String, held: Bool) async throws {
        try await inner.bindOwner(ownerToken: ownerToken, libraryScope: libraryScope, held: held)
    }
    func admission(entryID: ItemID, ownerToken: String, libraryScope: String, transportGeneration: UInt64) async -> MediaCacheAdmission? {
        await inner.admission(entryID: entryID, ownerToken: ownerToken, libraryScope: libraryScope, transportGeneration: transportGeneration)
    }
    func revokePreparation(entryID: ItemID) async throws { try await inner.revokePreparation(entryID: entryID) }
    func verifies(_ cached: CachedMedia) async -> Bool { await inner.verifies(cached) }
    func permits(_ admission: MediaCacheAdmission, for offer: LibraryMediaOffer) async -> Bool {
        await inner.permits(admission, for: offer)
    }
    func cachedFile(for offer: LibraryMediaOffer, admission: MediaCacheAdmission) async -> URL? {
        await inner.cachedFile(for: offer, admission: admission)
    }
    func adopt(verifiedFile: URL, for offer: LibraryMediaOffer, admission: MediaCacheAdmission) async throws -> URL {
        try await inner.adopt(verifiedFile: verifiedFile, for: offer, admission: admission)
    }
    func remove(entryID: ItemID) async throws { try await inner.remove(entryID: entryID) }
}

/// The in-memory Mac behind iCloud pressure: the first library fetch and its commits pass through; every
/// later fetch and every other call fails with CloudKit's request-rate-limited error, so the model's own
/// gate closes as it would live, and no later fetch can reopen it.
final class LibraryUITestPressureTransport: LibraryTransport, @unchecked Sendable {
    let inner: InMemoryLibraryTransport
    private let lock = NSLock()
    private var fetched = false

    init(inner: InMemoryLibraryTransport) { self.inner = inner }

    /// `CKError.Code.requestRateLimited` with a ten-minute retry-after, in the shape CloudKit reports it.
    static var rateLimited: NSError {
        NSError(domain: "CKErrorDomain", code: 7, userInfo: ["CKErrorRetryAfterKey": NSNumber(value: 600)])
    }

    func verifiedOwnerToken() async -> String? { await inner.verifiedOwnerToken() }
    func verifyOwner() async throws { try await inner.verifyOwner() }
    func operationGeneration() async -> UInt64 { await inner.operationGeneration() }
    func fetchChanges(since token: LibraryChangeToken?) async throws -> LibraryChangeBatch {
        let isFirst = lock.withLock {
            defer { fetched = true }
            return !fetched
        }
        guard isFirst else { throw Self.rateLimited }
        return try await inner.fetchChanges(since: token)
    }
    func commitFetchedState(_ token: LibraryChangeToken?) async throws { try await inner.commitFetchedState(token) }
    func commitSentState(_ token: LibraryChangeToken?) async throws { try await inner.commitSentState(token) }
    func push(changes: [PendingLibraryChange]) async throws -> LibraryPushResult { try await inner.push(changes: changes) }
    func send(intent: LibraryIntent) async throws { throw Self.rateLimited }
    func listIntents() async throws -> [LibraryIntent] { throw Self.rateLimited }
    func publish(_ record: DevicePlaybackPosition, as channel: PlaybackChannel) async throws { throw Self.rateLimited }
    func publish(_ records: [(record: DevicePlaybackPosition, channel: PlaybackChannel)]) async throws {
        throw Self.rateLimited
    }
    func fetchDeviceRecords() async throws -> LibraryDeviceRecords { throw Self.rateLimited }
    func poll(_ options: LibraryPollOptions) async throws -> LibraryPollResult { throw Self.rateLimited }
    func mediaOffers() async throws -> [LibraryMediaOffer] { throw Self.rateLimited }
    func intentOutcomes() async throws -> [IntentOutcome] { throw Self.rateLimited }
}

/// The Siri fixture keeps library and playback reads available while every decision write fails,
/// so the system test can inspect the real durable phone outbox before the Mac acknowledges it.
final class LibraryUITestSiriTransport: LibraryTransport, @unchecked Sendable {
    let inner: InMemoryLibraryTransport

    init(inner: InMemoryLibraryTransport) { self.inner = inner }

    func operationGeneration() async -> UInt64 { await inner.operationGeneration() }
    func verifiedOwnerToken() async -> String? { await inner.verifiedOwnerToken() }
    func verifyOwner() async throws { try await inner.verifyOwner() }
    func fetchChanges(since token: LibraryChangeToken?) async throws -> LibraryChangeBatch {
        try await inner.fetchChanges(since: token)
    }
    func push(changes: [PendingLibraryChange]) async throws -> LibraryPushResult {
        try await inner.push(changes: changes)
    }
    func send(intent: LibraryIntent) async throws {
        throw LibraryTransportError.transport("The Siri fixture keeps phone decisions pending.")
    }
    func listIntents() async throws -> [LibraryIntent] { try await inner.listIntents() }
    func publish(_ record: DevicePlaybackPosition, as channel: PlaybackChannel) async throws {
        try await inner.publish(record, as: channel)
    }
    func fetchDeviceRecords() async throws -> LibraryDeviceRecords { try await inner.fetchDeviceRecords() }
    func commitFetchedState(_ token: LibraryChangeToken?) async throws { try await inner.commitFetchedState(token) }
    func commitSentState(_ token: LibraryChangeToken?) async throws { try await inner.commitSentState(token) }
}
#endif

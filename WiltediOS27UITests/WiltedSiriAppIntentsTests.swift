import AppIntentsTesting
import XCTest

/// Runs the iOS 27 audio schema through Apple's out-of-process App Intents test runner.
@available(iOS 27.0, *)
@MainActor
final class WiltedSiriAppIntentsTests: XCTestCase {
    private static let appBundleIdentifier = "com.zerodelta.wilted.ios"
    private static let fixtureMarker = "wilted-library-root-fixture"

    private struct FixtureProbe: Decodable {
        let nowPlayingID: String?
        let nowPlayingEntities: [NowPlayingEntity]?
        let mediaPlayerEntityCount: Int?
        let outboxOwner: String?
        let outboxMarkDoneIDs: [String]
        let finishedOwner: String?
        let finishedHereIDs: [String]
    }

    private struct NowPlayingEntity: Decodable {
        let type: String
        let id: String
    }

    private struct AudioSearchProbe: Decodable {
        let showQueryIDs: [String]
        let showQuerySubtitles: [String]
        let episodeQueryIDs: [String]
        let episodeQueryShowNames: [String]
        let showURLIDs: [String]
        let episodeURLIDs: [String]
        let unspecifiedEpisodeCount: Int
        let unspecifiedShowCount: Int
        let playIntentSpeaksNoOwnDialog: Bool
        let unspecifiedEpisodeID: String?
    }

    /// One fresh launch verifies queue refusals before resolving and playing the unspecified search ID.
    func testAudioSchemaQueryAndPlaybackThroughSystemRunner() async throws {
        let (_, definitions) = try await launchSiriFixture()
        try await assertQueueRequestsDoNotStartPlayback(definitions)

        let typedSearch = try await audioSearchProbe(using: definitions)
        XCTAssertEqual(typedSearch.showQueryIDs, ["siri-show-twin-a", "siri-show-twin-b"])
        XCTAssertEqual(typedSearch.showQuerySubtitles, ["Twin Audio A", "Twin Audio B"])
        XCTAssertEqual(typedSearch.episodeQueryIDs, ["siri-twin-b-episode", "siri-twin-c-episode"])
        XCTAssertEqual(typedSearch.episodeQueryShowNames, ["Second Twin Show", "Twin Show"])
        XCTAssertEqual(typedSearch.showURLIDs, ["siri-show-twin-a"])
        XCTAssertEqual(typedSearch.episodeURLIDs, ["siri-twin-a-new"])
        XCTAssertEqual(typedSearch.unspecifiedEpisodeCount, 1)
        XCTAssertEqual(typedSearch.unspecifiedShowCount, 0)
        XCTAssertTrue(typedSearch.playIntentSpeaksNoOwnDialog,
                      "the play result must carry no dialog of its own")
        let episodeID = try XCTUnwrap(typedSearch.unspecifiedEpisodeID,
                                      "the unspecified audio search must suggest one episode")

        let beforePlayback = try await probe(using: definitions)
        XCTAssertNil(beforePlayback.nowPlayingID, "reading the suggested ID must not start playback")

        let resolved = try await definitions.entities["WiltedPodcastEpisodeEntity"].entities(identifiers: [episodeID])
        XCTAssertEqual(resolved.count, 1, "the system entity query must resolve the suggested ID")
        let suggestedEpisode = try XCTUnwrap(resolved.first)
        XCTAssertEqual(suggestedEpisode.identifier.instanceIdentifier, episodeID)

        try await play(suggestedEpisode, using: definitions)

        let afterSuggestedPlayback = try await probe(using: definitions)
        XCTAssertEqual(afterSuggestedPlayback.nowPlayingID, episodeID,
                       "the resolved ID must be the episode that plays")
        let suggestedNowPlaying = try XCTUnwrap(afterSuggestedPlayback.nowPlayingEntities)
        XCTAssertTrue(suggestedNowPlaying.contains { $0.id == episodeID })
        XCTAssertEqual(afterSuggestedPlayback.mediaPlayerEntityCount, 2)

        let explicitResults = try await definitions.entities["WiltedPodcastEpisodeEntity"]
            .entities(matching: "A Newest Episode")
        XCTAssertEqual(explicitResults.count, 1)
        let explicitEpisode = try XCTUnwrap(explicitResults.first)
        XCTAssertEqual(explicitEpisode.identifier.instanceIdentifier, "siri-twin-a-new")
        try await play(explicitEpisode, using: definitions)

        let afterPlayback = try await probe(using: definitions)
        XCTAssertEqual(afterPlayback.nowPlayingID, "siri-twin-a-new",
                       "PlayAudio must receive and play the explicit query result")
        let nowPlayingEntities = try XCTUnwrap(afterPlayback.nowPlayingEntities)
        XCTAssertEqual(Set(nowPlayingEntities.map(\.id)), ["siri-twin-a-new", "siri-show-twin-a"])
        let entityTypes = nowPlayingEntities.map(\.type)
        XCTAssertTrue(entityTypes.contains { $0.hasSuffix("WiltedPodcastEpisodeEntity") })
        XCTAssertTrue(entityTypes.contains { $0.hasSuffix("WiltedPodcastShowEntity") })
        XCTAssertEqual(afterPlayback.mediaPlayerEntityCount, 2,
                       "MediaPlayer Now Playing must publish both episode and show entity identifiers")
    }

    private func assertQueueRequestsDoNotStartPlayback(_ definitions: IntentDefinitions) async throws {
        let episodeResults = try await definitions.entities["WiltedPodcastEpisodeEntity"].entities(matching: "A Newest Episode")
        XCTAssertEqual(episodeResults.count, 1)
        let episode = try XCTUnwrap(episodeResults.first)
        let showResults = try await definitions.entities["WiltedPodcastShowEntity"].entities(matching: "Latest Show")
        XCTAssertEqual(showResults.count, 1)
        let show = try XCTUnwrap(showResults.first)

        let beforeRequest = try await probe(using: definitions)
        XCTAssertNil(beforeRequest.nowPlayingID)

        let refusals = [
            ("next", "Wilted can't queue this audio yet. Nothing started playing."),
            ("tail", "Wilted can't add this audio to the end of the queue yet. Nothing started playing."),
        ]
        for entity in [episode, show] {
            for (location, reason) in refusals {
                var intent = definitions.intents["WiltedPlayAudioIntent"].makeIntent(
                    audioEntity: entity, playbackAttributes: Set<String>())
                intent.queueLocation = definitions.enums["WiltedQueueInsertionLocation"].makeCase(location)
                do {
                    _ = try await intent.run()
                    XCTFail("queue insertion at \(location) must be refused")
                } catch {
                    // The runner wraps the localized reason. Let unrelated failures fail the test.
                    guard error.localizedDescription.contains(reason) else { throw error }
                }
                let afterRequest = try await probe(using: definitions)
                XCTAssertNil(afterRequest.nowPlayingID, "queue insertion at \(location) must not start playback")
            }
        }
    }

    /// One launch, two ambiguous queries (same-named shows, same-titled episodes). Both are only candidate lists,
    /// so nothing plays until both are checked; then each chosen entity is played in turn. Assertion messages
    /// carry the case name ("show" or "episode").
    func testAmbiguousShowWaitsForChosenEntityAndPlaysLatest() async throws {
        let (_, definitions) = try await launchSiriFixture()

        let shows = try await definitions.entities["WiltedPodcastShowEntity"].entities(matching: "Twin Show")
        XCTAssertEqual(shows.count, 2, "show: both same-named shows must remain available for system disambiguation")
        let showIdentifiers = shows.map { $0.identifier.instanceIdentifier }
        XCTAssertEqual(Set(showIdentifiers), ["siri-show-twin-a", "siri-show-twin-b"], "show: candidate identifiers")
        let beforeShowSelection = try await probe(using: definitions)
        XCTAssertNil(beforeShowSelection.nowPlayingID, "show: an ambiguous query cannot play before the system/user selects a show")

        let episodes = try await definitions.entities["WiltedPodcastEpisodeEntity"].entities(matching: "Twin Episode")
        XCTAssertEqual(episodes.count, 2, "episode: same-title episodes from different shows must not collapse")
        let episodeIdentifiers = episodes.map { $0.identifier.instanceIdentifier }
        var showNames: [String?] = []
        for index in 0..<episodes.count {
            let showName: String? = try episodes[index].showName
            showNames.append(showName)
        }
        XCTAssertEqual(Set(episodeIdentifiers), ["siri-twin-b-episode", "siri-twin-c-episode"], "episode: candidate identifiers")
        XCTAssertEqual(Set(showNames.compactMap { $0 }), ["Twin Show", "Second Twin Show"], "episode: show names disambiguate")
        let beforeEpisodeSelection = try await probe(using: definitions)
        XCTAssertNil(beforeEpisodeSelection.nowPlayingID, "episode: episode search is only a candidate list")

        let selectedShowIndex = try XCTUnwrap(showIdentifiers.firstIndex(of: "siri-show-twin-a"))
        try await play(shows[selectedShowIndex], using: definitions)
        let afterShowSelection = try await probe(using: definitions)
        XCTAssertEqual(afterShowSelection.nowPlayingID, "siri-twin-a-new", "show: choosing the first Twin Show must play its newest downloaded episode")

        let selectedEpisodeIndex = try XCTUnwrap(episodeIdentifiers.firstIndex(of: "siri-twin-c-episode"))
        try await play(episodes[selectedEpisodeIndex], using: definitions)
        let afterEpisodeSelection = try await probe(using: definitions)
        XCTAssertEqual(afterEpisodeSelection.nowPlayingID, "siri-twin-c-episode", "episode: the chosen show-specific episode must be the one played")
    }

    func testMarkCompletedIntentPersistsOutboxBeforeTransportAck() async throws {
        let (_, definitions) = try await launchSiriFixture()
        let load = definitions.intents["WiltedSiriFixtureLoadCompletionIntent"].makeIntent()
        let loadResult = try await load.run()
        let loadValue: String = try loadResult.value
        XCTAssertEqual(loadValue, "done")

        let beforeCompletion = try await probe(using: definitions)
        XCTAssertEqual(beforeCompletion.nowPlayingID, "siri-completion-episode")
        XCTAssertTrue(beforeCompletion.outboxMarkDoneIDs.isEmpty)

        let markCompleted = definitions.intents["MarkCompletedIntent"].makeIntent()
        _ = try await markCompleted.run()

        let afterCompletion = try await probe(using: definitions)
        XCTAssertEqual(afterCompletion.outboxOwner, "fixture-owner")
        XCTAssertEqual(afterCompletion.outboxMarkDoneIDs, ["siri-completion-episode"],
                       "the mark-done intent must be durable while the fixture transport rejects delivery")
        XCTAssertEqual(afterCompletion.finishedOwner, "fixture-owner")
        XCTAssertEqual(afterCompletion.finishedHereIDs, ["siri-completion-episode"],
                       "the phone keeps the episode finished locally until the Mac acknowledges it")
    }

    private func launchSiriFixture() async throws -> (XCUIApplication, IntentDefinitions) {
        let app = XCUIApplication()
        app.launchArguments = [
            "--wilted-library-root-fixture",
            "--wilted-library-root-scenario=siri",
        ]
        app.launch()

        let marker = app.descendants(matching: .any)[Self.fixtureMarker]
        XCTAssertTrue(marker.waitForExistence(timeout: 20), "the isolated Larder fixture must finish launching")

        let definitions = IntentDefinitions(bundleIdentifier: Self.appBundleIdentifier)
        // AppIntentsTesting 27.2 can execute the registered entity string queries out-of-process,
        // but AudioSearch itself isn't IntentValueConvertible, so its typed value-query payload
        // isn't expressible through this runner. Keep the schema value-query registration check here.
        for queryName in ["WiltedPodcastShowEntity.PodcastShowQuery", "WiltedPodcastEpisodeEntity.PodcastEpisodeQuery"] {
            XCTAssertEqual(definitions.valueQueries[queryName].queryIdentifier, queryName,
                           "the schema value query must be registered with the app")
        }
        let setup = definitions.intents["WiltedSiriFixtureSetupIntent"].makeIntent()
        let setupResult = try await setup.run()
        let setupValue: String = try setupResult.value
        XCTAssertEqual(setupValue, "ready", "the system test runner must attach to the seeded fixture")
        XCTAssertEqual(marker.value as? String, "0", "the fixture must not construct a live CloudKit transport")
        return (app, definitions)
    }

    private func play(_ entity: AnyAppEntity, using definitions: IntentDefinitions) async throws {
        let intent = definitions.intents["WiltedPlayAudioIntent"].makeIntent(
            audioEntity: entity,
            playbackAttributes: Set<String>())
        _ = try await intent.run()
    }

    private func probe(using definitions: IntentDefinitions) async throws -> FixtureProbe {
        let intent = definitions.intents["WiltedSiriFixtureProbeIntent"].makeIntent()
        let result = try await intent.run()
        let json: String = try result.value
        return try JSONDecoder().decode(FixtureProbe.self, from: Data(json.utf8))
    }

    private func audioSearchProbe(using definitions: IntentDefinitions) async throws -> AudioSearchProbe {
        let intent = definitions.intents["WiltedSiriFixtureAudioSearchProbeIntent"].makeIntent()
        let result = try await intent.run()
        let json: String = try result.value
        return try JSONDecoder().decode(AudioSearchProbe.self, from: Data(json.utf8))
    }
}

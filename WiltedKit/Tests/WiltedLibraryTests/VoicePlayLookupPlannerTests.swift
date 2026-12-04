import Foundation
import WiltedDomain
import XCTest
@testable import WiltedLibrary

/// `playEpisode(title:show:)` and `playLatest(show:)`; rows are in docs/siri-voice-commands.md.
final class VoicePlayLookupPlannerTests: XCTestCase {
    private func item(_ id: String) -> ItemID {
        try! ItemID(rawValue: "item-\(id)")
    }

    private func episode(_ id: String, _ title: String, _ show: String, day: Int = 0) -> VoiceEpisode {
        VoiceEpisode(
            id: item(id), title: title, showTitle: show,
            publishedAt: Date(timeIntervalSince1970: Double(day) * 86_400)
        )
    }

    private var snapshot: VoiceSnapshot {
        VoiceSnapshot(
            downloaded: [
                episode("1", "The Gold Rush", "Planet Money", day: 10),
                episode("2", "Why Chips Are Scarce", "Planet Money", day: 30),
                episode("3", "Gold Rush Redux", "Short Wave", day: 20),
                episode("4", "Tide Pools", "Short Wave", day: 20),
            ],
            knownShowTitles: ["Planet Money", "Short Wave", "Empty Show"],
            nowPlaying: nil
        )
    }

    private func plan(_ command: VoiceCommand, _ snap: VoiceSnapshot? = nil) -> VoicePlan {
        VoiceCommandPlanner.plan(command, snapshot: snap ?? snapshot)
    }

    // MARK: playEpisode

    func testEpisodeByExactTitle() {
        let result = plan(.playEpisode(title: "Tide Pools", show: nil))
        XCTAssertEqual(result.action, .play(item("4")))
        XCTAssertEqual(result.dialog, "Playing Tide Pools.")
    }

    func testEpisodeByLooseSpokenTitle() {
        XCTAssertEqual(plan(.playEpisode(title: "why chips are scarce", show: nil)).action, .play(item("2")))
        XCTAssertEqual(plan(.playEpisode(title: "gold rush", show: "planet money")).action, .play(item("1")))
    }

    /// A title that does not resolve to one episode: scoped to another show, matching nothing, or matching
    /// episodes in two shows. Each case names itself in its failure message.
    func testEpisodeTitleScopedToShowIgnoresOtherShows() {
        let cases: [(label: String, title: String, show: String?, dialog: String)] = [
            ("scoped to a show that lacks the title", "Tide Pools", "Planet Money",
             "I can't find a downloaded episode called Tide Pools."),
            ("no match", "Quantum Sandwiches", nil,
             "I can't find a downloaded episode called Quantum Sandwiches."),
            ("ambiguous across shows", "rush", nil,
             "Did you mean The Gold Rush or Gold Rush Redux?"),
        ]
        for (label, title, show, dialog) in cases {
            let result = plan(.playEpisode(title: title, show: show))
            XCTAssertEqual(result.action, .none, "\(label): action")
            XCTAssertEqual(result.dialog, dialog, "\(label): dialog")
        }
    }

    func testEpisodeSameTitleTwiceTakesFirstLarderRow() {
        let snap = VoiceSnapshot(
            downloaded: [episode("a", "Rerun", "Show"), episode("b", "Rerun", "Show")],
            knownShowTitles: ["Show"], nowPlaying: nil
        )
        XCTAssertEqual(plan(.playEpisode(title: "Rerun", show: nil), snap).action, .play(item("a")))
    }

    func testEpisodeShowUnknownAmbiguousOrEmpty() {
        XCTAssertEqual(
            plan(.playEpisode(title: "Tide Pools", show: "Nonexistent Pod")).dialog,
            "I can't find a show called Nonexistent Pod."
        )
        XCTAssertEqual(
            plan(.playEpisode(title: "x", show: "Empty Show")).dialog,
            "No Empty Show episodes are downloaded."
        )
        let ambiguous = VoiceSnapshot(
            downloaded: [episode("a", "One", "The Daily"), episode("b", "Two", "Daily")],
            knownShowTitles: ["The Daily", "Daily"], nowPlaying: nil
        )
        XCTAssertEqual(
            plan(.playEpisode(title: "One", show: "daily,"), ambiguous).dialog,
            "Did you mean The Daily or Daily?"
        )
    }

    func testEpisodeNothingDownloaded() {
        let empty = VoiceSnapshot(downloaded: [], knownShowTitles: [], nowPlaying: nil)
        let result = plan(.playEpisode(title: "Tide Pools", show: nil), empty)
        XCTAssertEqual(result.action, .none)
        XCTAssertEqual(result.dialog, "No episodes are downloaded.")
    }

    func testEpisodePlayingOneStillPlansPlay() {
        let playing = VoiceNowPlaying(episode: episode("2", "Why Chips Are Scarce", "Planet Money"), isPlaying: true, canMarkCompleted: true)
        let snap = VoiceSnapshot(downloaded: snapshot.downloaded, knownShowTitles: snapshot.knownShowTitles, nowPlaying: playing)
        XCTAssertEqual(plan(.playEpisode(title: "Why Chips Are Scarce", show: nil), snap).action, .play(item("2")))
    }

    func testEpisodeByIDPlaysThatExactEpisodeEvenWithEqualTitles() {
        let snap = VoiceSnapshot(
            downloaded: [episode("a", "Rerun", "Show"), episode("b", "Rerun", "Show")],
            knownShowTitles: ["Show"], nowPlaying: nil
        )
        XCTAssertEqual(plan(.playEpisodeByID(item("b")), snap).action, .play(item("b")))
        let missing = plan(.playEpisodeByID(item("zzz")), snap)
        XCTAssertEqual(missing.action, .none)
        XCTAssertEqual(missing.dialog, "That episode isn't downloaded.")
    }

    // MARK: playLatest

    func testLatestOverallIsNewestPublished() {
        let result = plan(.playLatest(show: nil))
        XCTAssertEqual(result.action, .play(item("2")))
        XCTAssertEqual(result.dialog, "Playing Why Chips Are Scarce.")
    }

    func testLatestOfShow() {
        XCTAssertEqual(plan(.playLatest(show: "short wave")).action, .play(item("3")), "tie keeps the earlier Larder row")
        XCTAssertEqual(plan(.playLatest(show: "Planet Money")).action, .play(item("2")))
    }

    /// The refusals shared by `playLatest` and `playFirst`: an unknown show, a show with nothing downloaded
    /// and an empty library.
    func testLatestShowUnknownAmbiguousOrEmpty() {
        let commands: [(name: String, make: (String?) -> VoiceCommand)] = [
            ("playLatest", { VoiceCommand.playLatest(show: $0) }),
            ("playFirst", { VoiceCommand.playFirst(show: $0) }),
        ]
        for (name, make) in commands {
            XCTAssertEqual(plan(make("Nonexistent Pod")).dialog, "I can't find a show called Nonexistent Pod.", "\(name): unknown show")
            XCTAssertEqual(plan(make("Empty Show")).dialog, "No Empty Show episodes are downloaded.", "\(name): empty show")
            let empty = VoiceSnapshot(downloaded: [], knownShowTitles: [], nowPlaying: nil)
            let result = plan(make(nil), empty)
            XCTAssertEqual(result.action, .none, "\(name): empty library action")
            XCTAssertEqual(result.dialog, "No episodes are downloaded.", "\(name): empty library dialog")
        }
    }

    func testLatestWithUnknownDatesFallsBackToFirstRow() {
        let snap = VoiceSnapshot(
            downloaded: [
                VoiceEpisode(id: item("a"), title: "A", showTitle: "S"),
                VoiceEpisode(id: item("b"), title: "B", showTitle: "S"),
            ],
            knownShowTitles: ["S"], nowPlaying: nil
        )
        XCTAssertEqual(plan(.playLatest(show: nil), snap).action, .play(item("a")))
    }

    // MARK: playFirst (the app's play order, never `publishedAt`)

    func testPlayFirstTakesTheFirstCandidateInPlayOrderNotTheNewest() {
        let overall = plan(.playFirst(show: nil))
        let newest = plan(.playLatest(show: nil))
        XCTAssertNotEqual(overall.action, newest.action, "the fixture's newest is not its first row")
        XCTAssertEqual(overall.action, .play(item("1")))
        XCTAssertEqual(plan(.playFirst(show: "Planet Money")).action, .play(item("1")))
        XCTAssertEqual(plan(.playFirst(show: "short wave")).action, .play(item("3")))
    }
}

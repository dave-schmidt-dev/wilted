import Foundation
import WiltedDomain
import WiltedProducer
import XCTest
@testable import WiltedMac

/// PB-7: a speed picked while an episode loads is the speed it plays at and
/// the speed saved for it. The load's earlier read of the episode's saved
/// speed never overwrites it, and the outgoing episode never inherits it.
/// The pick lands inside the load through the scripted backend's `onLoad`,
/// which runs after the saved speed was read and before it would be applied.
@MainActor
final class WiltedMacPlaybackSpeedDuringLoadTests: XCTestCase {
    private struct Rig {
        let model: WiltedMacModel
        let backend: WiltedMacScriptedBackend
        let first: WiltedMacEpisode
        let second: WiltedMacEpisode
    }

    /// Two ready episodes; the second has a saved speed of 1.5×, the first
    /// none, and the default stays at the Mac's 1.25×, so every source of a
    /// speed differs from the 2× the tests pick.
    private func makeRig(_ name: String) async throws -> Rig {
        let fixture = try await WiltedMacPlaylistTests.makeFixture(
            name, count: 2, directory: wiltedTemporaryDirectory(name))
        let model = fixture.model
        let backend = WiltedMacScriptedBackend()
        model.installPlaybackBackendForTesting(backend)
        // Records nothing durable; the save's target is read from its status.
        model.installSpeedSaveForTesting { _ in }
        let store = try XCTUnwrap(model.store)
        try await store.save(playbackSpeed: PodcastPlaybackSpeed(
            itemID: fixture.ids[1], speed: 1.5, updatedAt: Timestamp(Date())))
        let episodes = try fixture.ids.map { id in try XCTUnwrap(model.episodes.first { $0.id == id.rawValue }) }
        return Rig(model: model, backend: backend, first: episodes[0], second: episodes[1])
    }

    /// Picks `rate` once, at the moment the next load reaches the backend.
    private func pickRateDuringNextLoad(_ rig: Rig, _ rate: Double) {
        rig.backend.onLoad = { [weak model = rig.model, backend = rig.backend] in
            backend.onLoad = nil
            model?.setPlaybackRate(rate)
        }
    }

    /// How the second episode is started: straight from the Larder, or as the
    /// first entry of a playlist.
    private enum EntryPoint: String, CaseIterable {
        case episode, playlist
    }

    /// Readies the rig for `entry` and returns the click that starts the second episode.
    private func makeStart(_ entry: EntryPoint, _ rig: Rig) async throws -> @MainActor () -> Void {
        switch entry {
        case .episode:
            await loadPausedThroughOwner(rig.model, rig.first)
            return { rig.model.playEpisode(rig.second) }
        case .playlist:
            let made = await rig.model.createPlaylist(kind: .manual, name: "Speed")
            let playlist = try XCTUnwrap(made)
            await rig.model.addToPlaylist(playlist.id, entryID: rig.second.id)
            return { rig.model.playPlaylist(playlist) }
        }
    }

    func testSpeedPickedWhileAnEpisodeLoadsWinsAndIsSavedForThatEpisode() async throws {
        for entry in EntryPoint.allCases {
            let label = entry.rawValue
            let rig = try await makeRig("speed-during-load-\(label)")
            let click = try await makeStart(entry, rig)
            pickRateDuringNextLoad(rig, 2)

            click()
            await rig.model.waitForPlaybackOperationForTesting()

            XCTAssertEqual(rig.model.playback?.itemID?.rawValue, rig.second.id, label)
            XCTAssertEqual(rig.backend.rate, 2, "\(label): the saved 1.5×, read before the pick, did not overwrite it")
            let save = try XCTUnwrap(rig.model.playbackCommands.speedSave, label)
            XCTAssertEqual(save.itemID, rig.second.id, "\(label): saved for the incoming episode, not the outgoing one")
            XCTAssertEqual(save.speed, 2, label)
            if entry == .episode {
                XCTAssertEqual(rig.model.playbackRate, 2, "the picker shows the speed that plays")
                XCTAssertEqual(rig.model.currentSpeedSaveStatus?.itemID, rig.second.id)
            }
        }
    }

    /// The selection's effect waits in the command queue; a pick made before
    /// it runs is still newer than the saved speed the load will read.
    func testSpeedPickedAfterTheClickBeforeTheLoadStartsWins() async throws {
        for entry in EntryPoint.allCases {
            let label = entry.rawValue
            let rig = try await makeRig("speed-before-load-\(label)")
            let click = try await makeStart(entry, rig)

            click()
            rig.model.setPlaybackRate(2)
            await rig.model.waitForPlaybackOperationForTesting()

            XCTAssertEqual(rig.model.playback?.itemID?.rawValue, rig.second.id, label)
            XCTAssertEqual(rig.backend.rate, 2, "\(label): the saved 1.5×, read after the pick, did not overwrite it")
            XCTAssertEqual(rig.model.playbackCommands.speedSave?.itemID, rig.second.id, label)
        }
    }

    func testSavedSpeedAppliesWhenNothingIsPickedDuringTheLoad() async throws {
        let rig = try await makeRig("speed-saved-applies")
        await loadPausedThroughOwner(rig.model, rig.first)
        XCTAssertEqual(rig.backend.rate, Float(WiltedMacModel.initialPlaybackRate),
                       "the first episode has no saved speed, so the default plays")

        rig.model.playEpisode(rig.second)
        await rig.model.waitForPlaybackOperationForTesting()

        XCTAssertEqual(rig.model.playback?.itemID?.rawValue, rig.second.id)
        XCTAssertEqual(rig.backend.rate, 1.5, "the episode's own saved speed applies")
        XCTAssertEqual(rig.model.playbackRate, 1.5)
        XCTAssertNil(rig.model.playbackCommands.speedSave, "a load saves no speed of its own")
    }
}

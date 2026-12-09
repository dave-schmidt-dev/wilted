import Foundation
import XCTest
@testable import WiltedMac
import WiltedDomain
import WiltedProducer

@MainActor
extension WiltedMacPlaybackCommandTests {
    func testRewindRefusalKeepsTargetAndOffersRetry() async throws {
        let (model, backend, episode) = makePlaybackCommandModel()
        await loadPausedThroughOwner(model, episode)
        backend.currentTime = 42
        model.startPlayback()
        await model.waitForPlaybackOperationForTesting()
        backend.refusesPlay = true

        model.rewind()
        await model.waitForPlaybackOperationForTesting()
        await model.joinPlaybackCheckpoints()

        XCTAssertEqual(model.playbackCommands.failure?.kind, .refused)
        XCTAssertTrue(model.canRetryPlayback)
        XCTAssertEqual(model.playbackPositionSeconds, 27, accuracy: 0.001)
        let playback = try XCTUnwrap(model.playback)
        let store = try XCTUnwrap(model.store)
        let itemID = try XCTUnwrap(playback.itemID)
        let revisionID = try XCTUnwrap(playback.revisionID)
        let state = try await store.playbackState(for: itemID, revisionID: revisionID)
        XCTAssertEqual(state?.positionSeconds, 27)

        backend.refusesPlay = false
        model.retryPlayback()
        await model.waitForPlaybackOperationForTesting()
        XCTAssertTrue(model.isPlaying)
        XCTAssertEqual(backend.currentTime, 27, accuracy: 0.001)
        await model.close()
    }

    func testRouteRecoveryRefusalOffersRetryAndKeepsCheckpoint() async throws {
        let (model, backend, episode) = makePlaybackCommandModel()
        await loadPausedThroughOwner(model, episode)
        backend.currentTime = 33
        model.startPlayback()
        await model.waitForPlaybackOperationForTesting()
        backend.refusesPlay = true

        model.recoverAudioRoute()
        await model.waitForPlaybackOperationForTesting()
        await model.joinPlaybackCheckpoints()

        XCTAssertEqual(model.playbackCommands.failure?.kind, .refused)
        XCTAssertTrue(model.canRetryPlayback)
        XCTAssertEqual(model.playbackPositionSeconds, 33, accuracy: 0.001)
        let playback = try XCTUnwrap(model.playback)
        let store = try XCTUnwrap(model.store)
        let itemID = try XCTUnwrap(playback.itemID)
        let revisionID = try XCTUnwrap(playback.revisionID)
        let state = try await store.playbackState(for: itemID, revisionID: revisionID)
        XCTAssertEqual(state?.positionSeconds, 33)

        backend.refusesPlay = false
        model.retryPlayback()
        await model.waitForPlaybackOperationForTesting()
        XCTAssertTrue(model.isPlaying)
        XCTAssertEqual(backend.currentTime, 33, accuracy: 0.001)
        await model.close()
    }

    func testRestartRefusalCheckpointsTargetAndOffersRetry() async throws {
        let (model, backend, episode) = makePlaybackCommandModel()
        await loadPausedThroughOwner(model, episode)
        backend.currentTime = 50
        model.startPlayback()
        await model.waitForPlaybackOperationForTesting()
        backend.refusesPlay = true

        model.restartPlayback()
        await model.waitForPlaybackOperationForTesting()

        XCTAssertEqual(model.playbackCommands.failure?.kind, .refused)
        XCTAssertTrue(model.canRetryPlayback)
        XCTAssertEqual(model.playbackPositionSeconds, 0, accuracy: 0.001)
        let playback = try XCTUnwrap(model.playback)
        let store = try XCTUnwrap(model.store)
        let itemID = try XCTUnwrap(playback.itemID)
        let revisionID = try XCTUnwrap(playback.revisionID)
        let state = try await store.playbackState(for: itemID, revisionID: revisionID)
        XCTAssertEqual(state?.positionSeconds, 0)
        XCTAssertEqual(state?.intent, .restart)

        backend.refusesPlay = false
        model.retryPlayback()
        await model.waitForPlaybackOperationForTesting()
        XCTAssertTrue(model.isPlaying)
        XCTAssertEqual(backend.currentTime, 0, accuracy: 0.001)
        await model.close()
    }
}

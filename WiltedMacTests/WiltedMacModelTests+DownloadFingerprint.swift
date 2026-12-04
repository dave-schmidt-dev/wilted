import Foundation
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

extension WiltedMacModelTests {
    /// The download checkpoint's fingerprint comes from one of three places,
    /// each over the same fixture: an explicit fingerprint (which bypasses
    /// resolution), an injected resolver gated until the test releases it (the
    /// forced marker must persist until then, with exactly one resolution), and
    /// a resolver that yields nothing (the forced marker and verified bytes
    /// stay, with a failure message).
    func testDownloadCheckpointExplicitFingerprintPrecedesInjectedResolver() async throws {
        for variant in [CheckpointVariant.explicit, .gatedResolver, .nilResolver] {
            do {
                try await runCheckpointVariant(variant)
            } catch {
                XCTFail("[\(variant.label)] threw \(error)")
            }
        }
    }

    private enum CheckpointVariant {
        case explicit, gatedResolver, nilResolver

        var label: String {
            switch self {
            case .explicit: "explicit fingerprint"
            case .gatedResolver: "gated injected resolver"
            case .nilResolver: "resolver yields nothing"
            }
        }

        var suffix: String {
            switch self {
            case .explicit: "explicit"
            case .gatedResolver: "delayed"
            case .nilResolver: "nil"
            }
        }
    }

    private func runCheckpointVariant(_ variant: CheckpointVariant) async throws {
        let label = variant.label
        let entered: XCTestExpectation? = variant == .gatedResolver
            ? expectation(description: "download resolver entered") : nil
        let released = FingerprintGate()
        defer { Task { await released.open() } }
        let resolver: DownloadCheckpointResolver
        switch variant {
        case .explicit:
            resolver = DownloadCheckpointResolver(value: "must-not-win")
        case .gatedResolver:
            resolver = DownloadCheckpointResolver(value: "download-resolved", gate: released,
                                                  entered: { entered?.fulfill() })
        case .nilResolver:
            resolver = DownloadCheckpointResolver(value: nil)
        }
        let fixture = try await checkpointDownloadFixture(
            variant.suffix, resolver: resolver,
            explicitFingerprint: variant == .explicit ? "explicit-download" : nil
        )
        let callsAfterLaunch = await resolver.calls
        XCTAssertEqual(callsAfterLaunch, 0,
                       "[\(label)] launch has no rule and no override, so it resolves nothing")
        fixture.model.downloadEpisode(fixture.episode)

        switch variant {
        case .explicit:
            await fixture.model.waitForPodcastOperations()
            try await assertCheckpointDownload(fixture, fingerprint: "explicit-download", label: label)
            let calls = await resolver.calls
            XCTAssertEqual(calls, 0, "[\(label)] the explicit fingerprint bypasses download resolution")
        case .gatedResolver:
            if let entered { await fulfillment(of: [entered], timeout: 5) }
            let pending = try await fixture.store.requiresForcedRedownload(for: fixture.id)
            XCTAssertTrue(pending, "[\(label)] the checkpoint cannot commit before resolution")
            XCTAssertFalse(fixture.model.isClosingTemporaryState,
                           "[\(label)] the main actor remains responsive")
            await released.open()
            await fixture.model.waitForPodcastOperations()
            try await assertCheckpointDownload(fixture, fingerprint: "download-resolved", label: label)
            let calls = await resolver.calls
            XCTAssertEqual(calls, 1, "[\(label)] exactly one download resolution")
        case .nilResolver:
            await fixture.model.waitForPodcastOperations()
            try await assertCheckpointDownload(fixture, fingerprint: nil, label: label)
            let message = try XCTUnwrap(fixture.model.podcastOperationMessage)
            XCTAssertTrue(message.contains("recovery checkpoint could not be saved"),
                          "[\(label)] the failure is named")
            let calls = await resolver.calls
            XCTAssertEqual(calls, 1, "[\(label)] one resolver call")
        }
        try await fixture.model.close()
    }

    private struct CheckpointDownloadFixture {
        let model: WiltedMacModel
        let store: LocalLibraryStore
        let id: ItemID
        let episode: WiltedMacEpisode
        let bytes: Data
    }

    private func checkpointDownloadFixture(
        _ suffix: String, resolver: DownloadCheckpointResolver,
        explicitFingerprint: String? = nil
    ) async throws -> CheckpointDownloadFixture {
        let directory = temporaryDirectory("checkpoint-\(suffix)")
        let feedURL = try XCTUnwrap(URL(string: "https://feeds.example.test/checkpoint-\(suffix).xml"))
        let enclosure = try XCTUnwrap(URL(string: "https://media.example.test/checkpoint-\(suffix).mp3"))
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let id = try ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: suffix, enclosureURL: enclosure)
        let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        let bytes = Data("verified-checkpoint-\(suffix)".utf8)
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(feed: try PodcastFeed(itemID: feedID, canonicalURL: feedURL,
                                                           title: "Checkpoint", createdAt: created))
                try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
                try await store.save(episode: try PodcastEpisode(
                    itemID: id, feedID: feedID, feedURL: feedURL, rssGUID: suffix,
                    title: "Checkpoint \(suffix)", publishedTime: created, enclosureURL: enclosure,
                    enclosureMediaType: "audio/mpeg", createdAt: created
                ))
                try await store.save(feedAutomationPolicy: FeedAutomationPolicy(
                    autoKeep: .off, autoDownload: .off, autoPrepare: .off
                ), for: feedID)
                return store
            },
            podcastDownloadTransportFactory: {
                StubPodcastDownloadTransport(events: [
                    .response(.init(url: enclosure, statusCode: 200, mediaType: "audio/mpeg",
                                    expectedByteCount: Int64(bytes.count))), .data(bytes)
                ])
            },
            podcastMediaValidatorFactory: { StubPodcastMediaValidator(duration: 12) },
            pipelineFingerprint: explicitFingerprint,
            pipelineFingerprintResolution: { await resolver.resolve() },
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        addTeardownBlock { try await model.close() }
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        XCTAssertEqual(model.startupState, .ready)
        let store = try XCTUnwrap(model.store)
        // Install after bootstrap so recovery cannot start the transfer before
        // the test has control of the download-time resolution boundary.
        let requestID = LocalLibraryStore.forcedRedownloadRequestPrefix + id.rawValue
        let error = try ProducerError(code: .invalidRequest, message: "fresh bytes required",
                                      retryable: true, stage: "pipeline-invalidation")
        let evidence = try PreparationEvidence(kind: "podcast-pipeline-invalidation", fields: [
            "fingerprint": "old-checkpoint", "requiresRedownload": "true"
        ])
        let status = try PreparationStatus(
            stage: .failed, detail: error.message, cancellable: false,
            terminalResult: try PreparationTerminalResult(outcome: .failed, error: error),
            emittedAt: created, evidence: evidence
        )
        try await store.record(preparation: PreparationJournalEntry(
            id: requestID + "|marker", itemID: id, requestID: requestID, status: status
        ))
        return CheckpointDownloadFixture(model: model, store: store, id: id,
            episode: try XCTUnwrap(model.episodes.first { $0.id == id.rawValue }), bytes: bytes)
    }

    private func assertCheckpointDownload(_ fixture: CheckpointDownloadFixture,
                                          fingerprint: String?, label: String) async throws {
        let download = try await fixture.store.download(for: fixture.id)
        XCTAssertEqual(download?.status, .completed, "[\(label)] the download completed")
        let revisions = try await fixture.store.revisions(for: fixture.id)
        let revision = try XCTUnwrap(revisions.first)
        XCTAssertEqual(try Data(contentsOf: revision.mediaURL), fixture.bytes, "[\(label)] the verified bytes are kept")
        let forced = try await fixture.store.requiresForcedRedownload(for: fixture.id)
        XCTAssertEqual(forced, fingerprint == nil, "[\(label)] the forced marker matches resolution")
        let journal = try await fixture.store.preparationJournal(
            for: LocalLibraryStore.resetPreparationRequestPrefix + fixture.id.rawValue)
        if let fingerprint {
            XCTAssertEqual(journal.last?.status.evidence?.fields["fingerprint"], fingerprint, "[\(label)] fingerprint recorded")
            XCTAssertEqual(journal.last?.status.evidence?.fields["requiresRedownload"], "false", "[\(label)] marker cleared")
        } else {
            XCTAssertTrue(journal.isEmpty, "[\(label)] unresolved provenance cannot create a reset marker")
        }
    }

}

/// A download-time fingerprint resolution whose gate makes the checkpoint's
/// commit boundary observable.
private actor DownloadCheckpointResolver {
    private(set) var calls = 0
    private let value: String?
    private let gate: FingerprintGate?
    private let entered: @Sendable () -> Void

    init(value: String?, gate: FingerprintGate? = nil,
         entered: @escaping @Sendable () -> Void = {}) {
        self.value = value
        self.gate = gate
        self.entered = entered
    }

    func resolve() async -> String? {
        calls += 1
        entered()
        await gate?.wait()
        return value
    }
}

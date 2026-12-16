import CryptoKit
import Foundation
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

/// Reusable synthetic downloaded input for the subprocess and model fixtures.
enum WiltedBackgroundPreparationFixture {
    static func seedDownloadedEpisode(
        episodeID: ItemID,
        guid: String,
        feedID: ItemID,
        feedURL: URL,
        enclosureURL: URL,
        directory: URL,
        store: LocalLibraryStore,
        created: Timestamp
    ) async throws {
        try await store.save(episode: PodcastEpisode(
            itemID: episodeID, feedID: feedID, feedURL: feedURL,
            rssGUID: guid, title: "Fixture episode",
            publishedTime: created, enclosureURL: enclosureURL, enclosureMediaType: "audio/mpeg",
            createdAt: created
        ))
        let audioURL = directory.appendingPathComponent("\(guid).m4a")
        let assembled = try AudioAssembler().assemble(
            pcm: (0..<(44_100 * 10)).map {
                Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / 44_100))
            }, itemID: episodeID, destinationURL: audioURL
        )
        let revision = try AudioRevision(
            itemID: episodeID,
            revisionID: try RevisionID.derive(
                podcastDownloadedAudioItemID: episodeID, contentHash: assembled.revision.contentHash
            ),
            durationSeconds: assembled.revision.durationSeconds,
            byteCount: assembled.revision.byteCount,
            contentHash: assembled.revision.contentHash,
            mediaType: assembled.revision.mediaType,
            createdAt: created,
            schemaVersion: assembled.revision.schemaVersion
        )
        try await store.finalizePodcastDownload(
            revision: revision, mediaURL: audioURL,
            download: PodcastDownload(
                episodeID: episodeID, status: .completed,
                bytesReceived: revision.byteCount, expectedByteCount: revision.byteCount,
                localURL: audioURL, contentHash: revision.contentHash, updatedAt: created
            )
        )
        try await store.save(transcript: Transcript(
            itemID: episodeID, revisionID: revision.revisionID,
            availability: .available, text: "Published fixture transcript.", timing: .published,
            cues: [try TranscriptCue(startSeconds: 0, endSeconds: 0.5, text: "Published fixture transcript.")],
            updatedAt: created
        ))
    }
}

actor WiltedBackgroundNoOpPreparationRunner: PodcastPipelineRunning {
    private(set) var invocations = 0
    private(set) var stageCounts: [String: Int] = [:]
    private let directory: URL
    private let mismatchFirstCut: Bool

    private var stopStage: String?
    private var revokeAccess: URL?
    init(directory: URL, mismatchFirstCut: Bool = false) {
        self.directory = directory
        self.mismatchFirstCut = mismatchFirstCut
    }

    func stopWhenReturning(stage: String, revokingAt flag: URL? = nil) {
        stopStage = stage
        revokeAccess = flag
    }

    func run(
        request: Data,
        onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws -> Data {
        invocations += 1
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: request) as? [String: Any])
        let stage = fields["adStage"] as? String ?? "plain"
        stageCounts[stage, default: 0] += 1
        if stopStage == stage {
            // Simulate a non-cooperative worker that delivers success before
            // the next cancellation polling tick, after Stop was persisted.
            if let revokeAccess {
                try Data().write(to: revokeAccess)
            } else {
                let url = directory.appendingPathComponent(WiltedBackgroundOwner.activeRunName)
                let run = try JSONDecoder().decode(WiltedBackgroundRun.self, from: Data(contentsOf: url))
                XCTAssertTrue(try WiltedBackgroundHandoff.requestStop(runID: run.event.id, in: directory))
            }
        }
        if stage == "transcript" {
            let cues = [LabellerCue(id: 0, start: 0, end: 0.5, text: "Published fixture transcript.")]
            let data = try JSONEncoder().encode(cues)
            let cuesURL = directory.appendingPathComponent("background-labeller-cues.json")
            try data.write(to: cuesURL)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return try JSONSerialization.data(withJSONObject: [
                "ok": true, "protocolVersion": 2, "adStage": "transcript", "timing": "aligned",
                "durationSeconds": 10.0, "labellerCuesPath": cuesURL.path, "labellerCuesDigest": digest,
            ] as [String: Any])
        }
        if stage == "cut", mismatchFirstCut, stageCounts[stage] == 1 {
            return try JSONSerialization.data(withJSONObject: [
                "ok": false, "code": "labelled-cues-mismatch", "message": "fixture digest mismatch",
            ] as [String: Any])
        }
        let audioPath = try XCTUnwrap(fields["audioPath"] as? String)
        let report: [String: Any]
        if stage == "cut" {
            report = [
                "outcome": "noAds", "rawNominations": [[String: Any]](),
                "audit": [
                    "adEngine": "labelled", "breaksProposed": 0, "breaksCut": 0,
                    "breaksLeftIn": 0, "leftIn": [[String: Any]](),
                    "labellerModelID": AdLabellerPreferences.defaultModelID,
                    "labellerLevel": AdLabellerPreferences.defaultLevel,
                    "labellerPromptVersion": EpisodeLabeller.promptVersion,
                    "heldSpans": [[String: Any]](), "incompleteError": NSNull(), "warning": NSNull(),
                ],
            ]
        } else {
            report = ["outcome": "disabled", "rawNominations": [[String: Any]]()]
        }
        let response: [String: Any] = [
            "ok": true,
            "protocolVersion": 2,
            "report": report,
            "audioPath": audioPath,
            "timing": "published",
            "cues": [["startSeconds": 0.0, "endSeconds": 0.5, "text": "Published fixture transcript."]],
            "text": "Published fixture transcript.",
            "languageCode": "en",
            "audioChanged": false,
            "removedSeconds": 0.0,
            "durationSeconds": 10.0,
            "adSegments": [[String: Any]](),
            "keepIntervals": [[String: Any]]()
        ]
        onProgress(PodcastPreparationProgress(stage: stage == "cut" ? "ads.cut.start" : "worker.start"))
        return try JSONSerialization.data(withJSONObject: response)
    }
}

actor WiltedBackgroundFakeLabeller: LabellerSending {
    enum Outcome: Sendable {
        case empty
        case rateLimited
        case succeedsThenRateLimited
    }

    private let outcome: Outcome
    private(set) var requestCount = 0
    private(set) var adRequestCount = 0

    init(outcome: Outcome) { self.outcome = outcome }

    func send(
        _ request: LabellerRequest,
        onRequestStarted: @escaping @Sendable () -> Void,
        onProgress: @escaping @Sendable (LabellerProgress) -> Void
    ) async throws -> LabellerResponse {
        requestCount += 1
        let isCorrection = request.prompt.hasPrefix("You correct spelling errors in an automatic")
        if !isCorrection { adRequestCount += 1 }
        onRequestStarted()
        switch outcome {
        case .empty:
            let reply = isCorrection
                ? #"{"replace":[{"from":"Published","to":"Publisht","rule":"a","why":"fixture"}],"unsure":[]}"#
                : #"{"breaks":[]}"#
            return LabellerResponse(text: reply, usage: LabellerUsage())
        case .rateLimited:
            throw LabellerFailure.rateLimited(retryAfter: 30)
        case .succeedsThenRateLimited:
            if isCorrection {
                return LabellerResponse(
                    text: #"{"replace":[{"from":"Published","to":"Publisht","rule":"a","why":"fixture"}],"unsure":[]}"#,
                    usage: LabellerUsage())
            }
            guard adRequestCount == 1 else { throw LabellerFailure.rateLimited(retryAfter: 30) }
            return LabellerResponse(text: #"{"breaks":[]}"#, usage: LabellerUsage())
        }
    }
}

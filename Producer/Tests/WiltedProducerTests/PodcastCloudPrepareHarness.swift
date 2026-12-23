import CryptoKit
import Foundation
import Testing
import WiltedDomain
@testable import WiltedProducer

struct StaticChapterLoader: PodcastChapterDocumentLoading {
    let result: @Sendable () async throws -> Data
    func load(_ url: URL, maximumBytes: Int) async throws -> Data { try await result() }
}

actor SequenceLabellerSender: LabellerSending {
    private var replies: [String]
    init(_ replies: [String]) { self.replies = replies }
    func send(
        _ request: LabellerRequest,
        onRequestStarted: @escaping @Sendable () -> Void,
        onProgress: @escaping @Sendable (LabellerProgress) -> Void
    ) async throws -> LabellerResponse {
        onRequestStarted()
        let text = replies.isEmpty ? #"{"replace":[],"unsure":[]}"# : replies.removeFirst()
        return LabellerResponse(text: text, usage: LabellerUsage())
    }
}

struct CloudPrepareHarness: @unchecked Sendable {
    let root: URL
    let workDirectory: URL
    let store: LocalLibraryStore
    let feedID: ItemID
    let episodeID: ItemID
    let cloudConfig: PodcastCloudTranscriptionConfig
    let defaults: UserDefaults
    let defaultsName: String
    let adPreferences: AdLabellerPreferences
    let spellingPreferences: TranscriptCorrectionPreferences

    static let requestID = "11111111-2222-4333-8444-555555555555"
    static let secondRequestID = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
    static let now = Date(timeIntervalSince1970: 1_700_000_200)
    static let sourceBytes = Data("original-cloud-source-mp3-bytes".utf8)
    static let cutBytes = Data("cut-cloud-output-mp3-bytes".utf8)

    init(
        enclosureAddress: String = "https://cdn.example.test/cloud-ep.mp3",
        title: String = "Cloud Episode",
        notes: String? = "Guest: Ada Lovelace",
        chapterSource: PodcastChapterSource? = nil,
        imageDigest: String = PodcastPreparationPipelineTests.cloudImageDigest,
        keepEpisode: Bool = true
    ) async throws {
        root = try PodcastPreparationPipelineTests.Fixture.temporaryDirectory()
        workDirectory = root.appendingPathComponent("Work", isDirectory: true)
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        store = try LocalLibraryStore(url: root.appendingPathComponent("library.sqlite"))
        cloudConfig = try PodcastPreparationPipelineTests.writeCloudConfig(in: root, imageDigest: imageDigest)

        let feedURL = try #require(URL(string: PodcastPreparationPipelineTests.Fixture.feedAddress))
        let enclosureURL = try #require(URL(string: enclosureAddress))
        feedID = try ItemID.derivePodcastFeed(from: feedURL)
        episodeID = try ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: "cloud-1", enclosureURL: enclosureURL)
        try await store.save(feed: PodcastFeed(
            itemID: feedID, canonicalURL: feedURL, title: "Cloud Garden Show",
            createdAt: Timestamp(Self.now)))
        try await store.save(episode: PodcastEpisode(
            itemID: episodeID, feedID: feedID, feedURL: feedURL, rssGUID: "cloud-1",
            title: title, enclosureURL: enclosureURL, enclosureMediaType: "audio/mpeg",
            enclosureByteCount: Int64(Self.sourceBytes.count), chapterSource: chapterSource,
            notes: notes, createdAt: Timestamp(Self.now)))
        if keepEpisode {
            _ = try await store.save(episodeDecision: EpisodeDecisionRecord(
                episodeID: episodeID, decision: .keep, source: .manual, decidedAt: Timestamp(Self.now)))
        }

        defaultsName = "PodcastCloudPrepareTests.\(UUID().uuidString)"
        defaults = try #require(UserDefaults(suiteName: defaultsName))
        adPreferences = AdLabellerPreferences(preferences: defaults)
        adPreferences.isEnabled = true
        adPreferences.setConfirmed(feedID: feedID.rawValue, true)
        spellingPreferences = TranscriptCorrectionPreferences(preferences: defaults)
    }

    func remove() {
        defaults.removePersistentDomain(forName: defaultsName)
        try? FileManager.default.removeItem(at: root)
    }

    func enableProviderSpelling(_ provider: AdLabellerProvider = .opencodeGoKey) {
        spellingPreferences.destination = .provider(provider)
        spellingPreferences.isEnabled = true
    }

    func cloudPolicy(
        removeAds: Bool = true,
        removeSelfPromotion: Bool = false,
        evenOutVoiceLoudness: Bool = false,
        config: PodcastCloudTranscriptionConfig? = nil
    ) -> PodcastPreparationPolicySnapshot {
        PodcastPreparationPolicySnapshot(
            transcriptPolicy: .alwaysTranscribe, transcriptionModel: .cloud,
            cloudTranscription: config ?? cloudConfig, removeAds: removeAds,
            removeSelfPromotion: removeSelfPromotion, evenOutVoiceLoudness: evenOutVoiceLoudness)
    }

    func pipeline(
        runner: any PodcastPipelineRunning = WorkerStub(response: ["ok": true]),
        chapterLoader: any PodcastChapterDocumentLoading = StaticChapterLoader { throw URLError(.fileDoesNotExist) },
        includeLabelling: Bool = true,
        hasAdKey: Bool = false
    ) -> PodcastPreparationPipeline {
        let services: PodcastLabellingServices? = includeLabelling ? PodcastLabellingServices(
            preferences: adPreferences,
            counter: LabellerRequestCounter(preferences: defaults),
            keyStore: InMemoryLabellerKeyStore(key: hasAdKey ? "invented-key-0123456789abcdef" : nil),
            sender: MarkedCueLabellerSender()) : nil
        return PodcastPreparationPipeline(
            store: store, workDirectory: workDirectory, runner: runner,
            chapterLoader: chapterLoader, now: { Self.now },
            labelling: services, transcriptCorrectionPreferences: spellingPreferences)
    }

    @discardableResult
    func issuePendingTicket(policy: PodcastPreparationPolicySnapshot) async throws -> WorkTicket {
        let data = try JSONEncoder().encode(policy)
        return try await store.issueWorkTicket(
            kind: .podcastPreparation, subjectID: episodeID.rawValue,
            policySnapshot: data, requestedAt: Timestamp(Self.now))
    }

    /// Takes the request back the three ways an owner or the app can.
    func withdraw(_ change: String, policy: PodcastPreparationPolicySnapshot) async throws {
        let later = Timestamp(Self.now.addingTimeInterval(60))
        switch change {
        case "cancelled":
            _ = try await store.applyWorkTicketTransition(
                kind: .podcastPreparation, subjectID: episodeID.rawValue, to: .cancelled, at: later)
        case "replaced":
            let mark = try #require(policy.cloudRequest)
            #expect(try await store.rebindCloudRequest(
                episodeID: episodeID, old: mark.requestID, new: Self.secondRequestID,
                policy: policy.withCloudRequest(PodcastCloudRequestMark(
                    requestID: Self.secondRequestID, adFinding: mark.adFinding, spelling: mark.spelling)),
                at: later))
        default:
            _ = try await store.save(episodeDecision: EpisodeDecisionRecord(
                episodeID: episodeID, decision: .skip, source: .manual, decidedAt: later))
        }
    }

    func writeCollectedAudio(_ data: Data = cutBytes, name: String = "ready.mp3") throws -> URL {
        let dir = root.appendingPathComponent("collect-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func collectAnswer(
        requestID: String = requestID,
        audioURL: URL,
        outputBytes: Data = cutBytes,
        sourceBytes: Data = sourceBytes,
        audioSeconds: Double = 12.0,
        outputChanged: Bool = true,
        imageDigest: String? = nil,
        adsOutcome: String = "checked",
        adsFailure: String? = nil,
        workerReportOutcome: String = "cut",
        cues: [[String: Any]]? = nil,
        text: String? = nil,
        chapters: [[String: Any]] = [["startSeconds": 0.0, "title": "Intro"], ["startSeconds": 8.0, "title": "Main"]],
        spelling: Any? = ["requested": false, "replies": [Any](), "failures": [Any]()]
    ) throws -> Data {
        let resolvedCues = cues ?? [
            ["startSeconds": 0.0, "endSeconds": 3.0, "text": "Welcome back to the show."],
            ["startSeconds": 3.0, "endSeconds": 7.5, "text": "Guest Ada Love Lace joins us."],
        ]
        let resolvedText = text ?? resolvedCues.compactMap { $0["text"] as? String }.joined(separator: "\n")
        let adSegments: [[String: Any]] = workerReportOutcome == "cut"
            ? [["startSeconds": 3.0, "endSeconds": 7.5, "label": "host read", "confidence": 0.91, "kind": "paid advertising"]]
            : []
        let keepIntervals: [[String: Any]] = workerReportOutcome == "cut"
            ? [["startSeconds": 0.0, "endSeconds": 3.0, "outputStartSeconds": 0.0],
               ["startSeconds": 7.5, "endSeconds": 12.0, "outputStartSeconds": 3.0]]
            : []
        let report: [String: Any]
        if workerReportOutcome == "disabled" {
            report = ["outcome": "disabled", "rawNominations": [[String: Any]]()]
        } else {
            let cutCount = workerReportOutcome == "cut" ? adSegments.count : 0
            report = [
                "outcome": workerReportOutcome, "rawNominations": adSegments,
                "audit": WorkerStub.labelledAudit(
                    proposed: cutCount, cut: cutCount,
                    modelID: "gemini-helium", level: "low", promptVersion: EpisodeLabeller.promptVersion),
            ]
        }
        let worker: [String: Any] = [
            "ok": true, "protocolVersion": 2, "timing": "aligned",
            "audioPath": audioURL.path, "audioChanged": outputChanged,
            "durationSeconds": outputChanged ? 7.5 : audioSeconds,
            "text": resolvedText, "cues": resolvedCues,
            "removedSeconds": workerReportOutcome == "cut" ? 4.5 : 0.0,
            "adSegments": adSegments, "keepIntervals": keepIntervals,
            "report": report,
        ]
        var adsObj: [String: Any] = [
            "outcome": adsOutcome,
            "breaks": workerReportOutcome == "cut" ? [[
                "startSeconds": 3.0, "endSeconds": 7.5, "kind": "sponsor",
                "label": "must-cut", "advertisers": ["Acme"],
            ]] : [[String: Any]](),
            "rejected": [[String: Any]](),
        ]
        if let adsFailure { adsObj["failure"] = adsFailure }
        var resultDoc: [String: Any] = [
            "schema": 1, "ok": true, "requestID": requestID,
            "sourceSHA256": Self.sha256Hex(sourceBytes),
            "byteCount": sourceBytes.count, "audioSeconds": audioSeconds,
            "cues": [
                ["id": 0, "start": 0.0, "end": 3.0, "text": "Welcome back to the show."],
                ["id": 1, "start": 3.0, "end": 7.5, "text": "Sponsor break."],
                ["id": 2, "start": 7.5, "end": 12.0, "text": "Guest Ada Love Lace joins us."],
            ],
            "chapters": chapters, "imageDigest": imageDigest ?? cloudConfig.imageDigest,
            "ads": adsObj, "model": "gemini-helium", "worker": worker,
            "output": [
                "sha256": Self.sha256Hex(outputBytes),
                "byteCount": outputBytes.count, "changed": outputChanged,
            ],
        ]
        if let spelling { resultDoc["spelling"] = spelling }
        let root: [String: Any] = [
            "ok": true, "operation": "cloud-collect", "protocolVersion": 2,
            "requestID": requestID, "bytesTransferred": outputBytes.count,
            "audioPath": audioURL.path, "result": resultDoc,
        ]
        return try JSONSerialization.data(withJSONObject: root)
    }
}

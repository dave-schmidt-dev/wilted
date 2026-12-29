import SwiftUI
import Vision
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

@MainActor
extension WiltedMacFeedPolicyViewTests {
    func testSettingsSavedBeforeTheGlobalDefaultsExistReadAsOffAndUnlimited() throws {
        let current = try JSONEncoder().encode(WiltedAutomationSettings.defaults)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: current) as? [String: Any])
        object.removeValue(forKey: "autoKeepNewEpisodes")
        object.removeValue(forKey: "keptLimitPerFeed")
        let legacy = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(WiltedAutomationSettings.self, from: legacy)
        XCTAssertEqual(decoded, WiltedAutomationSettings.defaults)
        XCTAssertFalse(decoded.autoKeepNewEpisodes)
        XCTAssertNil(decoded.keptLimitPerFeed)
        let limited = WiltedAutomationSettings.defaults.settingKeptLimitPerFeed(0)
        XCTAssertNil(limited.keptLimitPerFeed, "a limit below one is No limit, never zero")
    }

    // MARK: Narrow and wide


    func testPolicyAndRuleWritesDuringReloadRemainVisibleAndDurable() async throws {
        let model = await WiltedMacHeadless.model(
            self, ["--wilted-ui-fixture-ready", "--wilted-ui-fixture-podcasts"], suffix: "feed-policy-write-race"
        )
        addTeardownBlock { await model.close() }
        let subscription = try XCTUnwrap(model.subscriptions.first)
        let feedID = try ItemID(rawValue: subscription.id)
        let store = try XCTUnwrap(model.store)
        let board = WiltedMacFeedPolicyBoard(model: model)
        await board.reload()

        let policyGate = FeedPolicyReloadGate()
        board.afterFeedPolicyReadHookForTesting = { _ in await policyGate.pause() }
        let policyReload = Task { await board.reload() }
        await policyGate.waitUntilEntered()
        XCTAssertTrue(board.update(subscription.id, keptLimit: .explicit(3)))
        XCTAssertEqual(board.policy(for: subscription.id).keptLimit, .explicit(3))
        await board.settle()
        board.afterFeedPolicyReadHookForTesting = nil
        await policyGate.release()
        await policyReload.value
        XCTAssertEqual(board.policy(for: subscription.id).keptLimit, .explicit(3))
        let storedPolicy = try await store.feedAutomationPolicy(for: feedID)
        XCTAssertEqual(storedPolicy.keptLimit, .explicit(3))

        let rulesGate = FeedPolicyReloadGate()
        board.afterFeedPolicyReadHookForTesting = { _ in await rulesGate.pause() }
        let rulesReload = Task { await board.reload() }
        await rulesGate.waitUntilEntered()
        let savedRules = EpisodeMatchRules(rules: [
            EpisodeMatchRule(field: .title, includePattern: "never matches", action: .skip)
        ])
        XCTAssertTrue(board.replaceRules(savedRules, for: subscription.id))
        XCTAssertEqual(board.rules(for: subscription.id), savedRules)
        await board.settle()
        board.afterFeedPolicyReadHookForTesting = nil
        await rulesGate.release()
        await rulesReload.value
        XCTAssertEqual(board.rules(for: subscription.id), savedRules)
        let storedRules = try await store.episodeMatchRules(for: feedID)
        XCTAssertEqual(storedRules, savedRules)
    }

    func testNewsWriteDuringReloadRemainsVisibleAndDurable() async throws {
        let directory = wiltedTemporaryDirectory("feed-policy-news-race")
        let feedURL = try XCTUnwrap(URL(string: "https://feeds.example.test/news.xml"))
        let createdAt = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        let articleFeed = try ArticleFeed(canonicalURL: feedURL, title: "News feed", createdAt: createdAt)
        let feedID = articleFeed.itemID
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(articleFeed: articleFeed)
                try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: createdAt))
                return store
            },
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        addTeardownBlock { await model.close() }
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        let subscription = try XCTUnwrap(model.subscriptions.first)
        XCTAssertEqual(subscription.id, feedID.rawValue)
        let store = try XCTUnwrap(model.store)
        let board = WiltedMacFeedPolicyBoard(model: model)
        await board.reload()
        XCTAssertTrue(board.isArticleFeed(feedID.rawValue))

        let gate = FeedPolicyReloadGate()
        board.afterFeedPolicyReadHookForTesting = { _ in await gate.pause() }
        let reload = Task { await board.reload() }
        await gate.waitUntilEntered()
        XCTAssertTrue(board.setNews(true, for: feedID.rawValue))
        XCTAssertTrue(board.isNews(feedID.rawValue))
        await board.settle()
        board.afterFeedPolicyReadHookForTesting = nil
        await gate.release()
        await reload.value

        XCTAssertTrue(board.isNews(feedID.rawValue))
        let storedNews = try await store.isNews(feedID: feedID)
        XCTAssertTrue(storedNews)
    }

    func testPreloadedCapacitySnapshotRemainsVisibleDuringBlockedReload() async throws {
        let model = await WiltedMacHeadless.model(
            self, ["--wilted-ui-fixture-ready", "--wilted-ui-fixture-podcasts"], suffix: "feed-policy-reload"
        )
        addTeardownBlock { await model.close() }
        let subscription = try XCTUnwrap(model.subscriptions.first)
        let board = WiltedMacFeedPolicyBoard(model: model)
        await board.reload()
        let committedPolicy = board.policy(for: subscription.id)
        XCTAssertTrue(board.isLoaded(subscription.id))

        let gate = FeedPolicyReloadGate()
        board.reloadReadHookForTesting = { await gate.pause() }
        let reload = Task { await board.reload() }
        await gate.waitUntilEntered()
        XCTAssertTrue(board.isLoading)
        XCTAssertTrue(board.isLoaded(subscription.id))
        XCTAssertEqual(board.policy(for: subscription.id), committedPolicy)

        let capacity: [String]
        do {
            capacity = try WiltedMacHeadless.recognizedText(
                WiltedMacFeedCapacityLabel(board: board, subscription: subscription),
                size: CGSize(width: 360, height: 80)
            )
        } catch {
            await gate.release()
            await reload.value
            throw error
        }
        let renderedCapacity = capacity.joined(separator: " ")
        XCTAssertFalse(renderedCapacity.contains("Loading settings"), renderedCapacity)
        XCTAssertTrue(renderedCapacity.contains("kept"), renderedCapacity)

        await gate.release()
        await reload.value
        XCTAssertTrue(board.isLoaded(subscription.id))
        XCTAssertEqual(board.policy(for: subscription.id), committedPolicy)
    }

    func capacityLines(_ model: WiltedMacModel, board: WiltedMacFeedPolicyBoard, width: CGFloat) throws -> [String] {
        let view = WiltedMacFeedsView(model: model, policyBoard: board)
            .environment(\.wiltedTextScale, model.textScale)
        let bitmap = try WiltedMacHeadless.render(view, size: CGSize(width: width, height: 1_400), scale: 2)
        XCTAssertEqual(bitmap.pixelsWide, Int(width) * 2)
        let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                      uniformTypeIdentifier: "public.png")
        attachment.name = "waiting-for-space-\(model.feedsEpisodeCandidates.count)-rows-\(Int(width))"
        attachment.lifetime = .keepAlways
        add(attachment)
        return try WiltedMacHeadless.recognizedLines(in: bitmap, readEnglish: true).map(\.text)
    }

    /// OCR uses the exact canvas so page layout changes do not clip the visible controls. The dark
    /// pass only attaches an image for a person to look at, so a test that reads text renders light only.
    func capture<V: View>(
        _ view: V, _ name: String, width: CGFloat, height: CGFloat, lightOnly: Bool = false,
        topReadHeight: CGFloat? = nil
    ) throws -> String {
        let size = CGSize(width: width, height: height)
        var text = ""
        for dark in lightOnly ? [false] : [false, true] {
            let scheme: ColorScheme = dark ? .dark : .light
            let content = view.environment(\.colorScheme, scheme)
                .frame(width: width, height: height, alignment: .topLeading)
                .background(WiltedTheme.color(.card, scheme: scheme))
            let bitmap = try WiltedMacHeadless.render(content, size: size)
            if !dark {
                let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate
                request.usesCPUOnly = true // Keep headless OCR off the shared neural-engine service.
                request.usesLanguageCorrection = true; request.recognitionLanguages = ["en-US"]
                request.customWords = ["Larder", "Processing"]; request.minimumTextHeight = 0.001
                try VNImageRequestHandler(cgImage: XCTUnwrap(bitmap.cgImage)).perform([request])
                text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
                if let topReadHeight {
                    let image = try XCTUnwrap(bitmap.cgImage)
                    let cropHeight = Int(min(topReadHeight, size.height) * CGFloat(image.height) / size.height)
                    let crop = try XCTUnwrap(image.cropping(to: CGRect(
                        x: 0, y: 0, width: image.width, height: cropHeight)))
                    let top = VNRecognizeTextRequest(); top.recognitionLevel = .accurate
                    top.usesCPUOnly = true
                    top.usesLanguageCorrection = true; top.recognitionLanguages = ["en-US"]
                    top.customWords = ["Larder", "Processing"]; top.minimumTextHeight = 0.001
                    try VNImageRequestHandler(cgImage: crop).perform([top])
                    text += " " + (top.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                        .joined(separator: " ")
                }
                if name.hasPrefix("defaults-") {
                    let image = try XCTUnwrap(bitmap.cgImage)
                    let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
                    for observation in request.results ?? [] {
                        // A full pass can drop a right-aligned value beside its label, so each
                        // feed-default row is read again across the canvas's whole width.
                        let found = observation.topCandidates(1).first?.string ?? ""
                        let isRow = found.hasPrefix("Auto download") || found.hasPrefix("Auto prepare")
                        guard found.contains("Set in") || isRow else { continue }
                        let box = isRow ? CGRect(x: 0, y: observation.boundingBox.minY, width: 1,
                                                 height: observation.boundingBox.height) : observation.boundingBox
                        let pixels = CGRect(x: box.minX * bounds.width,
                            y: (1 - box.maxY) * bounds.height, width: box.width * bounds.width,
                            height: box.height * bounds.height).insetBy(dx: -4, dy: -4).intersection(bounds).integral
                        let crop = try XCTUnwrap(image.cropping(to: pixels))
                        let line = VNRecognizeTextRequest(); line.recognitionLevel = .accurate
                        line.usesCPUOnly = true
                        line.usesLanguageCorrection = true; line.recognitionLanguages = ["en-US"]
                        try VNImageRequestHandler(cgImage: crop).perform([line])
                        text += " " + (line.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
                    }
                }
            }
            let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])), uniformTypeIdentifier: "public.png")
            attachment.name = "feed-policy-\(name)-\(dark ? "dark" : "light")"; attachment.lifetime = .keepAlways; add(attachment)
        }
        return text
    }

    func testAutoPrepareBlockedExplanationRendersOnlyWhenSuppressedByGlobalManual() async throws {
        let model = await WiltedMacHeadless.model(
            self, ["--wilted-ui-fixture-ready", "--wilted-ui-fixture-podcasts"], suffix: "auto-prepare-blocked"
        )
        addTeardownBlock { await model.close() }
        let subscription = try XCTUnwrap(model.subscriptions.first)
        let board = WiltedMacFeedPolicyBoard(model: model)
        await board.reload()

        // 1. Initial / unblocked: default processing is immediate, feed is Use global (resolves to On)
        XCTAssertEqual(model.automationSettings.processingPolicy, .immediate)
        XCTAssertFalse(model.automationSettings.prepareEverythingDownloaded)
        XCTAssertEqual(board.policy(for: subscription.id).autoPrepare, .useGlobal)
        XCTAssertEqual(board.resolved(for: subscription.id).autoPrepare, true)
        XCTAssertFalse(board.autoPrepareIsBlockedByManualProcessing(for: subscription.id), "1. unblocked: default processing, Use global")

        // 2. Explicit Auto prepare On under default immediate processing is not blocked
        XCTAssertTrue(board.update(subscription.id, autoPrepare: .on))
        await board.settle()
        XCTAssertEqual(board.policy(for: subscription.id).autoPrepare, .on)
        XCTAssertEqual(board.resolved(for: subscription.id).autoPrepare, true)
        XCTAssertFalse(board.autoPrepareIsBlockedByManualProcessing(for: subscription.id), "2. unblocked: explicit On under immediate processing")

        // 3. Blocked: Processing is Manual, prepareEverythingDownloaded is Off, feed Auto prepare is On
        model.updateAutomationSettings { settings in
            WiltedAutomationSettings(
                refreshPolicy: settings.refreshPolicy, downloadPolicy: settings.downloadPolicy,
                processingPolicy: .manual, transcriptPolicy: settings.transcriptPolicy,
                removeAds: settings.removeAds, autoAddPreparedToLarder: settings.autoAddPreparedToLarder,
                downloadEverythingOnLarder: settings.downloadEverythingOnLarder,
                prepareEverythingDownloaded: false,
                initialEpisodeMetadataCount: settings.initialEpisodeMetadataCount,
                autoKeepNewEpisodes: settings.autoKeepNewEpisodes,
                keptLimitPerFeed: settings.keptLimitPerFeed
            )
        }
        XCTAssertEqual(model.automationSettings.processingPolicy, .manual)
        XCTAssertFalse(model.automationSettings.prepareEverythingDownloaded)
        XCTAssertEqual(board.policy(for: subscription.id).autoPrepare, .on)
        XCTAssertEqual(board.resolved(for: subscription.id).autoPrepare, true)

        XCTAssertTrue(board.autoPrepareIsBlockedByManualProcessing(for: subscription.id), "3. blocked: Manual, Prepare everything downloaded off, feed On")
        let blockedContent = WiltedMacShowSettingsView(model: board.model, board: board, subscription: subscription)
        XCTAssertEqual(WiltedAutomationCoordinator.preparationPlan(
            processingPolicy: model.automationSettings.processingPolicy, at: Date()
        ), .skip)
        let blockedText = try capture(blockedContent, "prepare-manual-blocked", width: 900, height: 1_600, lightOnly: true)
        XCTAssertTrue(blockedText.contains("Processing is set to Manual"), blockedText)
        XCTAssertTrue(blockedText.contains("will not prepare automatically"), blockedText)
        XCTAssertTrue(blockedText.contains("Prepare everything downloaded"), blockedText)

        // 4. Non-blocked: Processing is Manual, but prepareEverythingDownloaded is On
        model.updateAutomationSettings { settings in
            WiltedAutomationSettings(
                refreshPolicy: settings.refreshPolicy, downloadPolicy: settings.downloadPolicy,
                processingPolicy: .manual, transcriptPolicy: settings.transcriptPolicy,
                removeAds: settings.removeAds, autoAddPreparedToLarder: settings.autoAddPreparedToLarder,
                downloadEverythingOnLarder: settings.downloadEverythingOnLarder,
                prepareEverythingDownloaded: true,
                initialEpisodeMetadataCount: settings.initialEpisodeMetadataCount,
                autoKeepNewEpisodes: settings.autoKeepNewEpisodes,
                keptLimitPerFeed: settings.keptLimitPerFeed
            )
        }
        XCTAssertTrue(model.automationSettings.prepareEverythingDownloaded)
        XCTAssertEqual(board.resolved(for: subscription.id).autoPrepare, true)
        XCTAssertFalse(board.autoPrepareIsBlockedByManualProcessing(for: subscription.id), "4. unblocked: Manual, but Prepare everything downloaded is on")

        // 5. Non-blocked: Processing is Manual and prepareEverythingDownloaded is Off, but feed Auto prepare is Off
        model.updateAutomationSettings { settings in
            WiltedAutomationSettings(
                refreshPolicy: settings.refreshPolicy, downloadPolicy: settings.downloadPolicy,
                processingPolicy: .manual, transcriptPolicy: settings.transcriptPolicy,
                removeAds: settings.removeAds, autoAddPreparedToLarder: settings.autoAddPreparedToLarder,
                downloadEverythingOnLarder: settings.downloadEverythingOnLarder,
                prepareEverythingDownloaded: false,
                initialEpisodeMetadataCount: settings.initialEpisodeMetadataCount,
                autoKeepNewEpisodes: settings.autoKeepNewEpisodes,
                keptLimitPerFeed: settings.keptLimitPerFeed
            )
        }
        XCTAssertTrue(board.update(subscription.id, autoPrepare: .off))
        await board.settle()
        XCTAssertEqual(board.policy(for: subscription.id).autoPrepare, .off)
        XCTAssertEqual(board.resolved(for: subscription.id).autoPrepare, false)
        XCTAssertFalse(board.autoPrepareIsBlockedByManualProcessing(for: subscription.id), "5. unblocked: Manual and downloads not prepared, but feed Off")

        // 6. Non-blocked: Processing is Manual and prepareEverythingDownloaded is Off, feed Auto prepare is Use global (resolves to Off)
        XCTAssertTrue(board.update(subscription.id, autoPrepare: .useGlobal))
        await board.settle()
        XCTAssertEqual(board.policy(for: subscription.id).autoPrepare, .useGlobal)
        XCTAssertEqual(board.resolved(for: subscription.id).autoPrepare, false)
        XCTAssertFalse(board.autoPrepareIsBlockedByManualProcessing(for: subscription.id), "6. unblocked: Manual and downloads not prepared, feed Use global resolves to Off")
    }
}

private actor FeedPolicyReloadGate {
    private var hasEntered = false
    private var isReleased = false
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func pause() async {
        hasEntered = true
        arrivalWaiters.forEach { $0.resume() }
        arrivalWaiters = []
        guard !isReleased else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilEntered() async {
        if hasEntered { return }
        await withCheckedContinuation { arrivalWaiters.append($0) }
    }

    func release() {
        isReleased = true
        releaseWaiters.forEach { $0.resume() }
        releaseWaiters = []
    }
}

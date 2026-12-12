import Foundation
import SwiftUI
import UIKit
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

@MainActor
final class LibraryHeadlineCardsTests: XCTestCase {
    func testSharedListenNextControlRunsActionAndShowsProgressAndUndo() async throws {
        await HostedAccessibility.prepare()
        let story = try sampleStory()
        var listened = 0
        let listenControl = LibraryListenNextControl(
            storyID: story.id, request: nil, receivedBytes: nil, statusText: nil, message: nil,
            identifierPrefix: "test-headline",
            onListenNext: { listened += 1 }, onUndo: { _ in }, onRetry: { _ in })
        let listenHost = HostedView(listenControl)
        let listenID = "test-headline-listen-next-\(story.id)"
        XCTAssertEqual(listenHost.elements().filter { $0.identifier == listenID }.count, 1)
        XCTAssertTrue(try XCTUnwrap(listenHost.element(listenID)).activate())
        XCTAssertEqual(listened, 1)

        let requestID = "listen-request-1"
        let offer = try LibraryStoryAudioOffer(
            requestID: requestID, storyID: story.id, requesterDeviceID: "phone",
            voiceID: "voice-1", voiceRevision: "revision-1",
            audioRevision: RevisionID(rawValue: "story-audio-1"),
            contentHash: "sha256:\(String(repeating: "a", count: 64))",
            byteCount: 100, mediaType: "audio/mp4", durationSeconds: 45)
        let request = try LibraryListenNextRequestSnapshot(
            requestID: requestID, story: story, requesterDeviceID: "phone", ownerToken: "owner-a",
            operationGeneration: 1, anchorID: nil, createdAt: Date(timeIntervalSince1970: 1_700_000_001),
            status: .ready, audioOffer: offer, voiceID: "voice-1", voiceRevision: "revision-1")
        var undoneRequest: String?
        let progressControl = LibraryListenNextControl(
            storyID: story.id, request: request, receivedBytes: 42, statusText: "Up next", message: nil,
            identifierPrefix: "test-headline", onListenNext: { XCTFail("ready request duplicated Listen next") },
            onUndo: { undoneRequest = $0 }, onRetry: { _ in XCTFail("ready request offered Retry") })
        let progressHost = HostedView(progressControl)

        let status = try XCTUnwrap(progressHost.element("test-headline-listen-status-\(story.id)"))
        XCTAssertEqual(status.label, "Downloading audio")
        XCTAssertEqual(progressHost.element("test-headline-listen-progress-\(story.id)")?.value, "42%")
        XCTAssertNil(progressHost.element("test-headline-listen-next-\(story.id)"))
        XCTAssertTrue(try XCTUnwrap(progressHost.element("test-headline-listen-undo-\(story.id)")).activate())
        XCTAssertEqual(undoneRequest, requestID)

        let failedID = "listen-request-failed"
        let failedRequest = try LibraryListenNextRequestSnapshot(
            requestID: failedID, story: story, requesterDeviceID: "phone", ownerToken: "owner-a",
            operationGeneration: 1, anchorID: nil, createdAt: Date(timeIntervalSince1970: 1_700_000_002),
            status: .failed, failure: .narrationFailed)
        var retriedRequest: String?
        let retryControl = LibraryListenNextControl(
            storyID: story.id, request: failedRequest, receivedBytes: nil, statusText: "Could not prepare",
            message: "The article could not be narrated.", identifierPrefix: "test-headline",
            onListenNext: { XCTFail("failed request duplicated Listen next") },
            onUndo: { _ in XCTFail("failed request offered Undo") }, onRetry: { retriedRequest = $0 })
        let retryHost = HostedView(retryControl)
        XCTAssertNotNil(retryHost.element("test-headline-listen-status-\(story.id)"))
        XCTAssertTrue(try XCTUnwrap(retryHost.element("test-headline-listen-retry-\(story.id)")).activate())
        XCTAssertEqual(retriedRequest, failedID)
    }

    func testLarderRecentArchiveAndNotebookShowOneListenNextActionPerStory() async throws {
        await HostedAccessibility.prepare()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let recent = try sampleStory(id: "recent-story", firstSeenAt: now, lastSeenAt: now)
        let saved = try sampleStory(
            id: "saved-story", firstSeenAt: now.addingTimeInterval(-10 * 24 * 60 * 60),
            lastSeenAt: now.addingTimeInterval(-10 * 24 * 60 * 60),
            savedAt: now.addingTimeInterval(-9 * 24 * 60 * 60))
        let publisher = try LibraryHeadlinePublisher(
            id: "feed-1", name: "Example News", isMuted: false, revision: 0)
        let projection = try LibraryHeadlineProjection(
            revision: 1, updatedAt: now, recent: [recent], saved: [saved], publishers: [publisher])
        let fixture = try LibraryViewFixture()
        defer { fixture.tearDown() }
        let model = fixture.model
        model.headlinePhoneState.bindLocalOwner("owner-a", generation: 0, reviewHold: false)
        model.headlinePhoneState.replaceProjection(projection, owner: "owner-a", generation: 0)
        let host = HostedView(HeadlineDisclosureHost(state: model.headlinePhoneState, model: model))

        // The cards and the archive link wait behind the disclosure, which starts closed.
        XCTAssertNil(host.element("wilted-library-headline-metadata-\(recent.id)"), "the cards start hidden behind the disclosure")
        XCTAssertNil(host.element("wilted-library-headlines-recent"), "the archive link starts hidden")
        XCTAssertTrue(try XCTUnwrap(host.element("wilted-library-headlines-section")).activate(),
                      "the disclosure opens on its real activation")
        host.settle()

        let recentListenID = "wilted-library-headline-listen-next-\(recent.id)"
        XCTAssertEqual(host.elements().filter { $0.identifier == recentListenID }.count, 1)
        XCTAssertTrue(host.scrollToBottom(), "the hosted Larder should expose its scroll view")
        let archiveLinks = host.elements().filter { $0.label == "Recent headlines" }
        XCTAssertEqual(archiveLinks.count, 1, "the user-facing archive link should be visible once")
        guard let archiveLink = archiveLinks.first else { return }
        XCTAssertTrue(archiveLink.activate(), "the visible Recent headlines link should navigate")
        host.settle()

        XCTAssertNotNil(host.element(recentListenID))
        let savedListenID = "wilted-library-headline-listen-next-\(saved.id)"
        XCTAssertNil(host.element(savedListenID), "expired saved stories no longer have a second Saved destination")

        let notebook = HostedView(NavigationStack {
            LibraryNotebookView(model: model, player: fixture.makePlayer())
        })
        XCTAssertEqual(notebook.elements().filter { $0.identifier == savedListenID }.count, 1,
                       "an expired saved headline keeps one Listen next action in Notebook")
    }

    /// The real Larder keeps its headline cards behind one bottom row and preserves the story actions.
    /// Retains closed and expanded renders and exercises collapse in the hosted list.
    func testLarderHeadlineDisclosureKeepsCardsActionsAndArchiveAtTheBottom() async throws {
        await HostedAccessibility.prepare()
        let fixture = try LibraryViewFixture()
        defer { fixture.tearDown() }
        let model = fixture.model
        try await fixture.seed(["episode-1"])

        // Four synthetic stories, so the open row still shows only the newest three.
        let now = Date()
        let stories = try (1...4).map { index -> LibraryHeadlineStory in
            try sampleStory(
                id: "larder-story-\(index)",
                firstSeenAt: now.addingTimeInterval(TimeInterval(-index * 60)),
                lastSeenAt: now)
        }
        let generation = await model.transport.operationGeneration()
        model.headlinePhoneState.bindLocalOwner("fixture-owner", generation: generation, reviewHold: false)

        // Keep both renders inside the viewport. The interaction test below scrolls the longer list.
        let renderProjection = try sampleProjection(story: stories[0], revision: 1, updatedAt: now)
        model.headlinePhoneState.replaceProjection(renderProjection, owner: "fixture-owner", generation: generation)
        let renderHost = HostedView(
            NavigationStack { LibraryListView(model: model, onPlay: { _ in }) },
            size: CGSize(width: 390, height: 1200))
        let renderDisclosure = try XCTUnwrap(renderHost.element("wilted-library-headlines-section"))
        XCTAssertEqual(renderDisclosure.value, "Collapsed")
        XCTAssertTrue(renderHost.window.bounds.intersects(renderDisclosure.frame))
        XCTAssertNotNil(renderHost.element("wilted-library-title-episode-1"), "the episode is in the render")
        picture(renderHost, named: "iphone-larder-headlines-closed")

        XCTAssertTrue(try XCTUnwrap(renderHost.element("wilted-library-headlines-section")).activate())
        renderHost.settle()
        XCTAssertEqual(renderHost.element("wilted-library-headlines-section")?.value, "Expanded")
        let renderedStory = try XCTUnwrap(renderHost.element("wilted-library-headline-metadata-larder-story-1"))
        let renderedArchive = try XCTUnwrap(renderHost.element("wilted-library-headlines-recent"))
        XCTAssertTrue(renderHost.window.bounds.intersects(renderedStory.frame))
        XCTAssertTrue(renderHost.window.bounds.intersects(renderedArchive.frame))
        picture(renderHost, named: "iphone-larder-headlines-expanded")

        let interactionProjection = try sampleProjection(stories: stories, revision: 2, updatedAt: now)
        model.headlinePhoneState.replaceProjection(interactionProjection, owner: "fixture-owner", generation: generation)

        var played = 0
        var openedReadURL: URL?
        let host = HostedView(NavigationStack {
            LibraryListView(model: model, onPlay: { _ in played += 1 })
                .environment(\.openURL, OpenURLAction { url in
                    openedReadURL = url
                    return .handled
                })
        })

        let closedListHeight = try XCTUnwrap(largestScrollView(in: host.window)).contentSize.height
        XCTAssertTrue(host.scrollToBottom(), "the hosted Larder exposes its scroll view")
        let disclosureID = "wilted-library-headlines-section"
        let disclosure = try XCTUnwrap(host.element(disclosureID), "the Headlines row is at the Larder's bottom")
        XCTAssertTrue(disclosure.isButton, "the row is one real activation target")
        XCTAssertEqual(disclosure.label, "Headlines")
        XCTAssertEqual(disclosure.value, "Collapsed")
        XCTAssertGreaterThanOrEqual(disclosure.frame.height, 44, "the closed row keeps its touch target")
        XCTAssertNil(host.element("wilted-library-headline-metadata-larder-story-1"),
                     "the cards start hidden")
        XCTAssertNil(host.element("wilted-library-headlines-recent"), "the archive link starts hidden")
        let episodeTitle = try XCTUnwrap(host.element("wilted-library-title-episode-1"),
                                         "the episode title is an accessible leaf")
        XCTAssertLessThan(episodeTitle.frame.minY, disclosure.frame.minY,
                          "the Headlines row follows the ordinary episode pane")
        if let hint = host.element("wilted-library-swipe-hint") {
            XCTAssertLessThan(hint.frame.minY, disclosure.frame.minY, "the row follows the swipe hint")
        }
        let play = try XCTUnwrap(host.element("wilted-library-play-episode-1"))
        XCTAssertTrue(play.activate(), "the episode's Play still acts")
        XCTAssertEqual(played, 1)

        XCTAssertTrue(try XCTUnwrap(host.element(disclosureID)).activate(),
                      "the Headlines row opens on real activation")
        await Task.yield()
        host.settle(0.8)
        XCTAssertEqual(host.element(disclosureID)?.value, "Expanded")
        XCTAssertTrue(host.scrollToBottom(), "the open cards scroll into view")
        XCTAssertNotNil(host.element("wilted-library-headline-metadata-larder-story-3"),
                        "a story card exposes its metadata leaf")
        XCTAssertNil(host.element("wilted-library-headline-metadata-larder-story-4"),
                     "the fourth story stays outside the three-card limit")
        let read = try XCTUnwrap(host.element("wilted-library-headline-read-larder-story-3"),
                                 "Read stays an actionable link")
        XCTAssertTrue(read.traits.contains(.link), "Read keeps its Link behavior")
        XCTAssertTrue(read.activate(), "Read activates through the in-memory link handler")
        XCTAssertEqual(openedReadURL, try XCTUnwrap(stories.first { $0.id == "larder-story-3" }?.link))
        let save = try XCTUnwrap(host.element("wilted-library-headline-save-larder-story-3"))
        let mute = try XCTUnwrap(host.element("wilted-library-headline-mute-larder-story-3"))
        let listenNext = try XCTUnwrap(host.element("wilted-library-headline-listen-next-larder-story-3"))
        XCTAssertTrue(save.isButton)
        XCTAssertTrue(mute.isButton)
        XCTAssertTrue(listenNext.isButton)

        XCTAssertTrue(try XCTUnwrap(host.element("wilted-library-headlines-recent")).activate(),
                      "Recent headlines still navigates")
        await Task.yield()
        host.settle()
        XCTAssertNotNil(host.element("wilted-library-headline-metadata-larder-story-4"),
                        "the archive exposes the older recent story as an accessible card leaf")
        let navButtons = host.elements().filter(\.isButton)
        let back = try XCTUnwrap(navButtons.first {
            let label = ($0.label ?? "").lowercased()
            return label.contains("back") || label == "larder"
        }, "the archive exposes Back; buttons: \(navButtons.map { $0.label ?? "" })")
        XCTAssertTrue(back.isButton)
        let navController = try XCTUnwrap(
            findNavigationController(in: host.controller),
            "the hosted NavigationStack has a child navigation controller")
        XCTAssertNotNil(navController.popViewController(animated: false),
                        "the archive returns to the Larder")
        await Task.yield()
        host.settle()
        XCTAssertNil(host.element("wilted-library-headline-metadata-larder-story-4"),
                     "the archive-only story disappears after returning")
        XCTAssertEqual(host.element(disclosureID)?.value, "Expanded",
                       "navigation returns to the same expanded Larder row")

        await model.pullToRefresh()
        host.settle()
        XCTAssertEqual(host.element(disclosureID)?.value, "Expanded",
                       "refresh preserves the reader's open row")

        XCTAssertTrue(try XCTUnwrap(host.element(disclosureID)).activate(), "the row collapses again")
        await Task.yield()
        host.settle(0.8)
        XCTAssertEqual(host.element(disclosureID)?.value, "Collapsed")
        XCTAssertTrue(host.scrollToBottom(), "the collapsed Larder scrolls to its end")
        let collapsedListHeight = try XCTUnwrap(largestScrollView(in: host.window)).contentSize.height
        XCTAssertEqual(collapsedListHeight, closedListHeight, accuracy: 1,
                       "collapse restores the closed list's content height")
        if let cachedStory = host.element("wilted-library-headline-metadata-larder-story-3") {
            XCTAssertFalse(host.window.bounds.intersects(cachedStory.frame),
                           "a cached story leaf is outside the collapsed viewport")
        }
        if let cachedArchive = host.element("wilted-library-headlines-recent") {
            XCTAssertFalse(host.window.bounds.intersects(cachedArchive.frame),
                           "the cached archive link is outside the collapsed viewport")
        }
        XCTAssertFalse(host.elements().contains {
            $0.identifier == "wilted-library-headlines-status"
        }, "collapse leaves no empty status row")

        XCTAssertTrue(try XCTUnwrap(host.element(disclosureID)).activate(), "the row reopens")
        await Task.yield()
        host.settle(0.8)
        XCTAssertEqual(host.element(disclosureID)?.value, "Expanded")
        XCTAssertTrue(host.scrollToBottom())
        XCTAssertNotNil(host.element("wilted-library-headline-metadata-larder-story-3"),
                        "reopening restores its accessible card leaf")

        // The card actions still execute through the open row; fixture transports stay in-memory.
        XCTAssertTrue(try XCTUnwrap(host.element("wilted-library-headline-listen-next-larder-story-3")).activate(),
                      "Listen next still acts")
        try await fixture.eventually("Listen next is handled by the in-memory fixture") {
            !model.listenNextRequests.isEmpty || model.errorMessage != nil
        }
        XCTAssertTrue(try XCTUnwrap(host.element("wilted-library-headline-save-larder-story-3")).activate(),
                      "Save to Notebook still acts")
        try await fixture.eventually("Save enqueues its command") {
            model.headlinePhoneState.commands.contains { $0.storyID == "larder-story-3" }
        }
        // A new Larder starts closed at the largest standard Dynamic Type size.
        let largeTypeHost = HostedView(
            NavigationStack { LibraryListView(model: model, onPlay: { _ in }) },
            size: CGSize(width: 390, height: 1200),
            contentSizeCategory: .extraExtraExtraLarge)
        XCTAssertNil(largeTypeHost.element("wilted-library-headline-metadata-larder-story-1"))
        let largeDisclosure = try XCTUnwrap(largeTypeHost.element(disclosureID))
        XCTAssertEqual(largeDisclosure.value, "Collapsed")
        XCTAssertGreaterThanOrEqual(largeDisclosure.frame.height, 44)
        XCTAssertTrue(largeDisclosure.activate())
        await Task.yield()
        largeTypeHost.settle()
        XCTAssertEqual(largeTypeHost.element(disclosureID)?.value, "Expanded")
        XCTAssertNotNil(largeTypeHost.element("wilted-library-headline-metadata-larder-story-1"),
                        "the cards open with larger text")

        XCTAssertTrue(try XCTUnwrap(host.element("wilted-library-headline-mute-larder-story-3")).activate(),
                      "Mute source still acts")
        try await fixture.eventually("Mute enqueues its command") {
            model.headlinePhoneState.commands.contains { $0.publisherID == "feed-1" }
        }

    }

    /// An action failure names itself on the closed row through the warning glyph's accessible
    /// description, never by expanding the row on its own; the full message waits inside.
    func testClosedHeadlineRowNamesAnActionFailureWithoutExpandingItself() async throws {
        await HostedAccessibility.prepare()
        let currentNow = Date()
        let story = try sampleStory(id: "failing-story", firstSeenAt: currentNow, lastSeenAt: currentNow)
        let projection = try sampleProjection(story: story, updatedAt: currentNow)
        let fixture = try LibraryViewFixture()
        defer { fixture.tearDown() }
        let model = fixture.model
        let generation = await model.transport.operationGeneration()
        model.headlinePhoneState.bindLocalOwner("fixture-owner", generation: generation, reviewHold: false)
        model.headlinePhoneState.replaceProjection(projection, owner: "fixture-owner", generation: generation)
        model.headlinePhoneState.noteRefreshFailure(true)
        let host = HostedView(HeadlineDisclosureHost(state: model.headlinePhoneState, model: model))
        let rowID = "wilted-library-headlines-section"
        XCTAssertEqual(host.element(rowID)?.label, "Headlines, warning", "saved headlines are offline")
        XCTAssertEqual(host.element(rowID)?.value, "Collapsed")
        model.headlinePhoneState.noteRefreshFailure(false)
        host.settle()
        XCTAssertEqual(host.element(rowID)?.label, "Headlines", "the warning clears after a successful refresh")

        model.headlinePhoneState.actionNotice = "This action could not be saved on this phone."
        host.settle()
        let disclosure = try XCTUnwrap(host.element("wilted-library-headlines-section"))
        XCTAssertTrue(disclosure.isButton)
        XCTAssertEqual(disclosure.label, "Headlines, warning")
        XCTAssertEqual(disclosure.value, "Collapsed")
        XCTAssertNil(host.element("wilted-library-headline-metadata-failing-story"),
                     "a failure never expands the row on its own")
        XCTAssertTrue(disclosure.activate(), "the reader opens the row explicitly")
        await Task.yield()
        host.settle()
        XCTAssertEqual(host.element("wilted-library-headlines-section")?.value, "Expanded")
        XCTAssertTrue(host.elements().contains { $0.label == "This action could not be saved on this phone." },
                      "the full message waits inside the open row")
        XCTAssertNotNil(host.element("wilted-library-headline-metadata-failing-story"))
    }

    func testProjectionAndCommandsSurviveOfflineRelaunchWithoutChangingDecisionOutbox() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("wilted-headlines-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let story = try sampleStory()
        let projection = try sampleProjection(story: story)
        let headlineFile = directory.appendingPathComponent("headline-state.json")
        let legacyFile = directory.appendingPathComponent("pending-intents.json")
        let phone = LibraryHeadlinePhoneState(url: headlineFile)
        phone.bindLocalOwner("owner-a", generation: 7, reviewHold: false)
        phone.replaceProjection(projection, owner: "owner-a", generation: 7)
        let command = LibraryStoryCommandOutboxV1.Command(
            id: "save-1", ownerToken: "owner-a", createdAt: Date(timeIntervalSince1970: 100),
            action: .save(story: story, isSaved: true, basedOnRevision: story.savedRevision),
            delivery: .pending, detail: "Waiting to sync")
        XCTAssertTrue(phone.enqueue(command))

        let legacyIntent = try LibraryIntent.keep(
            entryID: ItemID(rawValue: "episode-1"), deviceID: "phone", id: "legacy-keep")
        let legacyOutbox = LibraryIntentOutbox(url: legacyFile)
        try legacyOutbox.save(.init(
            ownerToken: "owner-a",
            decisions: [LibraryIntentOutbox.Decision(
                intent: legacyIntent,
                baseline: EntryPlacement(removal: .none, isQueued: false, predecessor: nil),
                isSilent: false, retiresEpisode: true, supersededByRestore: false)]))

        let relaunched = LibraryHeadlinePhoneState(url: headlineFile)
        XCTAssertEqual(relaunched.projection, projection)
        XCTAssertEqual(relaunched.commands, [command])
        XCTAssertFalse(relaunched.isBoundToLocalOwner)
        guard case let .saved(legacySaved) = legacyOutbox.load() else { return XCTFail("legacy decisions were not retained") }
        XCTAssertEqual(legacySaved.intents.map(\.id), [legacyIntent.id])

        relaunched.bindLocalOwner("owner-b", generation: 8, reviewHold: false)
        XCTAssertTrue(relaunched.isBoundToLocalOwner)
        XCTAssertNil(relaunched.projection)
        XCTAssertTrue(relaunched.commands.isEmpty)
    }

    func testAccountReviewDoesNotExposeOrRewriteCachedProjection() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("wilted-headline-review-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("headline-state.json")
        let story = try sampleStory()
        let projection = try sampleProjection(story: story)
        let state = LibraryHeadlinePhoneState(url: file)
        state.bindLocalOwner("owner-a", generation: 1, reviewHold: false)
        state.replaceProjection(projection, owner: "owner-a", generation: 1)
        let before = try Data(contentsOf: file)

        let held = LibraryHeadlinePhoneState(url: file)
        held.bindLocalOwner("owner-a", generation: 2, reviewHold: true)

        XCTAssertFalse(held.isBoundToLocalOwner)
        XCTAssertEqual(held.projection, projection)
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    func testSaveAndMuteActionsAreOnDiskBeforeTheirSendTasksCanRun() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("wilted-headline-actions-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("headline-state.json")
        let owner = "owner-a"
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let transport = InMemoryLibraryTransport(deviceID: "phone", server: server, verifiedOwnerToken: owner)
        let model = LibraryAppModel(transport: transport, deviceID: "phone", headlineStateURL: file)
        let generation = await model.transport.operationGeneration()
        let currentTime = Date()
        let story = try sampleStory(firstSeenAt: currentTime, lastSeenAt: currentTime)
        let projection = try sampleProjection(story: story, updatedAt: currentTime)
        model.headlinePhoneState.bindLocalOwner(owner, generation: generation, reviewHold: false)
        model.headlinePhoneState.replaceProjection(projection, owner: owner, generation: generation)

        model.saveHeadline(story.id, isSaved: true)
        model.setHeadlinePublisherMuted(story.publisherID, isMuted: true)

        guard case let .saved(saved) = LibraryStoryCommandOutboxV1(url: file).load() else {
            return XCTFail("the new commands were not written to the phone")
        }
        XCTAssertEqual(saved.ownerToken, owner)
        XCTAssertEqual(saved.commands.count, 2)
        XCTAssertTrue(saved.commands.allSatisfy { $0.delivery == .pending })
        XCTAssertTrue(saved.commands.contains {
            if case let .save(value, desired, revision) = $0.action {
                return value.id == story.id && desired && revision == story.savedRevision
            }
            return false
        })
        XCTAssertTrue(saved.commands.contains {
            if case let .mute(publisherID, desired, revision) = $0.action {
                return publisherID == story.publisherID && desired && revision == 0
            }
            return false
        })
    }

    func testRecentProjectionDropsExpiredCardsButKeepsSavedStories() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let old = try sampleStory(
            id: "old-story", firstSeenAt: now.addingTimeInterval(-10 * 24 * 60 * 60),
            lastSeenAt: now.addingTimeInterval(-8 * 24 * 60 * 60), savedAt: now.addingTimeInterval(-9 * 24 * 60 * 60))
        let oldFeedItem = try sampleStory(
            id: "old-feed-item", firstSeenAt: now, lastSeenAt: now,
            publishedAt: now.addingTimeInterval(-24 * 60 * 60 - 1))
        let recent = try sampleStory(id: "recent-story", firstSeenAt: now, lastSeenAt: now)
        let projection = try sampleProjection(stories: [old, oldFeedItem, recent], revision: 2, updatedAt: now)
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let model = LibraryAppModel(
            transport: InMemoryLibraryTransport(deviceID: "phone", server: server, verifiedOwnerToken: "owner-a"),
            deviceID: "phone", now: { now })
        model.headlinePhoneState.bindLocalOwner("owner-a", generation: 0, reviewHold: false)
        model.headlinePhoneState.replaceProjection(projection, owner: "owner-a", generation: 0)

        XCTAssertEqual(model.recentHeadlineStories.map(\.id), ["recent-story"])
        XCTAssertEqual(Set(model.headlineStories.map(\.id)), ["old-story", "recent-story"])
    }

    func testStaleSaveOutcomeShowsConflictAndExplicitReapplyUsesCurrentRevision() async throws {
        let owner = "owner-a"
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let transport = InMemoryLibraryTransport(deviceID: "phone", server: server, verifiedOwnerToken: owner)
        let model = LibraryAppModel(transport: transport, deviceID: "phone")
        let generation = await model.transport.operationGeneration()
        let currentTime = Date()
        let story = try sampleStory(firstSeenAt: currentTime, lastSeenAt: currentTime)
        let latestStory = try sampleStory(
            id: story.id, firstSeenAt: currentTime, lastSeenAt: currentTime, savedRevision: 1)
        let latest = try sampleProjection(story: latestStory, revision: 2, updatedAt: currentTime)
        model.headlinePhoneState.bindLocalOwner(owner, generation: generation, reviewHold: false)
        model.headlinePhoneState.replaceProjection(latest, owner: owner, generation: generation)
        let command = LibraryStoryCommandOutboxV1.Command(
            id: "save-stale", ownerToken: owner, createdAt: Date(timeIntervalSince1970: 200),
            action: .save(story: story, isSaved: true, basedOnRevision: 0), delivery: .sent,
            detail: "Waiting for your Mac to confirm.")
        XCTAssertTrue(model.headlinePhoneState.enqueue(command))
        let intent = try LibraryIntent.setHeadlineSaved(
            story: story, isSaved: true, basedOnRevision: 0, deviceID: "phone",
            createdAt: command.createdAt, id: command.id)
        let stale = try IntentOutcome.rejected(for: intent, reason: IntentOutcome.reasonStaleRevision)

        await model.reconcileHeadlineProjection(
            outcomes: [stale], expectedOwner: owner, generation: generation, isCurrent: { true })

        XCTAssertEqual(model.headlinePhoneState.projection, latest)
        XCTAssertEqual(model.headlinePhoneState.commands.first?.delivery, .conflict)
        XCTAssertEqual(model.headlinePhoneState.commands.first?.detail,
                       "The Mac changed this headline. Review the current value, then reapply.")

        model.reapplyHeadlineCommand(command.id)
        let reapplied = try XCTUnwrap(model.headlinePhoneState.commands.first { $0.id != command.id })
        guard case let .save(reappliedStory, isSaved, revision) = reapplied.action else {
            return XCTFail("Reapply did not create a saved-state command")
        }
        XCTAssertEqual(reappliedStory.id, story.id)
        XCTAssertTrue(isSaved)
        XCTAssertEqual(revision, latestStory.savedRevision)
    }

    func testExpiredOfflineSaveRetainsItsCardAndReapplyUsesTheMacIdentityRevision() async throws {
        let owner = "owner-a"
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let transport = InMemoryLibraryTransport(deviceID: "phone", server: server, verifiedOwnerToken: owner)
        let model = LibraryAppModel(transport: transport, deviceID: "phone")
        let generation = await model.transport.operationGeneration()
        let now = Date()
        let story = try sampleStory(
            id: "expired-story", firstSeenAt: now.addingTimeInterval(-10 * 24 * 60 * 60),
            lastSeenAt: now.addingTimeInterval(-10 * 24 * 60 * 60))
        let identity = try LibraryHeadlineStoryIdentity(
            id: story.id, publisherID: story.publisherID, link: story.link, savedRevision: 1)
        let publisher = try LibraryHeadlinePublisher(
            id: story.publisherID, name: story.publisherName, isMuted: false, revision: 0)
        let latest = try LibraryHeadlineProjection(
            revision: 2, updatedAt: now, recent: [], saved: [], publishers: [publisher], expiredIdentities: [identity])
        model.headlinePhoneState.bindLocalOwner(owner, generation: generation, reviewHold: false)
        model.headlinePhoneState.replaceProjection(latest, owner: owner, generation: generation)
        let command = LibraryStoryCommandOutboxV1.Command(
            id: "save-expired", ownerToken: owner, createdAt: now,
            action: .save(story: story, isSaved: true, basedOnRevision: 0), delivery: .sent,
            detail: "Waiting for your Mac to confirm.")
        XCTAssertTrue(model.headlinePhoneState.enqueue(command))
        let intent = try LibraryIntent.setHeadlineSaved(
            story: story, isSaved: true, basedOnRevision: 0, deviceID: "phone",
            createdAt: now, id: command.id)
        let stale = try IntentOutcome.rejected(for: intent, reason: IntentOutcome.reasonStaleRevision)

        await model.reconcileHeadlineProjection(
            outcomes: [stale], expectedOwner: owner, generation: generation, isCurrent: { true })

        XCTAssertTrue(model.recentHeadlineStories.isEmpty)
        XCTAssertEqual(model.headlineCommandStories.map(\.id), [story.id])
        XCTAssertEqual(model.headlinePhoneState.commands.first?.delivery, .conflict)
        model.reapplyHeadlineCommand(command.id)
        let reapplied = try XCTUnwrap(model.headlinePhoneState.commands.first { $0.id != command.id })
        guard case let .save(snapshot, isSaved, revision) = reapplied.action else {
            return XCTFail("Reapply did not preserve the expired story snapshot")
        }
        XCTAssertEqual(snapshot.id, story.id)
        XCTAssertTrue(isSaved)
        XCTAssertEqual(revision, identity.savedRevision)
    }

    func testStaleMuteOutcomeShowsConflictAndExplicitReapplyUsesCurrentRevision() async throws {
        let owner = "owner-a"
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let transport = InMemoryLibraryTransport(deviceID: "phone", server: server, verifiedOwnerToken: owner)
        let model = LibraryAppModel(transport: transport, deviceID: "phone")
        let generation = await model.transport.operationGeneration()
        let story = try sampleStory()
        let publisher = try LibraryHeadlinePublisher(
            id: story.publisherID, name: story.publisherName, isMuted: false, revision: 1)
        let latest = try LibraryHeadlineProjection(
            revision: 2, updatedAt: Date(timeIntervalSince1970: 400), recent: [story], saved: [], publishers: [publisher])
        model.headlinePhoneState.bindLocalOwner(owner, generation: generation, reviewHold: false)
        model.headlinePhoneState.replaceProjection(latest, owner: owner, generation: generation)
        let command = LibraryStoryCommandOutboxV1.Command(
            id: "mute-stale", ownerToken: owner, createdAt: Date(timeIntervalSince1970: 401),
            action: .mute(publisherID: story.publisherID, isMuted: true, basedOnRevision: 0),
            delivery: .sent, detail: "Waiting for your Mac to confirm.")
        XCTAssertTrue(model.headlinePhoneState.enqueue(command))
        let intent = try LibraryIntent.setHeadlinePublisherMuted(
            publisherID: story.publisherID, isMuted: true, basedOnRevision: 0,
            deviceID: "phone", createdAt: command.createdAt, id: command.id)
        let stale = try IntentOutcome.rejected(for: intent, reason: IntentOutcome.reasonStaleRevision)

        await model.reconcileHeadlineProjection(
            outcomes: [stale], expectedOwner: owner, generation: generation, isCurrent: { true })

        XCTAssertEqual(model.headlinePhoneState.projection, latest)
        XCTAssertEqual(model.headlinePhoneState.commands.first?.delivery, .conflict)
        model.reapplyHeadlineCommand(command.id)
        let reapplied = try XCTUnwrap(model.headlinePhoneState.commands.first { $0.id != command.id })
        guard case let .mute(publisherID, isMuted, revision) = reapplied.action else {
            return XCTFail("Reapply did not create a publisher-mute command")
        }
        XCTAssertEqual(publisherID, story.publisherID)
        XCTAssertTrue(isMuted)
        XCTAssertEqual(revision, publisher.revision)
    }

    func testAppliedSaveSettlesOnlyAfterCanonicalProjectionConfirmsIt() async throws {
        let owner = "owner-a"
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let transport = InMemoryLibraryTransport(deviceID: "phone", server: server, verifiedOwnerToken: owner)
        let model = LibraryAppModel(transport: transport, deviceID: "phone")
        let generation = await model.transport.operationGeneration()
        let story = try sampleStory()
        let projection = try sampleProjection(story: story)
        model.headlinePhoneState.bindLocalOwner(owner, generation: generation, reviewHold: false)
        model.headlinePhoneState.replaceProjection(projection, owner: owner, generation: generation)
        let command = LibraryStoryCommandOutboxV1.Command(
            id: "save-applied", ownerToken: owner, createdAt: Date(timeIntervalSince1970: 300),
            action: .save(story: story, isSaved: true, basedOnRevision: 0), delivery: .sent,
            detail: "Waiting for your Mac to confirm.")
        XCTAssertTrue(model.headlinePhoneState.enqueue(command))
        let intent = try LibraryIntent.setHeadlineSaved(
            story: story, isSaved: true, basedOnRevision: 0, deviceID: "phone",
            createdAt: command.createdAt, id: command.id)
        let applied = try IntentOutcome.applied(for: intent)

        await model.reconcileHeadlineProjection(
            outcomes: [applied], expectedOwner: owner, generation: generation, isCurrent: { true })
        XCTAssertEqual(model.headlinePhoneState.commands.first?.delivery, .sent)

        let savedStory = try sampleStory(savedAt: Date(timeIntervalSince1970: 301))
        let canonical = try sampleProjection(story: savedStory, revision: 2)
        model.headlinePhoneState.replaceProjection(canonical, owner: owner, generation: generation)
        await model.reconcileHeadlineProjection(
            outcomes: [applied], expectedOwner: owner, generation: generation, isCurrent: { true })

        XCTAssertTrue(model.headlinePhoneState.commands.isEmpty)
        XCTAssertEqual(model.headlinePhoneState.projection, canonical)
    }

    private func sampleStory(
        id: String = "story-1",
        firstSeenAt: Date = Date(timeIntervalSince1970: 1_700_000_000),
        lastSeenAt: Date = Date(timeIntervalSince1970: 1_700_000_000),
        savedAt: Date? = nil,
        savedRevision: Int64? = nil,
        publishedAt: Date? = nil
    ) throws -> LibraryHeadlineStory {
        try LibraryHeadlineStory(
            id: id, title: "A readable headline", publisherID: "feed-1", publisherName: "Example News",
            link: URL(string: "https://example.com/story"), publishedAt: publishedAt ?? firstSeenAt,
            firstSeenAt: firstSeenAt, lastSeenAt: lastSeenAt, savedAt: savedAt,
            savedRevision: savedRevision ?? (savedAt == nil ? 0 : 1))
    }

    private func sampleProjection(
        story: LibraryHeadlineStory,
        revision: Int64 = 1,
        updatedAt: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) throws -> LibraryHeadlineProjection {
        try sampleProjection(stories: [story], revision: revision, updatedAt: updatedAt)
    }

    private func sampleProjection(
        stories: [LibraryHeadlineStory], revision: Int64, updatedAt: Date
    ) throws -> LibraryHeadlineProjection {
        try LibraryHeadlineProjection(
            revision: revision, updatedAt: updatedAt,
            recent: stories.filter { $0.lastSeenAt >= updatedAt.addingTimeInterval(-LibraryHeadlineProjection.recentRetention) },
            saved: stories.filter(\.isSaved),
            publishers: [try LibraryHeadlinePublisher(id: "feed-1", name: "Example News", isMuted: false, revision: 0)])
    }

    /// Compare the actual list height across collapse, including offscreen rows.
    private func largestScrollView(in window: UIWindow) -> UIScrollView? {
        var scrollViews: [UIScrollView] = []
        func visit(_ view: UIView) {
            if let scrollView = view as? UIScrollView { scrollViews.append(scrollView) }
            view.subviews.forEach(visit)
        }
        visit(window)
        return scrollViews.max { $0.contentSize.height < $1.contentSize.height }
    }

    private func findNavigationController(in controller: UIViewController) -> UINavigationController? {
        if let navigationController = controller as? UINavigationController { return navigationController }
        for child in controller.children {
            if let navigationController = findNavigationController(in: child) { return navigationController }
        }
        return nil
    }

    private func picture<Content: View>(_ hosted: HostedView<Content>, named name: String) {
        hosted.settle()
        hosted.window.layoutIfNeeded()
        let renderer = UIGraphicsImageRenderer(bounds: hosted.window.bounds)
        let image = renderer.image { context in hosted.window.layer.render(in: context.cgContext) }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// Hosts the headline section as the Larder does: the expansion state lives in the hosting view,
/// so tests exercise the same binding the production list owns.
private struct HeadlineDisclosureHost: View {
    @ObservedObject var state: LibraryHeadlinePhoneState
    @ObservedObject var model: LibraryAppModel
    @State private var isExpanded = false

    var body: some View {
        NavigationStack {
            List {
                LibraryStoryCardsSection(state: state, model: model, isExpanded: $isExpanded)
            }
        }
    }
}

import Foundation
import SwiftUI
import Vision
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

@MainActor
final class LibraryNotebookViewTests: XCTestCase {
    func testNewShowsTwentyFiveMoreAndResetsForANewList() {
        var page = LibraryNewEpisodePage()
        XCTAssertFalse(page.hasMore(0))
        XCTAssertFalse(page.hasMore(25))
        XCTAssertTrue(page.hasMore(26))
        page.showMore()
        XCTAssertFalse(page.hasMore(50))
        XCTAssertTrue(page.hasMore(51))
        XCTAssertEqual(LibraryNewEpisodePage().limit, 25)
    }

    func testQueueTabsKeepOnePlayerAndReachableTransportAtPhoneWidths() async throws {
        await HostedAccessibility.prepare()
        let fixture = try LibraryViewFixture(writableNotebook: true)
        defer { fixture.tearDown() }
        let player = fixture.makePlayer()
        fixture.model.attachPlayer(player)
        let mac = InMemoryLibraryTransport(deviceID: "mac", server: fixture.server, verifiedOwnerToken: "fixture-owner")
        try await mac.publishStats(LibraryStats(supportedIntentActions: ["decideNewEpisode"]))
        let entries = try ["The night ferry", "Rebuilding a lighthouse", "First light"].enumerated().map { offset, title in
            let entry = try LibraryEntry(id: fixture.id("new-\(offset)"), kind: .podcastEpisode,
                sourceID: fixture.id("show"), title: title, summary: "Field notes from the coast.",
                publishedAt: Date(timeIntervalSince1970: 1_800_000_000 - Double(offset)), durationSeconds: 1520)
            return PendingLibraryChange(localSeq: UInt64(120 + offset), change: .entry(entry), baseVersion: 0)
        }
        let push = try await mac.push(changes: entries)
        XCTAssertTrue(push.failures.isEmpty)
        try await fixture.seed(["one", "two", "three", "four", "five"])
        XCTAssertEqual(fixture.model.newEpisodeRows.count, 3)
        XCTAssertEqual(fixture.model.visibleRows.count, 5)
        let note = try LibraryNotebookEntry(id: fixture.id("note"), createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            sourceItemID: fixture.id("one"), sourceRevision: RevisionID(rawValue: "rev-1"),
            sourceTitle: "The night ferry", sourceURL: XCTUnwrap(URL(string: "https://example.test/ferry")),
            startSeconds: 90, endSeconds: 120, textExcerpt: "A bell across the water.",
            note: "Check the old chart.", capturedOn: .iphone)
        XCTAssertTrue(fixture.model.notebookPhoneState.store(note, serverVersion: 1))
        let settings = LibrarySettingsStore(defaults: fixture.defaults)
        await fixture.model.playCached(try XCTUnwrap(fixture.model.queued.first))
        let before = player.transportCount
        for (width, height, dark) in [(320, 568, true), (390, 844, false)] {
            for destination in [LibraryQueueTabs.Destination.larder, .new, .notebook] {
                var opened = false
                let tabs = LibraryQueueTabs(model: fixture.model, player: player, settings: settings,
                    destination: .constant(destination.rawValue), onExpand: { opened = true }, onSettings: {}, onAdd: {})
                    .tint(WiltedTheme.color(.wiltedLeaf, scheme: dark ? .dark : .light))
                let hosted = HostedView(tabs, size: CGSize(width: width, height: height), dark: dark)
                let bounds = hosted.window.bounds
                let content = switch destination {
                case .larder: ["Title two"]
                case .new: ["The night ferry", "Keep", "Skip"]
                case .notebook: ["The night ferry", "Check the old chart"]
                }
                try await retainPhoneMount(hosted, "tabs-\(destination.rawValue)-\(width)", labels: content)
                switch destination {
                case .larder:
                    XCTAssertNotNil(hosted.element("wilted-library-title-two"))
                    XCTAssertNil(hosted.element("wilted-library-title-one"))
                    let play = try XCTUnwrap(hosted.element("wilted-library-play-two"))
                    XCTAssertLessThanOrEqual(play.frame.maxY, bounds.height - hosted.controller.view.safeAreaInsets.bottom)
                    XCTAssertGreaterThanOrEqual(play.frame.height, 43.5)
                case .new:
                    for action in ["keep", "skip"] {
                        let button = hosted.element("wilted-library-new-episode-\(action)-new-0")
                        XCTAssertNotNil(button)
                        if let button { XCTAssertTrue(bounds.contains(button.frame)) }
                    }
                case .notebook:
                    XCTAssertNotNil(hosted.element("wilted-notebook-note-note"))
                }
                XCTAssertTrue(try XCTUnwrap(hosted.element("wilted-player-expand")).activate())
                XCTAssertTrue(opened)
                let elements = hosted.elements()
                for key in ["toggle", "back", "forward", "save-clip"] {
                    let targets = elements.filter { $0.identifier == "wilted-player-mini-\(key)" }
                    XCTAssertEqual(targets.count, 1, "\(destination) \(key)")
                    if let frame = targets.first?.frame {
                        XCTAssertTrue(bounds.insetBy(dx: -1, dy: -1).contains(frame), "\(key) \(frame) in \(bounds)")
                        XCTAssertGreaterThanOrEqual(frame.height, 43.5)
                    }
                }
                if destination == .notebook {
                    let inset: CGFloat = width == 320 ? 216 : 290
                    let editor = try XCTUnwrap(noteEditor(in: hosted.window))
                    XCTAssertTrue(editor.becomeFirstResponder())
                    hosted.controller.additionalSafeAreaInsets.bottom = inset
                    hosted.settle()
                    try await Task.sleep(for: .milliseconds(350))
                    try await retainPhoneMount(hosted, "tabs-note-keyboard-inset-\(width)", labels: ["Check the old chart"])
                    XCTAssertTrue(editor.isFirstResponder)
                    let frame = try XCTUnwrap(hosted.element("wilted-player-mini-toggle")).frame
                    XCTAssertLessThanOrEqual(frame.maxY, bounds.maxY - inset + 1)
                    let field = try XCTUnwrap(hosted.element("wilted-notebook-note-note")).frame
                    let top = try XCTUnwrap(hosted.element("wilted-player-mini-scrubber")).frame.minY
                    XCTAssertLessThanOrEqual(field.maxY, top)
                    XCTAssertGreaterThanOrEqual(field.minY, hosted.window.safeAreaInsets.top)
                    editor.resignFirstResponder()
                }
                XCTAssertEqual(player.transportCount, before)
                XCTAssertEqual(player.item?.entryID, fixture.id("one"))
            }
        }
    }

    // Restrict focus to the seeded note in this mount. No keyboard events or screen capture.
    private func noteEditor(in view: UIView) -> UIView? {
        if let text = view as? UITextView, text.text == "Check the old chart." { return text }
        if let text = view as? UITextField, text.text == "Check the old chart." { return text }
        for child in view.subviews {
            if let match = noteEditor(in: child) { return match }
        }
        return nil
    }

    func testSavedHeadlinesShareNotebookAndRemainOwnerScoped() async throws {
        await HostedAccessibility.prepare()
        let fixture = try LibraryViewFixture()
        defer { fixture.tearDown() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let link = try XCTUnwrap(URL(string: "https://news.example.test/story"))
        let saved = try LibraryHeadlineStory(
            id: "saved-story", title: "A saved headline", publisherID: "news",
            publisherName: "Example News", link: link, publishedAt: now, firstSeenAt: now,
            lastSeenAt: now, savedAt: now, savedRevision: 1)
        let publisher = try LibraryHeadlinePublisher(id: "news", name: "Example News", isMuted: false, revision: 0)
        let projection = try LibraryHeadlineProjection(
            revision: 1, updatedAt: now, recent: [], saved: [saved], publishers: [publisher])
        fixture.model.headlinePhoneState.bindLocalOwner("owner-a", generation: 0, reviewHold: false)
        fixture.model.headlinePhoneState.replaceProjection(projection, owner: "owner-a", generation: 0)
        fixture.model.notebookPhoneState.bind(
            ownerToken: "owner-a", deviceID: "phone", generation: 0, reviewHold: false)

        let host = HostedView(LibraryNotebookView(model: fixture.model, player: fixture.makePlayer()))
        XCTAssertEqual(fixture.model.notebookSavedHeadlineStories.map(\.id), [saved.id])
        XCTAssertNotNil(host.element("wilted-library-headline-read-\(saved.id)"))
        XCTAssertNotNil(host.element("wilted-library-headline-save-\(saved.id)"))
        XCTAssertNotNil(host.element("wilted-library-headline-listen-next-\(saved.id)"))
        XCTAssertEqual(fixture.model.notebookSavedHeadlineStories.first?.link, link)

        fixture.model.headlinePhoneState.bindLocalOwner("owner-b", generation: 1, reviewHold: false)
        XCTAssertTrue(fixture.model.notebookSavedHeadlineStories.isEmpty,
                      "saved headlines from the prior account never appear in Notebook")
        XCTAssertNil(fixture.model.headlinePhoneState.projection,
                     "a switch to another account clears the prior owner's cached projection")
        XCTAssertTrue(fixture.model.headlinePhoneState.commands.isEmpty,
                      "the prior owner's commands are canceled on account change")
    }

    func testPendingOfflineHeadlineSaveAppearsOnlyForItsBoundOwner() throws {
        let fixture = try LibraryViewFixture()
        defer { fixture.tearDown() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let story = try LibraryHeadlineStory(
            id: "pending-story", title: "Waiting to sync", publisherID: "news",
            publisherName: "Example News", link: URL(string: "https://news.example.test/pending"),
            publishedAt: now, firstSeenAt: now, lastSeenAt: now)
        let projection = try LibraryHeadlineProjection(
            revision: 1, updatedAt: now, recent: [story], saved: [], publishers: [])
        fixture.model.headlinePhoneState.bindLocalOwner("owner-a", generation: 0, reviewHold: false)
        fixture.model.headlinePhoneState.replaceProjection(projection, owner: "owner-a", generation: 0)
        let command = LibraryStoryCommandOutboxV1.Command(
            id: "pending-save", ownerToken: "owner-a", createdAt: now,
            action: .save(story: story, isSaved: true, basedOnRevision: story.savedRevision),
            delivery: .pending, detail: "Waiting to sync")
        XCTAssertTrue(fixture.model.headlinePhoneState.enqueue(command))

        let saved = try XCTUnwrap(fixture.model.notebookSavedHeadlineStories.first)
        XCTAssertEqual(saved.id, story.id)
        XCTAssertTrue(saved.isSaved)
        XCTAssertEqual(saved.link, story.link)

        let existingSaved = try LibraryHeadlineStory(
            id: "already-saved", title: "Already in Notebook", publisherID: "news",
            publisherName: "Example News", link: URL(string: "https://news.example.test/already-saved"),
            publishedAt: now, firstSeenAt: now, lastSeenAt: now, savedAt: now, savedRevision: 1)
        let overlappingProjection = try LibraryHeadlineProjection(
            revision: 2, updatedAt: now, recent: [existingSaved], saved: [existingSaved], publishers: [])
        fixture.model.headlinePhoneState.replaceProjection(
            overlappingProjection, owner: "owner-a", generation: 0)
        let duplicateSave = LibraryStoryCommandOutboxV1.Command(
            id: "duplicate-save", ownerToken: "owner-a", createdAt: now,
            action: .save(story: existingSaved, isSaved: true, basedOnRevision: existingSaved.savedRevision),
            delivery: .pending, detail: "Waiting to sync")
        XCTAssertTrue(fixture.model.headlinePhoneState.enqueue(duplicateSave))
        XCTAssertEqual(
            fixture.model.notebookSavedHeadlineStories.filter { $0.id == existingSaved.id }.count, 1,
            "recent, saved, and pending state for a story share one Notebook row")

        fixture.model.headlinePhoneState.bindLocalOwner("owner-b", generation: 1, reviewHold: false)
        XCTAssertTrue(fixture.model.notebookSavedHeadlineStories.isEmpty)
        XCTAssertTrue(fixture.model.headlinePhoneState.commands.isEmpty,
                      "an offline save is not retried under a different account")
    }

    func testOfflineHeadlinesShowAvailabilityInsteadOfAnEmptyNotebook() async throws {
        await HostedAccessibility.prepare()
        let fixture = try LibraryViewFixture()
        defer { fixture.tearDown() }
        fixture.model.headlinePhoneState.bindLocalOwner("owner-a", generation: 0, reviewHold: false)
        fixture.model.headlinePhoneState.noteRefreshFailure(true)

        let unavailableHost = HostedView(
            LibraryNotebookView(model: fixture.model, player: fixture.makePlayer()))
        let unavailableState = try XCTUnwrap(unavailableHost.element("wilted-notebook-empty"))
        XCTAssertEqual(unavailableState.label, "Saved stories are unavailable",
                       "offline unknown headlines must not be labelled as an empty Notebook")
        XCTAssertEqual(unavailableState.value, "Saved headlines are unavailable while offline.")

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let story = try LibraryHeadlineStory(
            id: "cached-story", title: "Saved while offline", publisherID: "news",
            publisherName: "Example News", link: URL(string: "https://news.example.test/cached"),
            publishedAt: now, firstSeenAt: now, lastSeenAt: now, savedAt: now, savedRevision: 1)
        let projection = try LibraryHeadlineProjection(
            revision: 1, updatedAt: now, recent: [], saved: [story], publishers: [])
        fixture.model.headlinePhoneState.replaceProjection(projection, owner: "owner-a", generation: 0)

        let cachedHost = HostedView(
            LibraryNotebookView(model: fixture.model, player: fixture.makePlayer()))
        XCTAssertNotNil(cachedHost.element("wilted-notebook-headline-availability"))
        XCTAssertNotNil(cachedHost.element("wilted-library-headline-read-cached-story"),
                        "cached saved stories remain available offline")
    }

    func testEmptyOfflineAndUnreadableStatesRemainAccessibleInLightAndDark() async throws {
        await HostedAccessibility.prepare()
        let fixture = try LibraryViewFixture()
        defer { fixture.tearDown() }

        fixture.model.notebookPhoneState.bind(ownerToken: nil, deviceID: "phone", generation: 0, reviewHold: false)
        fixture.model.notebookPhoneState.notice = "Saved on this phone · waiting to sync"
        for dark in [false, true] {
            let hosted = HostedView(
                LibraryNotebookView(model: fixture.model, player: fixture.makePlayer()), dark: dark)
            XCTAssertNotNil(hosted.element("wilted-notebook-empty"), "empty state remains visible, dark=\(dark)")
            let emptyState = try XCTUnwrap(hosted.element("wilted-notebook-empty"))
            XCTAssertEqual(emptyState.label, "Notebook is waiting to sync")
            XCTAssertEqual(emptyState.value, "Saved headlines appear after this library syncs.")
            XCTAssertNotNil(hosted.element("wilted-notebook-notice"), "offline status remains visible, dark=\(dark)")
        }

        let unreadableURL = fixture.scratch.appendingPathComponent("unreadable-notebook.json")
        try Data("not-json".utf8).write(to: unreadableURL)
        let failedModel = LibraryAppModel(
            transport: UnavailableLibraryTransport(reason: "Offline fixture"),
            store: InMemoryLibraryStore(), deviceID: "phone", mediaCache: fixture.cache,
            notebookOutboxURL: unreadableURL)
        XCTAssertTrue(failedModel.notebookPhoneState.readFailed)
        for dark in [false, true] {
            let hosted = HostedView(
                LibraryNotebookView(model: failedModel, player: fixture.makePlayer()), dark: dark)
            XCTAssertNotNil(hosted.element("wilted-notebook-empty"), "error does not hide retained empty state, dark=\(dark)")
            let emptyState = try XCTUnwrap(hosted.element("wilted-notebook-empty"))
            XCTAssertEqual(emptyState.label, "Notebook is waiting to sync")
            XCTAssertEqual(emptyState.value, "Saved headlines appear after this library syncs.")
            XCTAssertNotNil(hosted.element("wilted-notebook-notice"), "read error has a visible status, dark=\(dark)")
        }
    }
}

extension XCTestCase {
    /// Draw only this synthetic UIHostingController's view hierarchy, including native list cells.
    @MainActor func retainPhoneMount<Content: View>(
        _ hosted: HostedView<Content>, _ name: String, labels: [String] = []
    ) async throws {
        let bounds = hosted.window.bounds
        if hosted.window.windowScene == nil,
           let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) {
            hosted.window.windowScene = scene
            hosted.window.frame = bounds
            hosted.window.makeKeyAndVisible()
        }
        hosted.settle()
        try await Task.sleep(for: .milliseconds(150))
        hosted.window.layoutIfNeeded()
        XCTAssertEqual(hosted.window.bounds.size, bounds.size)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let image = UIGraphicsImageRenderer(bounds: bounds, format: format).image { _ in
            let drawn = hosted.window.drawHierarchy(in: bounds, afterScreenUpdates: true)
            XCTAssertTrue(drawn, "\(name) scene attached \(hosted.window.windowScene != nil)")
        }
        let attachment = XCTAttachment(data: try XCTUnwrap(image.pngData()), uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        guard !labels.isEmpty else { return }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.minimumTextHeight = 0.005
        try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([request])
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        for label in labels {
            XCTAssertTrue(lines.contains { $0.localizedCaseInsensitiveContains(label) }, "\(name) \(label): \(lines)")
        }
    }
}

import AppKit
import Foundation
import XCTest
import WiltedCloudKit
import WiltedDomain
import WiltedLibrary
import WiltedProducer
@testable import WiltedMac

extension WiltedMacModelTests {
    func testMacCapturePersistsExactRevisionCuesAndReplaysThatRevisionOutsideLarder() async throws {
        let directory = temporaryDirectory("notebook-mac-capture")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let feedURL = try XCTUnwrap(URL(string: "https://feeds.example.test/notebook.xml"))
        let enclosureURL = try XCTUnwrap(URL(string: "https://media.example.test/notebook.mp3"))
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let episodeID = try ItemID.derivePodcastEpisode(
            feedURL: feedURL, rssGUID: "notebook-episode", enclosureURL: enclosureURL
        )
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        let firstAudioURL = directory.appendingPathComponent("notebook-first.m4a")
        let secondAudioURL = directory.appendingPathComponent("notebook-second.m4a")
        let originalCueText = "Original first cue. Original second cue."
        // Ten seconds is past the clip (0-1 s) and long enough that neither revision ends mid-test.
        let playbackSamples = (0..<(44_100 * 10)).map {
            Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / 44_100))
        }

        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(feed: try PodcastFeed(
                    itemID: feedID, canonicalURL: feedURL, title: "Notebook feed",
                    createdAt: Timestamp(created)
                ))
                try await store.save(subscription: PodcastSubscription(
                    feedID: feedID, subscribedAt: Timestamp(created)
                ))
                try await store.save(episode: try PodcastEpisode(
                    itemID: episodeID, feedID: feedID, feedURL: feedURL, rssGUID: "notebook-episode",
                    title: "Notebook episode", publishedTime: Timestamp(created),
                    enclosureURL: enclosureURL, enclosureMediaType: "audio/mpeg", createdAt: Timestamp(created)
                ))
                let first = try AudioAssembler().assemble(
                    pcm: playbackSamples,
                    itemID: episodeID, destinationURL: firstAudioURL, createdAt: created
                )
                try await store.finalizePodcastDownload(
                    revision: first.revision, mediaURL: firstAudioURL,
                    download: try PodcastDownload(
                        episodeID: episodeID, status: .completed,
                        bytesReceived: first.revision.byteCount, expectedByteCount: first.revision.byteCount,
                        localURL: firstAudioURL, contentHash: first.revision.contentHash,
                        updatedAt: Timestamp(created)
                    )
                )
                try await store.savePreparationOutcome(PodcastPreparationOutcome(
                    episodeID: episodeID, revisionID: first.revision.revisionID,
                    policyDigest: "notebook-fixture-policy", pipelineFingerprint: "notebook-fixture-pipeline",
                    semanticVersion: "notebook-fixture-1", producedAt: Timestamp(created), eligibility: .current
                ))
                try await store.save(transcript: try Transcript(
                    itemID: episodeID, revisionID: first.revision.revisionID,
                    availability: .available, text: originalCueText, timing: .published,
                    cues: [try TranscriptCue(startSeconds: 0, endSeconds: 0.5, text: "Original first cue."),
                           try TranscriptCue(startSeconds: 0.5, endSeconds: 1, text: "Original second cue.")],
                    updatedAt: Timestamp(created)
                ))
                return store
            }, preferences: WiltedMacTestPreferences.ephemeral()
        )
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()

        model.installPlaybackBackendForTesting(WiltedMacScriptedBackend())
        addTeardownBlock { await model.close() }
        let episode = try XCTUnwrap(model.episodes.first { $0.id == episodeID.rawValue })
        model.playEpisode(episode)
        await model.waitForPlaybackOperationForTesting()
        model.scrub(to: 0.75)
        await model.waitForPlaybackOperationForTesting()
        XCTAssertNil(model.playbackError, "the source podcast must load before the Larder removal")
        XCTAssertEqual(model.playback?.itemID, episodeID, "the player must still identify the source episode")
        XCTAssertNotNil(model.playback?.revisionID, "the player must still identify the exact loaded revision")
        let playingRevision = try XCTUnwrap(model.playback?.revisionID)
        let store = try XCTUnwrap(model.store)
        await model.waitForPlaybackPresentationForTesting()
        model.selectedNavigation = .feeds
        let key = model.selectedNavigation.rawValue
        model.navigationState.scrollAnchors[key] = "feeds-inbox"
        await model.saveQueueClip()
        let entries = try await model.loadNotebookEntries()
        let saved = try XCTUnwrap(entries.first, "\(model.queueUI.captureMessage ?? "missing saved clip")")
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(model.readerSection, .transcript)
        XCTAssertEqual(model.navigationState.reader?.clipID, saved.id.rawValue)
        XCTAssertEqual(saved.sourceItemID, episodeID)
        XCTAssertEqual(saved.sourceRevision, playingRevision)
        XCTAssertEqual(saved.textExcerpt, originalCueText)
        let mount = WiltedMacHeadless.hosted(WiltedMacRootView(model: model), size: CGSize(width: 1280, height: 752))
        try await Task.sleep(for: .milliseconds(200))
        let image = try WiltedMacHeadless.snapshot(of: mount.view)
        let frame = XCTAttachment(data: try XCTUnwrap(image.representation(using: .png, properties: [:])),
                                  uniformTypeIdentifier: "public.png")
        frame.name = "reader-saved-clip-1280"
        frame.lifetime = .keepAlways
        add(frame)
        let painted = try WiltedMacHeadless.recognizedLines(in: image).map(\.text).joined(separator: " ")
        for label in ["Return to Feeds", "Saved clip", "Save note", "Original first cue"] {
            XCTAssertTrue(painted.localizedCaseInsensitiveContains(label), painted)
        }
        mount.window.contentView = nil
        func remount(width: CGFloat, name: String, toggle: Bool = false) async throws -> String {
            let reader = WiltedMacQueueReader(model: model, section: .transcript, close: { model.setReader(nil) })
            let host = WiltedMacHeadless.hosted(reader, size: CGSize(width: width, height: 740))
            defer { host.window.contentView = nil }
            try await Task.sleep(for: .milliseconds(100))
            if toggle {
                let visible = try WiltedMacHeadless.recognizedText(in: host.view).joined(separator: " ")
                XCTAssertTrue(visible.contains("Hide clip") && visible.contains("Your draft"), visible)
                reader.toggleClipVisibility()
                try await Task.sleep(for: .milliseconds(100))
                let hidden = try WiltedMacHeadless.recognizedText(in: host.view).joined(separator: " ")
                XCTAssertTrue(hidden.contains("Edit clip"), hidden)
                XCTAssertFalse(hidden.contains("Your draft") || hidden.contains("Reapply"), hidden)
                reader.toggleClipVisibility()
                try await Task.sleep(for: .milliseconds(100))
            }
            let bitmap = try WiltedMacHeadless.snapshot(of: host.view)
            let frame = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                      uniformTypeIdentifier: "public.png")
            frame.name = name
            frame.lifetime = .keepAlways
            add(frame)
            return try WiltedMacHeadless.recognizedLines(in: bitmap, readEnglish: true).map(\.text).joined(separator: " ")
        }
        let edited = try await model.saveNotebookNote(saved, note: "Harbor light")
        XCTAssertEqual(model.queueUI.readerClip, edited)
        let narrow = try await remount(width: 576, name: "reader-committed-576")
        XCTAssertTrue(narrow.contains("Harbor light"), narrow)
        let clipKey = edited.id.rawValue
        model.queueUI.noteDrafts[clipKey] = .init(base: edited, text: "Second light")
        let currentScope = await model.notebookLocalScope()
        let scope = try XCTUnwrap(currentScope)
        var remote = edited
        for (width, text) in [(1280, "Incoming note"), (576, "Latest note")] {
            let base = try XCTUnwrap(model.queueUI.readerClip)
            remote.note = text
            remote.updatedAt = remote.updatedAt.addingTimeInterval(1)
            try await store.saveNotebookEntry(remote, in: scope)
            do {
                _ = try await model.saveNotebookDraft(base)
                XCTFail("stale draft overwrote another edit")
            } catch let changed as WiltedChangedNote {
                XCTAssertEqual(changed.current, remote)
            }
            XCTAssertEqual(model.queueUI.readerClip, remote)
            XCTAssertEqual(model.queueUI.noteDrafts[clipKey]?.base, edited)
            let words = try await remount(width: CGFloat(width), name: "reader-conflict-\(width)", toggle: width == 576)
            for label in ["Newer note", text, "Your draft", "Second light", "Reapply"] {
                XCTAssertTrue(words.contains(label), words)
            }
            XCTAssertFalse(words.contains("Save note"), words)
        }
        let owner = model.queueUI.ownerGeneration
        model.publishReaderClip(edited, replacing: remote, owner: owner - 1)
        XCTAssertEqual(model.queueUI.readerClip, remote)
        model.publishReaderClip(edited, replacing: edited, owner: owner)
        XCTAssertEqual(model.queueUI.readerClip, remote)
        let reapplied = WiltedMacHeadless.hosted(
            WiltedMacQueueReader(model: model, section: .transcript, close: { model.setReader(nil) }),
            size: CGSize(width: 1280, height: 740))
        try await Task.sleep(for: .milliseconds(100))
        let comparison = try WiltedMacHeadless.recognizedText(in: reapplied.view).joined(separator: " ")
        XCTAssertTrue(comparison.contains("Reapply") && comparison.contains("Latest note"), comparison)
        _ = try await model.saveNotebookDraft(XCTUnwrap(model.queueUI.readerClip))
        await WiltedMacHeadless.eventually("reapplied latest note") {
            model.queueUI.readerClip?.note == "Second light" && model.queueUI.noteDrafts[clipKey] == nil
        }
        try await Task.sleep(for: .milliseconds(100))
        let afterSave = try WiltedMacHeadless.recognizedText(in: reapplied.view).joined(separator: " ")
        XCTAssertTrue(afterSave.contains("Save note") && afterSave.contains("Second light"), afterSave)
        XCTAssertFalse(afterSave.contains("Reapply") || afterSave.contains("Latest note"), afterSave)
        reapplied.window.contentView = nil
        let editedAgain = try XCTUnwrap(model.queueUI.readerClip)
        let committed = try await store.notebookEntry(id: edited.id, in: scope)
        XCTAssertEqual(committed, editedAgain)
        XCTAssertEqual(editedAgain.note, "Second light")
        model.publishReaderClip(remote, replacing: edited, owner: owner)
        XCTAssertEqual(model.queueUI.readerClip, editedAgain)
        let deletion = try await model.deleteNotebookEntry(editedAgain)
        let deleted = try XCTUnwrap(deletion)
        XCTAssertTrue(deleted.isDeleted)
        XCTAssertEqual(model.queueUI.readerClip, deleted)
        let gone = try await remount(width: 1280, name: "reader-deleted-1280")
        XCTAssertTrue(gone.contains("Undo"), gone)
        XCTAssertFalse(gone.contains("Save note") || gone.contains("Second light"), gone)
        let result = try await model.undoNotebookDelete(deleted)
        let restored = try XCTUnwrap(result)
        XCTAssertNotEqual(deleted.id, restored.id)
        XCTAssertEqual(model.navigationState.reader?.clipID, restored.id.rawValue)
        XCTAssertEqual(model.queueUI.readerClip, restored)
        model.publishReaderClip(remote, replacing: editedAgain, owner: owner)
        XCTAssertEqual(model.queueUI.readerClip, restored)
        XCTAssertEqual(model.navigationState.reader?.clipID, restored.id.rawValue)
        let back = try await remount(width: 576, name: "reader-restored-576")
        XCTAssertTrue(back.contains("Second light"), back)
        XCTAssertFalse(back.contains("Undo"), back)
        let changed = try await model.saveNotebookNote(XCTUnwrap(model.queueUI.readerClip), note: "Restored note")
        XCTAssertEqual(model.queueUI.readerClip, changed)
        model.setReader(nil)
        XCTAssertNil(model.queueUI.readerClip)
        XCTAssertNil(model.readerSection)
        XCTAssertEqual(model.selectedNavigation, .feeds)
        XCTAssertEqual(model.navigationState.scrollAnchors[key], "feeds-inbox")
        XCTAssertEqual(model.playback?.revisionID, playingRevision)
        _ = try await model.deleteNotebookEntry(changed)
        try await store.removePodcastQueueEpisode(episodeID)
        await model.refreshPodcastQueueState()
        XCTAssertFalse(model.podcastQueueIDs.contains(episodeID.rawValue), "the episode has left the durable Larder queue")
        XCTAssertEqual(model.playback?.itemID, episodeID)
        XCTAssertTrue(model.isPodcastPlayback)
        model.episodes.removeAll { $0.id == episodeID.rawValue }
        XCTAssertNil(model.currentEpisode, "capture must not depend on a Larder row")
        let captured = try await model.captureNotebookClip(now: created.addingTimeInterval(10))

        XCTAssertEqual(captured.sourceItemID, episodeID)
        XCTAssertEqual(captured.sourceRevision, playingRevision)
        XCTAssertEqual(captured.sourceTitle, "Notebook episode")
        XCTAssertEqual(captured.sourceName, "Notebook feed")
        XCTAssertEqual(captured.sourceURL, enclosureURL)
        XCTAssertEqual(captured.textExcerpt, originalCueText)
        XCTAssertEqual(captured.capturedOn, .mac)
        XCTAssertEqual(captured.startSeconds, 0)
        XCTAssertEqual(captured.endSeconds, 1)
        let notebookEntries = try await model.loadNotebookEntries()
        XCTAssertEqual(notebookEntries.map(\.id), [captured.id], "Notebook is local state outside the Larder queue")
        XCTAssertFalse(model.podcastQueueIDs.contains(captured.id.rawValue))

        let second = try AudioAssembler().assemble(
            pcm: (0..<(44_100 * 10)).map { Float(0.15 * sin(2 * Double.pi * 330 * Double($0) / 44_100)) },
            itemID: episodeID, destinationURL: secondAudioURL, createdAt: created.addingTimeInterval(100)
        )
        let replacementTranscript = try Transcript(
            itemID: episodeID, revisionID: second.revision.revisionID,
            availability: .available, text: "Replacement transcript.", timing: .published,
            cues: [try TranscriptCue(startSeconds: 0, endSeconds: 1, text: "Replacement transcript.")],
            updatedAt: Timestamp(created.addingTimeInterval(100))
        )
        try await store.saveReadyRevision(second.revision, mediaURL: secondAudioURL, transcript: replacementTranscript)
        let latestReady = try await store.readyRevision(for: episodeID)
        XCTAssertEqual(latestReady?.revision.revisionID, second.revision.revisionID)

        model.playNotebookClip(captured)
        await model.waitForPlaybackOperationForTesting()
        XCTAssertEqual(model.playback?.revisionID, captured.sourceRevision,
                       "Notebook replay must load the saved revision even after Ready advances")
        XCTAssertEqual(model.playbackError, nil)
        XCTAssertEqual(model.currentPodcastEpisodeID, episodeID.rawValue)
        XCTAssertNil(model.currentEpisode, "replay remains valid after the Larder row is gone")
        let newer = try await model.saveNotebookNote(captured, note: "Newer note")
        do {
            _ = try await model.saveNotebookNote(captured, note: "Draft")
            XCTFail("A stale draft must not replace the newer note")
        } catch let conflict as WiltedChangedNote {
            XCTAssertEqual(conflict.current, newer)
            let resolved = try await model.saveNotebookNote(conflict.current, note: "Draft")
            XCTAssertEqual(resolved.note, "Draft")
            let available = await model.clipAudioAvailable(resolved)
            XCTAssertTrue(available)
            let tombstone = try await model.deleteNotebookEntry(resolved)
            let removed = try XCTUnwrap(tombstone)
            let replay = await model.clipAudioAvailable(removed)
            XCTAssertFalse(replay)
            let reinstated = try await model.undoNotebookDelete(removed)
            XCTAssertNotEqual(removed.id, reinstated?.id)
            XCTAssertEqual(reinstated?.textExcerpt, captured.textExcerpt)

            model.libraryAccountStatus = nil
            let generation = model.queueUI.ownerGeneration
            model.navigationState.kept = [.init(episode)]
            model.libraryAccountStatus = .noAccount
            XCTAssertEqual(model.queueUI.ownerGeneration, generation, "first status preserves the restored task")
            XCTAssertFalse(model.navigationState.kept.isEmpty)
            let oldClip = try XCTUnwrap(reinstated)
            model.selectedNavigation = .notebook
            let notebook = WiltedMacHeadless.hosted(WiltedMacRootView(model: model), size: CGSize(width: 900, height: 780))
            defer { notebook.window.contentView = nil }
            try await Task.sleep(for: .milliseconds(200))
            model.setReader(.transcript)
            model.navigationState.reader?.clipID = oldClip.id.rawValue
            model.queueUI.readerClip = oldClip
            try await Task.sleep(for: .milliseconds(100))
            let edit = try await model.saveNotebookNote(oldClip, note: "Harbor return")
            model.setReader(nil)
            try await Task.sleep(for: .milliseconds(200))
            let returned = try WiltedMacHeadless.recognizedText(in: notebook.view).joined(separator: " ")
            XCTAssertTrue(returned.contains("Harbor return"), returned)
            model.queueUI.noteDrafts[oldClip.id.rawValue] = .init(base: edit, text: "Private draft")
            try await Task.sleep(for: .milliseconds(100))
            let before = try WiltedMacHeadless.recognizedText(in: notebook.view).joined(separator: " ")
            XCTAssertTrue(before.contains("Private draft"), before)
            let nextOwner = CloudKitAccountIdentity.token(for: "synthetic-reader-scope")
            try await store.save(libraryAccountBinding: LocalLibraryAccountBinding(state: .bound, ownerToken: nextOwner))
            model.libraryAccountStatus = .active
            try await Task.sleep(for: .milliseconds(200))
            let after = try WiltedMacHeadless.recognizedText(in: notebook.view).joined(separator: " ")
            XCTAssertFalse(after.contains("Private draft") || after.contains("Original first cue"), after)
            XCTAssertTrue(after.contains("Notebook is empty"), after)
            let entriesAfter = try await model.loadNotebookEntries()
            XCTAssertTrue(entriesAfter.isEmpty)
            XCTAssertTrue(model.queueUI.noteDrafts.isEmpty)
            for next in [WiltedMacLibraryAccountStatus.noAccount, .active, .noAccount, .reviewRequired(.switchAccounts),
                         .approvedAwaitingAccount, .active, .reviewRequired(.ownerMismatch), .active] {
                let before = model.queueUI.ownerGeneration
                model.setReader(.transcript)
                model.navigationState.reader?.clipID = captured.id.rawValue
                model.navigationState.kept = [.init(episode)]
                model.queueUI.noteDrafts[captured.id.rawValue] = .init(base: captured, text: "Private draft")
                model.queueUI.readerClip = captured
                model.queueUI.saving = [.init(episode)]
                model.libraryAccountStatus = next
                XCTAssertEqual(model.queueUI.ownerGeneration, before + 1)
                XCTAssertTrue(model.navigationState.kept.isEmpty)
                XCTAssertTrue(model.queueUI.saving.isEmpty)
                XCTAssertTrue(model.queueUI.noteDrafts.isEmpty)
                XCTAssertNil(model.navigationState.reader)
                XCTAssertNil(model.queueUI.readerClip)
                model.libraryAccountStatus = next
                XCTAssertEqual(model.queueUI.ownerGeneration, before + 1)
            }
        }
    }
}

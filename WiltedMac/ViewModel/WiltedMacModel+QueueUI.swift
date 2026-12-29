import Foundation
import Observation
import WiltedLibrary
import WiltedProducer

/// Transient UI operations. Durable order, playback and notebook entries stay
/// with their existing owners. Navigation persists only IDs and view choices.
@MainActor @Observable
final class WiltedMacQueueUI {
    var pickerPresented = false
    var beforeSettings: WiltedMacNavigation = .larder
    var saving: [WiltedMacNavigationState.Receipt] = []
    var attempts: [WiltedMacNavigationState.Receipt: Bool] = [:]
    var downloadBatch = Set<String>()
    var prepareBatch = Set<String>()
    var navigationSerial = 0
    var returnToFeeds = false
    var capturing = false
    struct Draft {
        let base: LibraryNotebookEntry
        var text: String
    }
    var readerClip: LibraryNotebookEntry?
    var expandedClip = true
    var noteDrafts: [String: Draft] = [:]
    var captureMessage: String?
    var readyStories = Set<String>()
    var storyGeneration = 0
    var ownerGeneration = 0
    @ObservationIgnored var notebookScope: NotebookLocalScope?

    func resetOwner() {
        ownerGeneration += 1
        downloadBatch.removeAll()
        prepareBatch.removeAll()
        saving.removeAll()
        attempts.removeAll()
        noteDrafts.removeAll()
        readerClip = nil
        expandedClip = true
        capturing = false
        returnToFeeds = false
        readyStories.removeAll()
        storyGeneration += 1
        captureMessage = nil
    }
}

extension WiltedMacModel {
    /// Observe the actual partition, including an unbound local notebook.
    /// A controller may hydrate or commit a different owner without changing status.
    @discardableResult
    func observeNotebookOwner(_ token: String?) -> NotebookLocalScope? {
        let next = try? NotebookLocalScope(ownerToken: token, deviceID: libraryDeviceID())
        let prior = queueUI.notebookScope
        queueUI.notebookScope = next
        if let prior, prior != next { invalidateQueueOwner() }
        return next
    }

    func accountScopeChanged(from old: WiltedMacLibraryAccountStatus?) {
        let new = libraryAccountStatus
        guard old != new, new?.allowsSync == true || old?.allowsSync == true ||
            new?.needsReview == true || old?.needsReview == true || new == .approvedAwaitingAccount else { return }
        // A normal shutdown leaves the durable binding in place. Restoring
        // that binding requires a confirmed owner, never just a status sequence.
        if let owner = queueUI.notebookScope?.ownerToken,
           (old == .active && new == nil) ||
            (old == .awaitingAccount && new == .active && libraryAccount?.approvedPublicationOwner == owner) {
            queueUI.resetOwner()
            return
        }
        invalidateQueueOwner()
    }

    private func invalidateQueueOwner() {
        queueUI.resetOwner()
        navigationState.kept = []
        setReader(nil)
    }

    var playerSubjectID: String? {
        if let story = currentListenNextStory { return story.storyID }
        return playback?.itemID?.rawValue ?? (isPodcastPlayback ? currentPodcastEpisodeID : selectedArticleID)
    }

    var readerSection: WiltedMacPlayerSection? {
        guard let record = navigationState.reader, record.itemID == playerSubjectID,
              record.destination == selectedNavigation.rawValue else { return nil }
        return WiltedMacPlayerSection(rawValue: record.section)
    }

    func setReader(_ section: WiltedMacPlayerSection?) {
        guard let section, let id = playerSubjectID else {
            if let reader = navigationState.reader, let anchor = reader.returnAnchor,
               reader.destination == selectedNavigation.rawValue {
                navigationState.scrollAnchors[reader.destination] = anchor
            }
            navigationState.reader = nil
            queueUI.readerClip = nil
            return
        }
        if readerSection != nil {
            navigationState.reader?.section = section.rawValue
        } else {
            queueUI.readerClip = nil
            navigationState.reader = .init(section: section.rawValue, itemID: id,
                destination: selectedNavigation.rawValue,
                returnAnchor: navigationState.scrollAnchors[selectedNavigation.rawValue])
        }
    }

    /// Navigation only. The review card retains the separate confirmation.
    func openLibrarySyncSettings() {
        if selectedNavigation != .settings { toggleSettingsTask() }
        settingsSection = .devices
    }

    func toggleSettingsTask() {
        if selectedNavigation == .settings {
            selectedNavigation = queueUI.beforeSettings.reconciled(knownPlaylistIDs: Set(playlists.playlists.map(\.id)))
        } else {
            selectedNavigation = .settings
        }
    }

    var offersQueueClip: Bool {
        isPodcastPlayback && currentEpisode?.isAudiobook == false && currentListenNextStory == nil
            && playback?.itemID != nil && playback?.revisionID != nil
    }

    func saveQueueClip() async {
        guard offersQueueClip, !queueUI.capturing else { return }
        queueUI.capturing = true
        queueUI.captureMessage = nil
        let origin = queueUI.navigationSerial
        let generation = queueUI.ownerGeneration
        defer { if generation == queueUI.ownerGeneration { queueUI.capturing = false } }
        do {
            let entry = try await captureNotebookClip()
            guard generation == queueUI.ownerGeneration, queueUI.navigationSerial == origin,
                  playerSubjectID == entry.sourceItemID.rawValue,
                  playback?.revisionID == entry.sourceRevision else { return }
            setReader(.transcript)
            queueUI.readerClip = entry
            navigationState.reader?.clipID = entry.id.rawValue
        } catch {
            guard generation == queueUI.ownerGeneration, origin == queueUI.navigationSerial else { return }
            queueUI.captureMessage = playbackPositionSeconds > 0
                ? "Couldn’t save this clip. Try again." : "Play a few seconds before saving a clip."
        }
    }

    /// Only local, prepared requests can precede a podcast. No request is
    /// started or selected by presentation, including the initial read.
    func restoreStoryIndicators() async {
        let version = queueUI.storyGeneration
        let snapshots = await listenNextSnapshots()
        guard version == queueUI.storyGeneration else { return }
        let device = libraryDeviceID()
        queueUI.readyStories = Set(snapshots.filter {
            $0.requesterDeviceID == device && $0.status == .ready
        }.map(\.requestID))
    }

    var queuePrecedence: String? {
        var parts = [String]()
        if !queueUI.readyStories.isEmpty, !isNowPlaying || playlistSessionIsCurrent ||
            currentListenNextStory != nil || (isPodcastPlayback && currentEpisode?.isAudiobook != true) {
            parts.append(queueUI.readyStories.count == 1 ? "Story plays next" : "\(queueUI.readyStories.count) stories play next")
        }
        if playlistSessionIsCurrent, let session = playlists.session {
            parts.append("Playlist \(session.index + 1) of \(session.entryIDs.count)")
            if let index = playlistNeighbourIndex(previous: false) {
                let id = session.entryIDs[index]
                let title = episodes.first { $0.id == id }?.title ?? articles.first { $0.id == id }?.title
                parts.append(title.map { "Next: \($0)" } ?? "Next item unavailable")
            } else { parts.append("Stops after this item") }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

import Foundation
import OSLog
import WiltedLibrary

private let showOffsetOutboxLog = Logger(subsystem: "com.zerodelta.wilted", category: "ShowStartOffsetOutbox")

/// The phone's versioned, owner-bound queue for Mac-authoritative offset edits.
struct LibraryShowStartOffsetOutbox: Sendable {
    static let version = 1

    struct Command: Codable, Equatable, Sendable {
        let intent: LibraryIntent
        var sentAt: Date?
        /// Durable reservation written before awaiting transport; cleared on relaunch for retry.
        var reservedAt: Date? = nil
        var conflict = false
        /// Keeps an applied offset effective until the stats projection catches up.
        var appliedRevision: Int64? = nil

        var feedID: String {
            guard case let .setShowStartOffset(feedID, _, _) = intent.action else { return "" }
            return feedID.rawValue
        }
        var seconds: Double? {
            guard case let .setShowStartOffset(_, seconds, _) = intent.action else { return nil }
            return seconds
        }
        var basedOnRevision: Int64? {
            guard case let .setShowStartOffset(_, _, revision) = intent.action else { return nil }
            return revision
        }
    }

    struct Saved: Codable, Equatable, Sendable {
        var ownerToken: String?
        var offsets: [String: LibraryShowStartOffset] = [:]
        var commands: [Command] = []
        /// Entries this build could not decode, written back unchanged so an unrelated save never deletes them.
        var rawOffsets: [String: LibraryRawJSON] = [:]

        private enum CodingKeys: String, CodingKey { case ownerToken, offsets, commands }
    }

    enum Loaded: Equatable, Sendable { case empty, saved(Saved), unreadable }

    let url: URL?
    private var setAsideURL: URL? { url.map { $0.deletingPathExtension().appendingPathExtension("unreadable.json") } }

    func load(fileManager: FileManager = .default) -> Loaded {
        guard let url else { return .empty }
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch {
            if !fileManager.fileExists(atPath: url.path) { return .empty }
            showOffsetOutboxLog.error("Saved show offsets are unreadable; keeping the file and disabling writes.")
            return .unreadable
        }
        guard let version = try? JSONDecoder().decode(VersionProbe.self, from: data).version else {
            return setAside(url, reason: "the file is damaged", fileManager: fileManager) ? .empty : .unreadable
        }
        guard version == Self.version,
              let file = try? JSONDecoder().decode(File.self, from: data),
              file.saved.offsets.allSatisfy({ $0.key == $0.value.feedID.rawValue }),
              file.saved.commands.allSatisfy({ !$0.intent.id.isEmpty && $0.feedID != "" }) else {
            return setAside(url, reason: "the version or entries are unsupported", fileManager: fileManager) ? .empty : .unreadable
        }
        return .saved(file.saved)
    }

    func save(_ saved: Saved, fileManager: FileManager = .default) throws {
        guard let url else { return }
        guard saved.offsets.allSatisfy({ $0.key == $0.value.feedID.rawValue }),
              saved.commands.allSatisfy({ !$0.intent.id.isEmpty && $0.feedID != "" }) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let data = try JSONEncoder().encode(File(version: Self.version, saved: saved))
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic, LibraryFileProtection.writingOption])
    }

    private func setAside(_ url: URL, reason: String, fileManager: FileManager) -> Bool {
        guard let aside = setAsideURL else { return false }
        do {
            try fileManager.moveItem(at: url, to: aside)
            showOffsetOutboxLog.error("Set aside show offsets because \(reason, privacy: .public).")
            return true
        } catch {
            showOffsetOutboxLog.error("Could not set aside show offsets (\(reason, privacy: .public)).")
            return false
        }
    }
}

private struct VersionProbe: Decodable { let version: Int }
private struct File: Codable { let version: Int; let saved: LibraryShowStartOffsetOutbox.Saved }

/// Shared rule for dropping an applied-edit pin when the Mac's stats go backwards.
enum LibraryShowSettingPin {
    /// Stats older than the revision the edit was based on cannot be projection lag:
    /// the Mac's revisions were reset, so its value wins and edits unblock.
    static func macReset(statsRevision: Int64, basedOnRevision: Int64?) -> Bool {
        guard let basedOnRevision else { return false }
        return statsRevision < basedOnRevision
    }

    /// Whether an applied-edit pin ends for one show after a stats read. The Mac caught up when its
    /// revision reached the applied one. It was reset when its revision is below the edit's base,
    /// or when it lists no entry for a show whose edit was based on a real revision (above zero).
    /// An absent entry for an edit based on revision 0 is still projection lag, so the pin stays.
    static func clears(
        appliedRevision: Int64, statsRevision: Int64?, basedOnRevision: Int64?,
        statsRead: Bool, macSupportsSetting: Bool
    ) -> Bool {
        guard let statsRevision else {
            guard statsRead, macSupportsSetting, let basedOnRevision else { return false }
            return basedOnRevision > 0
        }
        return statsRevision >= appliedRevision
            || macReset(statsRevision: statsRevision, basedOnRevision: basedOnRevision)
    }
}

extension LibraryShowStartOffsetOutbox.Saved {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        ownerToken = try values.decodeIfPresent(String.self, forKey: .ownerToken)
        let lossy = try values.decodeIfPresent(LibraryLossyKeyedMap<LibraryShowStartOffset>.self, forKey: .offsets)
        offsets = lossy?.values ?? [:]
        rawOffsets = lossy?.rawEntries ?? [:]
        commands = try values.decodeIfPresent([LibraryShowStartOffsetOutbox.Command].self, forKey: .commands) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeIfPresent(ownerToken, forKey: .ownerToken)
        try values.encode(LibraryLossyKeyedMap(values: offsets, rawEntries: rawOffsets), forKey: .offsets)
        try values.encode(commands, forKey: .commands)
    }
}

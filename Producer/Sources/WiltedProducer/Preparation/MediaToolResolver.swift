import Foundation

/// Finds the media tools (ffmpeg, ffprobe) the app shells out to, preferring
/// the copy bundled at `<App>.app/Contents/Helpers` over developer installs.
///
/// One search order serves every consumer (worker PATH, narration encoder,
/// Mac tool inventory): the bundled Helpers directory, then the inherited
/// PATH, then `WILTED_PIPELINE_TOOL_PATH` or the Homebrew directories. With
/// no Helpers directory the order is exactly what the app used before.
/// `WILTED_PIPELINE_TOOL_PATH` also switches the bundled copy off.
public struct MediaToolResolver {
    /// Developer installs searched after the inherited PATH when no override is set.
    public static let homebrewToolDirectories = ["/opt/homebrew/bin", "/usr/local/bin"]

    public let bundleURL: URL?
    public let environment: [String: String]
    private let fileManager: FileManager

    public init(bundleURL: URL?, environment: [String: String], fileManager: FileManager = .default) {
        self.bundleURL = bundleURL
        self.environment = environment
        self.fileManager = fileManager
    }

    /// The bundled `<App>.app/Contents/Helpers` directory, when it exists and
    /// no tool-path override is in force.
    public var bundledToolDirectory: URL? {
        guard environment["WILTED_PIPELINE_TOOL_PATH"] == nil, let bundleURL else { return nil }
        let helpers = bundleURL.appending(path: "Contents/Helpers", directoryHint: .isDirectory)
        var isDirectory = ObjCBool(false)
        guard fileManager.fileExists(atPath: helpers.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return nil }
        return helpers
    }

    /// Directories searched after the inherited PATH: the override's entries
    /// when set, otherwise the Homebrew directories.
    public var trailingToolDirectories: [String] {
        environment["WILTED_PIPELINE_TOOL_PATH"]
            .map { $0.split(separator: ":", omittingEmptySubsequences: true).map(String.init) }
            ?? Self.homebrewToolDirectories
    }

    /// The ordered, de-duplicated directories to search or to put on a PATH.
    /// Empty entries, which POSIX reads as the current directory, are dropped.
    public func toolDirectories(inheritedPATH: String?) -> [String] {
        Self.order(preferred: bundledToolDirectory.map { [$0.path] } ?? [],
                   inherited: inheritedPATH, trailing: trailingToolDirectories)
    }

    /// `preferred`, then `inherited`, then `trailing`. Preferred and trailing
    /// directories appear once; the inherited PATH keeps its own order and any
    /// repeats, minus entries already placed first by `preferred`, so a caller's
    /// PATH is never rewritten beyond the additions.
    public static func order(preferred: [String], inherited: String?, trailing: [String]) -> [String] {
        var paths = preferred.reduce(into: [String]()) { paths, path in
            if !path.isEmpty && !paths.contains(path) { paths.append(path) }
        }
        let placedFirst = Set(paths)
        paths += (inherited ?? "").split(separator: ":", omittingEmptySubsequences: true)
            .map(String.init).filter { !placedFirst.contains($0) }
        for path in trailing where !path.isEmpty && !paths.contains(path) { paths.append(path) }
        return paths
    }

    /// The first executable named tool in `toolDirectories`, using this process's PATH.
    public func resolve(tool name: String) -> URL? {
        for directory in toolDirectories(inheritedPATH: environment["PATH"]) {
            let candidate = URL(fileURLWithPath: directory, isDirectory: true).appending(path: name)
            if fileManager.isExecutableFile(atPath: candidate.path) { return candidate }
        }
        return nil
    }
}

import Darwin
import Foundation

/// Proves that a previous normal launch of this exact installed build opened
/// this exact library successfully. It contains filesystem identities and
/// version stamps only, never account or media data.
struct WiltedBackgroundReadiness: Codable, Equatable, Sendable {
    struct FileIdentity: Codable, Equatable, Sendable {
        let path: String
        let device: UInt64
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int64
        let modifiedNanoseconds: Int64
        let createdSeconds: Int64
        let createdNanoseconds: Int64

        init(url: URL) throws {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw CocoaError(.fileNoSuchFile) }
            path = url.standardizedFileURL.path
            device = UInt64(truncatingIfNeeded: info.st_dev)
            inode = UInt64(info.st_ino)
            size = Int64(info.st_size)
            modifiedSeconds = Int64(info.st_mtimespec.tv_sec)
            modifiedNanoseconds = Int64(info.st_mtimespec.tv_nsec)
            createdSeconds = Int64(info.st_birthtimespec.tv_sec)
            createdNanoseconds = Int64(info.st_birthtimespec.tv_nsec)
        }
    }

    struct LibraryIdentity: Codable, Equatable, Sendable {
        let path: String
        let device: UInt64
        let inode: UInt64
        let createdSeconds: Int64
        let createdNanoseconds: Int64

        init(url: URL) throws {
            var info = stat()
            guard lstat(url.path, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFREG else {
                throw WiltedBackgroundOwnerError.libraryUnavailable
            }
            path = url.standardizedFileURL.path
            device = UInt64(truncatingIfNeeded: info.st_dev)
            inode = UInt64(info.st_ino)
            createdSeconds = Int64(info.st_birthtimespec.tv_sec)
            createdNanoseconds = Int64(info.st_birthtimespec.tv_nsec)
        }
    }

    let bundle: FileIdentity
    let executable: FileIdentity
    let infoPlist: FileIdentity
    let library: LibraryIdentity
    let shortVersion: String
    let buildVersion: String
    let sourceCommit: String

    init(bundle: Bundle, libraryURL: URL) throws {
        guard let executableURL = bundle.executableURL,
              let shortVersion = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              !shortVersion.isEmpty,
              let buildVersion = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              !buildVersion.isEmpty else {
            throw WiltedBackgroundOwnerError.readinessUnavailable
        }
        // Unstamped Debug builds still have exact bundle, executable, plist
        // and library identities; Development and Release carry the source SHA.
        let sourceCommit = (bundle.object(forInfoDictionaryKey: "WiltedSourceCommit") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let infoURL = bundle.bundleURL.appendingPathComponent("Contents/Info.plist")
        let libraryValues = try libraryURL.resourceValues(forKeys: [.isRegularFileKey])
        guard libraryValues.isRegularFile == true else { throw WiltedBackgroundOwnerError.libraryUnavailable }
        self.bundle = try FileIdentity(url: bundle.bundleURL)
        executable = try FileIdentity(url: executableURL)
        infoPlist = try FileIdentity(url: infoURL)
        library = try LibraryIdentity(url: libraryURL)
        self.shortVersion = shortVersion
        self.buildVersion = buildVersion
        self.sourceCommit = sourceCommit
    }

    func matches(bundle: Bundle, libraryURL: URL) -> Bool {
        guard let current = try? Self(bundle: bundle, libraryURL: libraryURL) else { return false }
        return current == self
    }

    static let fileName = "background-readiness.json"

    static func revoke(in directory: URL) throws {
        let file = directory.appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
        }
    }

    static func writeSuccessfulStartup(
        in directory: URL,
        bundle: Bundle = .main,
        libraryURL: URL
    ) throws {
        let readiness = try Self(bundle: bundle, libraryURL: libraryURL)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(readiness)
        guard data.count <= 16_384 else { throw WiltedBackgroundOwnerError.readinessUnavailable }
        try WiltedBackgroundFile.write(data, to: directory.appendingPathComponent(fileName))
    }

    static func isCurrent(
        in directory: URL,
        bundle: Bundle = .main,
        libraryURL: URL
    ) -> Bool {
        let file = directory.appendingPathComponent(fileName)
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              let size = values.fileSize, size > 0, size <= 16_384,
              let data = try? Data(contentsOf: file),
              let readiness = try? JSONDecoder().decode(Self.self, from: data) else { return false }
        return readiness.matches(bundle: bundle, libraryURL: libraryURL)
    }
}

/// Fixed helper diagnostics for operators and the foreground waiting surface.
/// Raw errors are intentionally excluded from this file.
enum WiltedBackgroundWarning: String, Codable, Sendable {
    case readinessMissing
    case readinessMismatch
    case serviceNotEnabled
    case ownerBusy
    case workerStillRunning
    case stateUnavailable
    case interruptedRun
    case historyUnavailable

    static func write(_ warning: Self, in directory: URL) {
        let url = directory.appendingPathComponent("background-warning.txt")
        let data = Data((warning.rawValue + "\n").utf8)
        guard (try? Data(contentsOf: url)) != data else { return }
        try? WiltedBackgroundFile.write(data, to: url)
    }

    static func clear(in directory: URL) {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("background-warning.txt"))
    }
}

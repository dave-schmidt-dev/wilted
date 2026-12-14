import Darwin
import Foundation

/// Privacy-safe proof that this exact executable currently hosts the clock.
/// The receipt contains process and file identities plus schedule times only.
struct WiltedBackgroundClockStatus: Codable, Equatable, Sendable {
    struct ProcessIdentity: Codable, Equatable, Sendable {
        let processID: Int32
        let startSeconds: UInt64
        let startMicroseconds: UInt64

        init(processID: Int32) throws {
            guard processID > 1 else { throw WiltedBackgroundOwnerError.readinessUnavailable }
            var info = proc_bsdinfo()
            let expected = Int32(MemoryLayout.size(ofValue: info))
            guard proc_pidinfo(processID, PROC_PIDTBSDINFO, 0, &info, expected) == expected else {
                throw WiltedBackgroundOwnerError.readinessUnavailable
            }
            self.processID = processID
            startSeconds = UInt64(info.pbi_start_tvsec)
            startMicroseconds = UInt64(info.pbi_start_tvusec)
        }

        func isLive() -> Bool {
            guard processID > 1 else { return false }
            var info = proc_bsdinfo()
            let expected = Int32(MemoryLayout.size(ofValue: info))
            guard proc_pidinfo(processID, PROC_PIDTBSDINFO, 0, &info, expected) == expected else { return false }
            return UInt64(info.pbi_start_tvsec) == startSeconds
                && UInt64(info.pbi_start_tvusec) == startMicroseconds
        }
    }

    static let fileName = "background-clock-status.json"

    let process: ProcessIdentity
    let executable: WiltedBackgroundReadiness.FileIdentity
    let startedAt: Date
    let nextDeadline: Date?
    let nextEvent: String?
    let revision: UInt64

    init(
        process: ProcessIdentity,
        executable: WiltedBackgroundReadiness.FileIdentity,
        startedAt: Date,
        nextDeadline: Date?,
        nextEvent: String?,
        revision: UInt64
    ) {
        self.process = process
        self.executable = executable
        self.startedAt = startedAt
        self.nextDeadline = nextDeadline
        self.nextEvent = nextEvent
        self.revision = revision
    }

    static func write(
        process: ProcessIdentity,
        executable: WiltedBackgroundReadiness.FileIdentity,
        startedAt: Date,
        nextDeadline: Date?,
        nextEvent: String?,
        revision: UInt64,
        in directory: URL,
        bundle: Bundle = .main
    ) throws {
        guard let executableURL = bundle.executableURL,
              let current = try? WiltedBackgroundReadiness.FileIdentity(url: executableURL),
              current == executable, process.isLive() else {
            throw WiltedBackgroundOwnerError.readinessUnavailable
        }
        let receipt = Self(
            process: process,
            executable: executable,
            startedAt: startedAt,
            nextDeadline: nextDeadline,
            nextEvent: nextEvent,
            revision: revision
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(receipt)
        guard data.count <= 8_192 else { throw WiltedBackgroundOwnerError.readinessUnavailable }
        try WiltedBackgroundFile.write(data, to: directory.appendingPathComponent(fileName))
    }

    static func current(
        in directory: URL,
        bundle: Bundle = .main
    ) -> Self? {
        let file = directory.appendingPathComponent(fileName)
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size > 0, size <= 8_192,
              let data = try? Data(contentsOf: file),
              let receipt = try? JSONDecoder().decode(Self.self, from: data),
              receipt.process.isLive(),
              let executableURL = bundle.executableURL,
              let executable = try? WiltedBackgroundReadiness.FileIdentity(url: executableURL),
              receipt.executable == executable else { return nil }
        return receipt
    }

    static func isCurrent(in directory: URL, bundle: Bundle = .main) -> Bool {
        current(in: directory, bundle: bundle) != nil
    }

    static func clearIfOwned(
        by process: ProcessIdentity,
        executable: WiltedBackgroundReadiness.FileIdentity,
        in directory: URL
    ) {
        let file = directory.appendingPathComponent(fileName)
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= 8_192,
              let data = try? Data(contentsOf: file),
              let current = try? JSONDecoder().decode(Self.self, from: data),
              current.process == process, current.executable == executable else { return }
        try? FileManager.default.removeItem(at: file)
    }
}

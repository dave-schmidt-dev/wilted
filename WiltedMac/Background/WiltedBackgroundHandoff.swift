import Foundation

/// Durable, exact-id requests exchanged between the GUI and the helper.
enum WiltedBackgroundHandoff {
    struct Status: Codable, Sendable {
        let runID: UUID
        let title: String
        let status: String
        let cancellable: Bool
        let ownership: String
    }

    static let statusFileName = "background-status.json"

    static func foregroundIsWaiting(in directory: URL) -> Bool {
        do {
            guard let probe = try WiltedBackgroundOwner.tryForegroundIntent(in: directory, shared: false) else {
                return true
            }
            probe.release()
            return false
        } catch {
            // An unreadable lock is not permission to let another job start.
            return true
        }
    }

    static func waitingStatus(in directory: URL) -> Status? {
        guard foregroundIsWaiting(in: directory) else { return nil }
        let url = directory.appendingPathComponent(statusFileName)
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= 4_096,
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Status.self, from: data)
    }

    static func publish(_ status: Status, in directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(status)
        guard data.count <= 4_096 else { throw WiltedBackgroundOwnerError.workerStateUncertain }
        try WiltedBackgroundFile.write(data, to: directory.appendingPathComponent(statusFileName))
    }

    static func clearStatus(in directory: URL, ifMatching runID: UUID? = nil) {
        let url = directory.appendingPathComponent(statusFileName)
        guard let data = try? Data(contentsOf: url),
              let status = try? JSONDecoder().decode(Status.self, from: data),
              runID == nil || status.runID == runID else { return }
        try? FileManager.default.removeItem(at: url)
    }

    static func currentWaitingStatus(in directory: URL) -> String? {
        let url = directory.appendingPathComponent(statusFileName)
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= 4_096,
              let data = try? Data(contentsOf: url),
              let status = try? JSONDecoder().decode(Status.self, from: data) else { return nil }
        let label = status.title.isEmpty ? "the current task" : status.title
        return "\(status.ownership): \(label). \(status.status)"
    }

    @discardableResult
    static func requestStop(runID: UUID, in directory: URL) throws -> Bool {
        let statusURL = directory.appendingPathComponent(statusFileName)
        let runURL = directory.appendingPathComponent(WiltedBackgroundOwner.activeRunName)
        guard let statusData = try? Data(contentsOf: statusURL),
              let status = try? JSONDecoder().decode(Status.self, from: statusData),
              status.runID == runID, status.cancellable,
              let runData = try? Data(contentsOf: runURL),
              let run = try? JSONDecoder().decode(WiltedBackgroundRun.self, from: runData),
              run.event.id == runID, run.event.outcome == .running else { return false }
        let url = stopURL(runID: runID, directory: directory)
        try WiltedBackgroundFile.write(Data(runID.uuidString.utf8), to: url)
        return true
    }

    static func stopRequested(runID: UUID, in directory: URL) -> Bool {
        let url = stopURL(runID: runID, directory: directory)
        guard let data = try? Data(contentsOf: url),
              data.count <= 64,
              String(data: data, encoding: .utf8) == runID.uuidString else { return false }
        return true
    }

    static func clearStopRequest(runID: UUID, in directory: URL) {
        try? FileManager.default.removeItem(at: stopURL(runID: runID, directory: directory))
    }

    private static func stopURL(runID: UUID, directory: URL) -> URL {
        directory.appendingPathComponent("background-stop-\(runID.uuidString).request")
    }
}

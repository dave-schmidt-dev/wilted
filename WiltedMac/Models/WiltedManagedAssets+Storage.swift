import Darwin
import Foundation

extension WiltedManagedAssets {
    // MARK: - Secure ownership and publication

    nonisolated static func ensureManagedParent(paths: WiltedManagedAssetPaths) throws {
        guard pathHasNoSymlinkComponents(paths.applicationSupport) else {
            throw WiltedManagedAssetError.unsafePath
        }
        if lstatType(paths.applicationSupport) == 0 {
            try FileManager.default.createDirectory(
                at: paths.applicationSupport,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        guard lstatType(paths.applicationSupport) == S_IFDIR,
              pathHasNoSymlinkComponents(paths.applicationSupport) else {
            throw WiltedManagedAssetError.unsafePath
        }
        let wilted = paths.applicationSupport.appending(path: "Wilted", directoryHint: .isDirectory)
        let models = wilted.appending(path: "Models", directoryHint: .isDirectory)
        let modelParent = models.appending(path: parakeetDirectoryName, directoryHint: .isDirectory)
        for directory in [wilted, models, modelParent] {
            if FileManager.default.fileExists(atPath: directory.path) {
                guard lstatType(directory) == S_IFDIR else { throw WiltedManagedAssetError.unsafePath }
            } else {
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700]
                )
            }
        }
        guard pathHasNoSymlinkComponents(modelParent) else { throw WiltedManagedAssetError.unsafePath }
    }

    nonisolated static func prepareStagingDirectory(
        _ staging: URL, destination: URL, artifacts: [WiltedManagedAssetArtifact]
    ) throws -> Bool {
        if lstatType(staging) != 0 {
            guard lstatType(staging) == S_IFDIR else { throw WiltedManagedAssetError.unsafePath }
            let marker = staging.appending(path: ".wilted-download-in-progress")
            let markerExists = lstatType(marker) != 0
            let markerIsValid = hasValidStagingMarker(staging)
            if (!markerExists || markerIsValid),
               isOwnedInstallation(
                   at: staging, expectedArtifacts: artifacts, allowStagingMarker: markerExists
               ) {
                if markerExists { try removeStagingMarker(in: staging) }
                try publish(staging: staging, to: destination)
                return true
            }
            if markerIsValid {
                try removeTreeWithoutFollowingLinks(staging)
            } else if hasValidManagedManifest(at: staging, expectedArtifacts: artifacts) {
                try removeOwnedInstallation(at: staging, expectedArtifacts: artifacts)
            } else if let contents = try? FileManager.default.contentsOfDirectory(atPath: fileSystemPath(staging)), contents.isEmpty {
                guard Darwin.rmdir(fileSystemPath(staging)) == 0 else { throw WiltedManagedAssetError.unsafePath }
            } else {
                throw WiltedManagedAssetError.unsafePath
            }
        }
        try FileManager.default.createDirectory(
            at: staging, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        return false
    }

    nonisolated static func writeStagingMarker(in directory: URL) throws {
        let marker = WiltedManagedAssetManifest(
            schemaVersion: 1, bundleIdentifier: "com.zerodelta.wilted.mac",
            assetID: parakeetID, revision: parakeetRevision,
            files: [], installedAt: nil
        )
        try writeJSON(marker, to: directory.appending(path: ".wilted-download-in-progress"))
    }

    nonisolated static func writeManifest(in directory: URL, artifacts: [WiltedManagedAssetArtifact]) throws {
        let manifest = WiltedManagedAssetManifest(
            schemaVersion: 1, bundleIdentifier: "com.zerodelta.wilted.mac",
            assetID: parakeetID, revision: parakeetRevision,
            files: artifacts.map { .init(name: $0.filename, byteCount: $0.byteCount, sha256: $0.sha256) },
            installedAt: Date()
        )
        try writeJSON(manifest, to: directory.appending(path: "wilted-manifest.json"))
        try FileManager.default.removeItem(at: directory.appending(path: ".wilted-download-in-progress"))
    }

    nonisolated private static func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(value)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    nonisolated static func hasValidStagingMarker(_ directory: URL) -> Bool {
        let markerURL = directory.appending(path: ".wilted-download-in-progress")
        guard lstatType(directory) == S_IFDIR,
              lstatType(markerURL) == S_IFREG,
              let markerBytes = fileSize(markerURL), markerBytes <= 8 * 1024,
              let data = try? Data(contentsOf: markerURL),
              let manifest = try? JSONDecoder().decode(WiltedManagedAssetManifest.self, from: data) else { return false }
        return manifest.schemaVersion == 1 && manifest.bundleIdentifier == "com.zerodelta.wilted.mac"
            && manifest.assetID == parakeetID && manifest.revision == parakeetRevision
            && manifest.installedAt == nil && manifest.files.isEmpty
    }

    nonisolated static func isOwnedInstallation(
        at directory: URL,
        expectedArtifacts: [WiltedManagedAssetArtifact] = pinnedArtifacts,
        allowStagingMarker: Bool = false
    ) -> Bool {
        guard hasValidManagedManifest(at: directory, expectedArtifacts: expectedArtifacts) else { return false }
        for artifact in expectedArtifacts {
            let file = directory.appending(path: artifact.filename)
            guard isRegularFile(file), fileSize(file) == artifact.byteCount else { return false }
        }
        return hasOnlyRegularOwnedFiles(
            at: directory, expectedArtifacts: expectedArtifacts, allowStagingMarker: allowStagingMarker
        )
    }

    nonisolated static func hasValidManagedManifest(
        at directory: URL, expectedArtifacts: [WiltedManagedAssetArtifact]
    ) -> Bool {
        let manifestURL = directory.appending(path: "wilted-manifest.json")
        guard lstatType(directory) == S_IFDIR,
              pathHasNoSymlinkComponents(directory),
              lstatType(manifestURL) == S_IFREG,
              let manifestBytes = fileSize(manifestURL), manifestBytes <= 8 * 1024,
              let manifestData = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(WiltedManagedAssetManifest.self, from: manifestData),
              manifest.schemaVersion == 1,
              manifest.bundleIdentifier == "com.zerodelta.wilted.mac",
              manifest.assetID == parakeetID,
              manifest.revision == parakeetRevision,
              manifest.installedAt != nil,
              manifest.files.count == expectedArtifacts.count else { return false }
        return expectedArtifacts.allSatisfy { artifact in
            manifest.files.contains(where: {
                $0.name == artifact.filename && $0.byteCount == artifact.byteCount && $0.sha256 == artifact.sha256
            })
        }
    }

    nonisolated private static func hasOnlyRegularOwnedFiles(
        at directory: URL,
        expectedArtifacts: [WiltedManagedAssetArtifact],
        allowStagingMarker: Bool = false
    ) -> Bool {
        var allowed = Set(expectedArtifacts.map(\.filename) + ["wilted-manifest.json"])
        if allowStagingMarker { allowed.insert(".wilted-download-in-progress") }
        guard let contents = try? FileManager.default.contentsOfDirectory(atPath: fileSystemPath(directory)) else { return false }
        return Set(contents).isSubset(of: allowed) && contents.allSatisfy { lstatType(directory.appending(path: $0)) == S_IFREG }
    }

    nonisolated static func removeOwnedInstallation(
        at directory: URL, expectedArtifacts: [WiltedManagedAssetArtifact]
    ) throws {
        guard canSafelyRemoveOwnedInstallation(at: directory, expectedArtifacts: expectedArtifacts) else {
            throw WiltedManagedAssetError.unsafePath
        }
        try removeRegularFilesAndDirectory(
            directory,
            allowedNames: Set(expectedArtifacts.map(\.filename) + ["wilted-manifest.json"])
        )
    }

    nonisolated static func canSafelyRemoveOwnedInstallation(
        at directory: URL, expectedArtifacts: [WiltedManagedAssetArtifact]
    ) -> Bool {
        hasValidManagedManifest(at: directory, expectedArtifacts: expectedArtifacts)
            && hasOnlyRegularOwnedFiles(at: directory, expectedArtifacts: expectedArtifacts)
    }

    nonisolated static func removeTreeWithoutFollowingLinks(_ directory: URL) throws {
        guard hasValidStagingMarker(directory), pathHasNoSymlinkComponents(directory) else {
            throw WiltedManagedAssetError.unsafePath
        }
        try removeRegularFilesAndDirectory(
            directory,
            allowedNames: [
                "config.json", "model.safetensors", "wilted-manifest.json", ".wilted-download-in-progress"
            ]
        )
    }

    nonisolated static func removeStagedArtifact(_ file: URL) throws {
        guard lstatType(file) != 0 else { return }
        let parent = file.deletingLastPathComponent()
        guard pathHasNoSymlinkComponents(parent), lstatType(parent) == S_IFDIR else {
            throw WiltedManagedAssetError.unsafePath
        }
        let fd = Darwin.open(fileSystemPath(parent), O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw WiltedManagedAssetError.unsafePath }
        defer { Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstatat(fd, file.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              Darwin.unlinkat(fd, file.lastPathComponent, 0) == 0 else {
            throw WiltedManagedAssetError.unsafePath
        }
    }

    nonisolated private static func removeStagingMarker(in directory: URL) throws {
        let fd = Darwin.open(fileSystemPath(directory), O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw WiltedManagedAssetError.unsafePath }
        defer { Darwin.close(fd) }
        let expected = Set(["config.json", "model.safetensors", "wilted-manifest.json", ".wilted-download-in-progress"])
        guard let contents = try? FileManager.default.contentsOfDirectory(atPath: fileSystemPath(directory)),
              Set(contents).isSubset(of: expected) else { throw WiltedManagedAssetError.unsafePath }
        var info = stat()
        guard Darwin.fstatat(fd, ".wilted-download-in-progress", &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              Darwin.unlinkat(fd, ".wilted-download-in-progress", 0) == 0 else {
            throw WiltedManagedAssetError.unsafePath
        }
    }

    nonisolated private static func removeRegularFilesAndDirectory(
        _ directory: URL, allowedNames: Set<String>
    ) throws {
        guard lstatType(directory) == S_IFDIR else { throw WiltedManagedAssetError.unsafePath }
        let fd = Darwin.open(fileSystemPath(directory), O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw WiltedManagedAssetError.unsafePath }
        defer { Darwin.close(fd) }
        guard let contents = try? FileManager.default.contentsOfDirectory(atPath: fileSystemPath(directory)),
              Set(contents).isSubset(of: allowedNames) else { throw WiltedManagedAssetError.unsafePath }
        for name in contents {
            guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else {
                throw WiltedManagedAssetError.unsafePath
            }
            var info = stat()
            guard Darwin.fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFREG else {
                throw WiltedManagedAssetError.unsafePath
            }
        }
        var orderedNames = allowedNames.subtracting(["wilted-manifest.json", ".wilted-download-in-progress"]).sorted()
        if allowedNames.contains("wilted-manifest.json") { orderedNames.append("wilted-manifest.json") }
        if allowedNames.contains(".wilted-download-in-progress") { orderedNames.append(".wilted-download-in-progress") }
        for name in orderedNames {
            guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else {
                throw WiltedManagedAssetError.unsafePath
            }
            var info = stat()
            guard Darwin.fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { continue }
                throw WiltedManagedAssetError.unsafePath
            }
            guard info.st_mode & S_IFMT == S_IFREG,
                  Darwin.unlinkat(fd, name, 0) == 0 else {
                throw WiltedManagedAssetError.unsafePath
            }
        }
        guard Darwin.rmdir(fileSystemPath(directory)) == 0 else { throw WiltedManagedAssetError.unsafePath }
    }

    nonisolated static func publish(staging: URL, to destination: URL) throws {
        guard lstatType(destination) == 0, pathHasNoSymlinkComponents(destination.deletingLastPathComponent()) else {
            throw WiltedManagedAssetError.unsafePath
        }
        let result = Darwin.renamex_np(fileSystemPath(staging), fileSystemPath(destination), UInt32(RENAME_EXCL))
        guard result == 0 else { throw WiltedManagedAssetError.filePublication }
    }

    // MARK: - Shared Hugging Face cache

    nonisolated static func sharedCacheSnapshot(paths: WiltedManagedAssetPaths) -> URL? {
        let snapshot = paths.huggingFaceHub
            .appending(path: "models--rahulsharmavishwakarma--vesper-parakeet-tdt-0.6b-v3-mlx-bf16/snapshots/\(parakeetRevision)", directoryHint: .isDirectory)
        guard isDirectory(snapshot) else { return nil }
        return snapshot
    }

    nonisolated static func sharedCacheFile(
        _ snapshot: URL,
        artifact: WiltedManagedAssetArtifact,
        paths: WiltedManagedAssetPaths
    ) -> URL? {
        let cached = snapshot.appending(path: artifact.filename)
        guard lstatType(cached) == S_IFLNK else { return nil }
        let resolved = cached.resolvingSymlinksInPath().standardizedFileURL
        let cacheRoot = paths.huggingFaceHub.resolvingSymlinksInPath().standardizedFileURL
        guard isStrictDescendant(resolved, of: cacheRoot), isRegularFile(resolved),
              fileSize(resolved) == artifact.byteCount else { return nil }
        return resolved
    }

    // MARK: - Local tool inventory

    nonisolated static func findTool(_ name: String, paths: WiltedManagedAssetPaths) -> URL? {
        for directory in paths.toolDirectories {
            let candidate = directory.appending(path: name)
            if isExecutableFile(candidate) { return candidate }
        }
        return nil
    }

    nonisolated static func isSocket(_ url: URL) -> Bool { lstatType(url) == S_IFSOCK }
    nonisolated static func isDirectory(_ url: URL) -> Bool { lstatType(url) == S_IFDIR }
    nonisolated static func isRegularFile(_ url: URL) -> Bool { lstatType(url) == S_IFREG }
    nonisolated static func isRegularFileFollowingSymlinks(_ url: URL) -> Bool {
        isRegularFile(url.resolvingSymlinksInPath().standardizedFileURL)
    }
    nonisolated static func isExecutableFile(_ url: URL) -> Bool {
        let target = url.resolvingSymlinksInPath().standardizedFileURL
        guard isRegularFile(target),
              let number = (try? FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions]) as? NSNumber else {
            return false
        }
        return number.intValue & 0o111 != 0
    }

    nonisolated static func fileSize(_ url: URL) -> Int64? {
        guard isRegularFile(url), let number = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber else {
            return nil
        }
        return number.int64Value
    }

    nonisolated static func externalFileSize(_ url: URL) -> Int64? {
        fileSize(url.resolvingSymlinksInPath().standardizedFileURL)
    }

    nonisolated static func hasHuggingFaceSnapshot(
        modelRoot: URL, requiredFiles: [String], cacheRoot: URL
    ) -> Bool {
        let snapshots = modelRoot.appending(path: "snapshots", directoryHint: .isDirectory)
        guard isDirectory(snapshots),
              let names = try? FileManager.default.contentsOfDirectory(atPath: snapshots.path) else { return false }
        let resolvedCacheRoot = cacheRoot.resolvingSymlinksInPath().standardizedFileURL
        return names.contains { name in
            let snapshot = snapshots.appending(path: name, directoryHint: .isDirectory)
            guard isDirectory(snapshot) else { return false }
            return requiredFiles.allSatisfy { filename in
                let resolved = snapshot.appending(path: filename).resolvingSymlinksInPath().standardizedFileURL
                return isStrictDescendant(resolved, of: resolvedCacheRoot) && isRegularFile(resolved)
            }
        }
    }

    nonisolated static func directoryBytes(_ root: URL) -> Int64? {
        guard isDirectory(root), let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: []
        ) else { return nil }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            if lstatType(url) == S_IFREG, let size = fileSize(url) {
                total += size
            } else if lstatType(url) == S_IFLNK {
                enumerator.skipDescendants()
            }
        }
        return total
    }

    nonisolated static func pathHasNoSymlinkComponents(_ url: URL) -> Bool {
        var components: [String] = []
        for component in url.pathComponents.dropFirst() {
            switch component {
            case "", ".": continue
            case "..": if !components.isEmpty { components.removeLast() }
            default: components.append(component)
            }
        }
        var current = ""
        for component in components {
            current += "/" + component
            var info = stat()
            if Darwin.lstat(current, &info) == 0, info.st_mode & S_IFMT == S_IFLNK { return false }
        }
        return true
    }

    nonisolated static func isStrictDescendant(_ candidate: URL, of root: URL) -> Bool {
        let rootParts = root.standardizedFileURL.pathComponents
        let candidateParts = candidate.standardizedFileURL.pathComponents
        return candidateParts.count > rootParts.count && candidateParts.starts(with: rootParts)
    }

    nonisolated static func lstatType(_ url: URL) -> mode_t {
        var info = stat()
        guard Darwin.lstat(fileSystemPath(url), &info) == 0 else { return 0 }
        return info.st_mode & S_IFMT
    }

    nonisolated static func fileSystemPath(_ url: URL) -> String {
        let path = url.path
        guard path.count > 1 else { return path }
        let trimmed = path.replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        return trimmed.isEmpty ? "/" : trimmed
    }

    nonisolated static func formattedSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

import Darwin
import Foundation

/// The owner's validated Google Cloud transcription configuration.
///
/// Read from `~/Library/Application Support/Wilted/cloud-transcription.json`,
/// written by `scripts/cloud-transcription.py`. Validation matches that
/// script's `read_config`: a regular, owner-only, non-linked file with bounded
/// size and the exact non-secret schema. The configuration is never logged.
public struct PodcastCloudTranscriptionConfig: Equatable, Sendable, Codable {
    public let version: Int
    public let project: String
    public let region: String
    public let bucket: String
    public let repository: String
    public let job: String
    public let serviceAccount: String
    public let imageDigest: String
    /// Absolute path of the worker's durable cloud transcript store.
    public let storeDirectory: String

    public static let fileName = "cloud-transcription.json"
    static let storeDirectoryName = "cloud-transcripts"
    public static let setupCommand = "scripts/cloud-transcription.py setup --project PROJECT_ID --apply"
    static let maximumBytes = 65_536

    init(
        version: Int = 1, project: String, region: String, bucket: String,
        repository: String, job: String, serviceAccount: String,
        imageDigest: String, storeDirectory: String
    ) {
        self.version = version
        self.project = project
        self.region = region
        self.bucket = bucket
        self.repository = repository
        self.job = job
        self.serviceAccount = serviceAccount
        self.imageDigest = imageDigest
        self.storeDirectory = storeDirectory
    }

    /// Reads and validates `url`, or returns nil when it is missing or unsafe.
    /// No configuration value is logged or echoed in an error.
    public static func load(from url: URL) -> PodcastCloudTranscriptionConfig? {
        guard url.path.hasPrefix("/") else { return nil }
        let descriptor = url.path.withCString {
            Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        }
        guard descriptor >= 0 else { return nil }
        defer { _ = Darwin.close(descriptor) }

        var info = stat()
        guard Darwin.fstat(descriptor, &info) == 0 else { return nil }
        guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              info.st_uid == geteuid(),
              (info.st_mode & mode_t(0o777)) == mode_t(0o600),
              info.st_nlink == 1,
              info.st_size >= 0,
              info.st_size <= Int64(maximumBytes) else { return nil }

        var data = Data()
        data.reserveCapacity(Int(info.st_size))
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count <= maximumBytes {
            let remaining = maximumBytes + 1 - data.count
            let count = buffer.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.read(descriptor, base, min(raw.count, remaining))
            }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard data.count <= maximumBytes else { return nil }
        guard let document = decodeDocument(data) else { return nil }

        let storeDirectory = url.deletingLastPathComponent()
            .appendingPathComponent(storeDirectoryName, isDirectory: true)
            .standardizedFileURL.path
        guard storeDirectory.hasPrefix("/") else { return nil }
        return PodcastCloudTranscriptionConfig(
            version: document.version, project: document.project, region: document.region,
            bucket: document.bucket, repository: document.repository, job: document.job,
            serviceAccount: document.serviceAccount, imageDigest: document.imageDigest,
            storeDirectory: storeDirectory)
    }

    static func isValidImageDigest(_ value: String) -> Bool {
        guard value.utf8.count == 71, value.hasPrefix("sha256:") else { return false }
        return value.utf8.dropFirst(7).allSatisfy { byte in
            (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102)
        }
    }

    /// Whether this configuration still matches the image digest admitted in a
    /// snapshot and satisfies the worker request's field contracts.
    func matchesAdmitted(revision: String) -> Bool {
        version == 1
            && imageDigest == revision
            && Self.isValidImageDigest(revision)
            && Self.fullMatch(project, Self.projectPattern)
            && Self.fullMatch(region, Self.regionPattern)
            && Self.fullMatch(bucket, Self.bucketPattern)
            && Self.fullMatch(repository, Self.resourceNamePattern)
            && Self.fullMatch(job, Self.resourceNamePattern)
            && Self.validServiceAccount(serviceAccount, project: project)
            && storeDirectory.hasPrefix("/")
    }

    /// The `cloudTranscript` object `CloudConfig.from_request` reads.
    var cloudTranscriptRequest: [String: Any] {
        [
            "bucket": bucket,
            "job": job,
            "region": region,
            "imageDigest": imageDigest,
            "project": project,
            "storeDirectory": storeDirectory,
        ]
    }

    private struct Document {
        let version: Int
        let project: String
        let region: String
        let bucket: String
        let repository: String
        let job: String
        let serviceAccount: String
        let imageDigest: String
    }

    private static let fieldNames: Set<String> = [
        "version", "project", "region", "bucket", "repository", "job", "serviceAccount", "imageDigest",
    ]
    private static let projectPattern = "[a-z][a-z0-9-]{4,28}[a-z0-9]"
    private static let regionPattern = "[a-z]+-[a-z]+[0-9]+"
    private static let bucketPattern = "[a-z0-9][a-z0-9._-]{1,61}[a-z0-9]"
    private static let resourceNamePattern = "[a-z][a-z0-9-]{0,48}[a-z0-9]"
    private static let serviceAccountNamePattern = "[a-z][a-z0-9-]{4,28}[a-z0-9]"

    private static func decodeDocument(_ data: Data) -> Document? {
        guard String(data: data, encoding: .utf8) != nil,
              let raw = try? JSONSerialization.jsonObject(with: data, options: []),
              let object = raw as? [String: Any],
              Set(object.keys) == fieldNames,
              let versionNumber = object["version"] as? NSNumber,
              CFGetTypeID(versionNumber) != CFBooleanGetTypeID(),
              isJSONInteger(versionNumber),
              versionNumber.intValue == 1,
              let project = object["project"] as? String,
              let region = object["region"] as? String,
              let bucket = object["bucket"] as? String,
              let repository = object["repository"] as? String,
              let job = object["job"] as? String,
              let serviceAccount = object["serviceAccount"] as? String,
              let imageDigest = object["imageDigest"] as? String,
              fullMatch(project, projectPattern),
              fullMatch(region, regionPattern),
              fullMatch(bucket, bucketPattern),
              fullMatch(repository, resourceNamePattern),
              fullMatch(job, resourceNamePattern),
              isValidImageDigest(imageDigest),
              validServiceAccount(serviceAccount, project: project) else { return nil }
        return Document(
            version: versionNumber.intValue, project: project, region: region, bucket: bucket,
            repository: repository, job: job, serviceAccount: serviceAccount, imageDigest: imageDigest)
    }

    private static func isJSONInteger(_ number: NSNumber) -> Bool {
        switch String(cString: number.objCType) {
        case "c", "i", "s", "l", "q", "C", "I", "S", "L", "Q": return true
        default: return false
        }
    }

    private static func validServiceAccount(_ email: String, project: String) -> Bool {
        guard fullMatch(project, serviceAccountNamePattern) else { return false }
        let suffix = "@\(project).iam.gserviceaccount.com"
        guard email.hasSuffix(suffix) else { return false }
        let name = String(email.dropLast(suffix.count))
        return fullMatch(name, serviceAccountNamePattern)
    }

    private static func fullMatch(_ value: String, _ pattern: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: "\\A(?:\(pattern))\\z") else { return false }
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        return regex.firstMatch(in: value, options: [], range: range) != nil
    }
}

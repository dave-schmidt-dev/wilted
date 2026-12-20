import Foundation
import WiltedProducer

/// Cohere 2B Q4 is installed outside Wilted, with the speech-stack command below. Wilted
/// only reads the speech daemon's `capabilities()` reply and offers the model once that
/// reply says the model is installed. It starts no process and downloads nothing.
extension WiltedManagedAssets {
    typealias SpeechDaemonStatusReader = @Sendable (_ socketURL: URL) throws -> [String: Any]

    /// What the speech daemon says about Cohere 2B Q4.
    enum CohereInventoryState: Equatable, Sendable {
        case checking
        case installed
        case notInstalled
        case partial
        /// Files exist but were damaged or replaced after verification; the install command repairs them.
        case invalid
        /// The daemon answered, but its capabilities reply is missing, malformed, another
        /// schema, or says the Cohere runtime is not ready.
        case daemonUpdateRequired
        case daemonUnreachable
    }

    /// Why Cohere 2B Q4 cannot be selected.
    enum CohereUnavailableReason: Equatable, Sendable {
        case notInstalled
        case partial
        /// Files exist but were damaged or replaced after verification; the install command repairs them.
        case invalid
        case daemonUpdateRequired
        case daemonUnreachable
    }

    enum SelectorAvailability: Equatable, Sendable {
        case checking
        case ready
        /// Parakeet only: its files are missing and Wilted can download them.
        case missing(downloadBytes: Int64)
        case downloading(progress: Double, statusText: String)
        case failed(message: String, downloadBytes: Int64?)
        /// Cohere only: not offered until the daemon reports it installed.
        case cohereUnavailable(CohereUnavailableReason)
    }

    enum DaemonCohereSupport: Equatable, Sendable {
        case unreachable
        case updateRequired
        case supported(runtimeReady: Bool, assetState: String)
    }

    /// The command that installs the model. Shown in Tools & Models and named in recovery text.
    nonisolated static let cohereInstallCommand =
        "~/.venvs/speech/bin/python -m speech_stack.model_assets install \(cohereModelID)"

    struct DaemonUnreachableError: Error {}

    nonisolated static let defaultDaemonStatusReader: SpeechDaemonStatusReader = { socketURL in
        guard isSocket(socketURL) else { throw DaemonUnreachableError() }
        return try SpeechIPCClient(
            socketPath: socketURL.path,
            connectTimeout: 0.75,
            operationTimeout: 2.0
        ).statusSnapshot()
    }

    /// The only capabilities schema this build understands.
    nonisolated static let supportedCapabilitiesSchema = 1
    nonisolated static let recognizedCohereAssetStates: Set<String> = ["installed", "partial", "missing", "invalid"]

    /// Strict decode of the daemon's `capabilities`. A reply without it is an older
    /// daemon. A reply that has it but breaks the schema-1 contract (another schema,
    /// a missing or mistyped model list, a non-boolean readiness flag, no entry or an
    /// unrecognised state for this model) is not trusted either: both read as "update
    /// required", so a malformed answer can never enable the model.
    nonisolated static func parseDaemonCohereSupport(_ reply: [String: Any]) -> DaemonCohereSupport {
        guard let capabilities = reply["capabilities"] as? [String: Any],
              jsonInteger(capabilities["schema"]) == supportedCapabilitiesSchema,
              let models = capabilities["stt_models"] as? [Any],
              models.allSatisfy({ $0 is String }),
              models.contains(where: { ($0 as? String) == cohereModelID }),
              let cohere = capabilities["cohere"] as? [String: Any],
              let runtimeReady = jsonBoolean(cohere["runtime_ready"]),
              let assets = cohere["assets"] as? [String: Any],
              let assetState = assets[cohereModelID] as? String,
              recognizedCohereAssetStates.contains(assetState) else {
            return .updateRequired
        }
        return .supported(runtimeReady: runtimeReady, assetState: assetState)
    }

    /// A JSON boolean only: the numbers 0 and 1 are not booleans.
    private nonisolated static func jsonBoolean(_ raw: Any?) -> Bool? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    /// A JSON integer only: booleans and fractions are rejected.
    private nonisolated static func jsonInteger(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue == Double(number.intValue) else { return nil }
        return number.intValue
    }

    nonisolated static func probeCohereInventory(
        paths: WiltedManagedAssetPaths,
        daemonStatusReader: SpeechDaemonStatusReader
    ) -> CohereInventoryState {
        let socket = SpeechDaemonEndpoint.socketURL(home: paths.home, environment: paths.environment)
        let reply: [String: Any]
        do {
            reply = try daemonStatusReader(socket)
        } catch {
            return .daemonUnreachable
        }
        switch parseDaemonCohereSupport(reply) {
        case .unreachable:
            return .daemonUnreachable
        case .updateRequired:
            return .daemonUpdateRequired
        case let .supported(runtimeReady, assetState):
            guard runtimeReady else { return .daemonUpdateRequired }
            switch assetState {
            case "installed": return .installed
            case "partial": return .partial
            case "invalid": return .invalid
            default: return .notInstalled
            }
        }
    }

    nonisolated static func cohereInventoryRow(from state: CohereInventoryState) -> Row {
        let status = switch state {
        case .checking: "Checking…"
        case .installed: "Installed in shared speech service"
        case .notInstalled: "Not installed"
        case .partial: "Partly installed"
        case .invalid: "Needs repair"
        case .daemonUpdateRequired: "Speech worker update required"
        case .daemonUnreachable: "Speech service not running"
        }
        return Row(
            id: cohereID, title: cohereRowTitle,
            detail: "4-bit Q4 · Apache 2.0 · shared speech service",
            status: status, bytes: nil, progress: nil,
            canDownload: false, canCancel: false, canRemove: false
        )
    }

    func availability(for choice: WiltedAutomationTranscriptionModel) -> SelectorAvailability {
        switch choice {
        case .parakeet:
            let total = artifacts.reduce(Int64(0)) { $0 + $1.byteCount }
            if isParakeetDownloading {
                let fraction = total > 0 ? min(1, max(0, Double(downloadedBytes) / Double(total))) : 0
                let label = statusOverride
                    ?? "Downloading · \(Self.formattedSize(downloadedBytes)) of \(Self.formattedSize(total))"
                return .downloading(progress: fraction, statusText: label)
            }
            if let failure = parakeetLastFailure {
                return .failed(message: failure, downloadBytes: total)
            }
            guard let row = rows.first(where: { $0.id == Self.parakeetID }) else { return .checking }
            if row.status == "Checking…" { return .checking }
            if row.status == "Installed for Wilted" || row.status == "Available in shared Hugging Face cache" {
                return .ready
            }
            if row.canDownload {
                return .missing(downloadBytes: total)
            }
            return .failed(message: row.status, downloadBytes: nil)
        case .cohere2BQ4:
            switch cohereInventoryState {
            case .checking: return .checking
            case .installed: return .ready
            case .notInstalled: return .cohereUnavailable(.notInstalled)
            case .partial: return .cohereUnavailable(.partial)
            case .invalid: return .cohereUnavailable(.invalid)
            case .daemonUpdateRequired: return .cohereUnavailable(.daemonUpdateRequired)
            case .daemonUnreachable: return .cohereUnavailable(.daemonUnreachable)
            }
        case .cloud:
            // Cloud is chosen in Settings > Preparing, not in this local model list.
            // It is available only while the owner config is valid; whether the
            // account, job and bucket work is answered by the Cloud readiness checks.
            let config = paths.applicationSupport
                .appending(path: "Wilted/\(PodcastCloudTranscriptionConfig.fileName)", directoryHint: .notDirectory)
            guard PodcastCloudTranscriptionConfig.load(from: config) != nil else {
                return .failed(
                    message: "Google Cloud is not set up. Run \(PodcastCloudTranscriptionConfig.setupCommand).",
                    downloadBytes: nil
                )
            }
            return .ready
        }
    }
}

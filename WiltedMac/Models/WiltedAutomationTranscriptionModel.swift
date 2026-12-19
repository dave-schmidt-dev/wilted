import Foundation

#if canImport(WiltedProducer)
import WiltedProducer
#endif

/// The local speech-to-text model chosen for future podcast preparations.
///
/// Parakeet 0.6B is the default and uses the existing 16-bit/8-bit precision
/// preference. Cohere 2B Q4 is fixed 4-bit regardless of that precision setting
/// and is managed by speech-stack.
enum WiltedAutomationTranscriptionModel: String, Equatable, Hashable, Sendable, Codable, CaseIterable, Identifiable {
    case parakeet
    case cohere2BQ4
    case cloud = "cloud-parakeet-0.6b-v3-int8"

    var id: String { rawValue }

    static let localCases: [WiltedAutomationTranscriptionModel] = [.parakeet, .cohere2BQ4]

    var isCloud: Bool { self == .cloud }

    var location: WiltedTranscriptionLocation { isCloud ? .googleCloud : .onThisMac }

    var settingsControlLabel: String {
        switch self {
        case .parakeet: "Parakeet 0.6B"
        case .cohere2BQ4: "Cohere 2B Q4"
        case .cloud: "Google Cloud"
        }
    }

    var settingsCaption: String {
        switch self {
        case .parakeet:
            "Recommended for limited RAM or lower resource use."
        case .cohere2BQ4:
            "Higher accuracy in our speech benchmark. Uses more memory."
        case .cloud:
            "Transcribes with Parakeet in Google Cloud."
        }
    }

    static let benchmarkSummaryLines: [String] = [
        "Measured on a 63.5-minute podcast on an M5 Max.",
        "Parakeet 0.6B: 34 s, 2.06 GB peak memory.",
        "Cohere 2B Q4: 41 s, 5.08 GB peak memory.",
        "Word errors on two publisher passages: 3 (Parakeet 0.6B) and 1 (Cohere 2B Q4).",
    ]

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? ""
        self = Self(rawValue: raw) ?? .parakeet
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Where future podcast preparations transcribe speech: locally or in Google Cloud.
enum WiltedTranscriptionLocation: String, Equatable, Hashable, Sendable, CaseIterable, Identifiable {
    case onThisMac
    case googleCloud

    var id: String { rawValue }

    var settingsControlLabel: String {
        switch self {
        case .onThisMac: "On this Mac"
        case .googleCloud: "Google Cloud"
        }
    }
}

#if canImport(WiltedProducer)
extension WiltedAutomationTranscriptionModel {
    var podcastModel: PodcastTranscriptionModel {
        switch self {
        case .parakeet: .parakeet
        case .cohere2BQ4: .cohere2BQ4
        case .cloud: .cloud
        }
    }
}
#endif

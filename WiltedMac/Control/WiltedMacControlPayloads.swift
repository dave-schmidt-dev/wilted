import Foundation

/// The lifecycle categories an episode list can filter by.
enum WiltedMacControlEpisodeState: String, Codable, Sendable, Equatable {
    case available
    case downloading
    case downloaded
    case preparing
    case prepared
    case failed
}

struct WiltedMacControlEpisodeRow: Codable, Sendable, Equatable {
    let id: String
    let title: String
    let feedID: String
    let feed: String
    let published: String?
    let durationSeconds: Double?
    let state: WiltedMacControlEpisodeState
    let status: String
    let canPrepareAgain: Bool
}

struct WiltedMacControlLoadedItem: Codable, Sendable, Equatable {
    let id: String
    let title: String
    let feed: String
    let positionSeconds: Double
    let durationSeconds: Double
    let playing: Bool
}

struct WiltedMacControlPreparingEpisode: Codable, Sendable, Equatable {
    let id: String
    let title: String
    let stage: String
}

struct WiltedMacControlWaitingPreparations: Codable, Sendable, Equatable {
    let count: Int
    let titles: [String]
}

struct WiltedMacControlDownload: Codable, Sendable, Equatable {
    let id: String
    let title: String
}

struct WiltedMacControlStatus: Codable, Sendable, Equatable {
    let loaded: WiltedMacControlLoadedItem?
    let preparing: [WiltedMacControlPreparingEpisode]
    let waiting: WiltedMacControlWaitingPreparations
    let downloads: [WiltedMacControlDownload]
    let refreshRunning: Bool
}

/// One setting as the control socket reports it. `customised` is set for a show's settings and
/// absent for the app's own.
struct WiltedMacControlSettingRow: Codable, Sendable, Equatable {
    let key: String
    let value: String
    let customised: Bool?
}

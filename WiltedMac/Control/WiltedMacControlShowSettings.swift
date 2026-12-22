import Foundation

#if canImport(WiltedProducer)
import WiltedLibrary
import WiltedProducer

/// A value the control socket refused as unusable. The message is plain and safe to return.
struct WiltedMacControlRefusal: Error, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
}

/// The settings of one show that the control socket reads and writes, in the order `show` lists them.
enum WiltedMacControlShowKey: String, CaseIterable {
    case autoKeep = "auto-keep"
    case autoDownload = "auto-download"
    case autoPrepare = "auto-prepare"
    case keptLimit = "kept-limit"
    case adFree = "ad-free"
    case removeSelfPromotion = "remove-self-promotion"
    case loudness
    case adFinding = "ad-finding"
    case startOffset = "start-offset"
    case speed

    /// Article feeds have no audio to download, cut, level or speed up.
    var appliesToArticleFeeds: Bool {
        switch self {
        case .autoKeep, .autoPrepare, .keptLimit: true
        default: false
        }
    }

    /// The Show settings page row this key is.
    var setting: WiltedMacShowSetting {
        switch self {
        case .autoKeep: .autoKeep
        case .autoDownload: .autoDownload
        case .autoPrepare: .autoPrepare
        case .keptLimit: .keptLimit
        case .adFree: .removeAds
        case .removeSelfPromotion: .selfPromotion
        case .loudness: .loudness
        case .adFinding: .adFinding
        case .startOffset: .startOffset
        case .speed: .playbackSpeed
        }
    }
}

/// A parsed show-setting value: what to write and the text a read of it must give back.
struct WiltedMacControlShowChange {
    enum Kind {
        case override(FeedAutomationOverride)
        case keptLimit(FeedKeptLimitOverride)
        case flag(Bool)
        case loudness(WiltedMacLoudnessOverride)
        case seconds(Double)
        case speed(Double?)
    }

    let kind: Kind
    let expected: String
}

@MainActor
enum WiltedMacControlShowSettings {
    static func numberText(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(format: "%g", value)
    }

    private static func onOff(_ value: Bool) -> String { value ? "on" : "off" }

    private static func overrideText(_ value: FeedAutomationOverride) -> String {
        switch value {
        case .useGlobal: "default"
        case .on: "on"
        case .off: "off"
        }
    }

    private static func decimal(_ text: String) -> Double? {
        guard !text.isEmpty, text.allSatisfy({ "0123456789.".contains($0) }),
              let value = Double(text), value.isFinite else { return nil }
        return value
    }

    /// The text `show` gives for one key, read from a loaded board.
    static func value(_ key: WiltedMacControlShowKey, board: WiltedMacFeedPolicyBoard, feedID: String) -> String {
        let policy = board.policy(for: feedID)
        switch key {
        case .autoKeep: return overrideText(policy.autoKeep)
        case .autoDownload: return overrideText(policy.autoDownload)
        case .autoPrepare: return overrideText(policy.autoPrepare)
        case .keptLimit:
            if case let .explicit(count) = policy.keptLimit { return String(count) }
            return "default"
        case .adFree: return onOff(board.isAdFree(feedID))
        case .removeSelfPromotion: return onOff(board.removesSelfPromotion(feedID))
        case .loudness:
            switch board.loudnessOverride(feedID) {
            case .inherit: return "default"
            case .on: return "on"
            case .off: return "off"
            }
        case .adFinding: return onOff(board.sendsForAdFinding(feedID))
        case .startOffset: return numberText(board.startOffsetSeconds(for: feedID))
        case .speed: return board.showPlaybackSpeed(for: feedID).map(numberText) ?? "default"
        }
    }

    /// Every setting that applies to this feed, with its value and whether it differs from the default.
    static func rows(board: WiltedMacFeedPolicyBoard, feedID: String) -> [WiltedMacControlSettingRow] {
        let isArticle = board.isArticleFeed(feedID)
        return WiltedMacControlShowKey.allCases
            .filter { !isArticle || $0.appliesToArticleFeeds }
            .map { key in
                WiltedMacControlSettingRow(
                    key: key.rawValue,
                    value: value(key, board: board, feedID: feedID),
                    customised: board.isOverridden(key.setting, for: feedID)
                )
            }
    }

    /// Reads `raw` as a value for `key`, or says why it cannot be used.
    static func parse(_ key: WiltedMacControlShowKey, _ raw: String) throws -> WiltedMacControlShowChange {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch key {
        case .autoKeep, .autoDownload, .autoPrepare:
            guard let value = ["on": FeedAutomationOverride.on, "off": .off, "default": .useGlobal][text] else {
                throw WiltedMacControlRefusal("\(key.rawValue) takes on, off or default.")
            }
            return WiltedMacControlShowChange(kind: .override(value), expected: overrideText(value))
        case .keptLimit:
            if text == "default" {
                return WiltedMacControlShowChange(kind: .keptLimit(.useGlobal), expected: "default")
            }
            if text == "unlimited" {
                throw WiltedMacControlRefusal(
                    "A show's kept limit cannot be unlimited. Use a number, or default to follow the app's limit.")
            }
            guard let count = Int(text), count >= 1 else {
                throw WiltedMacControlRefusal("kept-limit takes a whole number of 1 or more, or default.")
            }
            return WiltedMacControlShowChange(kind: .keptLimit(.explicit(count)), expected: String(count))
        case .adFree, .removeSelfPromotion, .adFinding:
            guard text == "on" || text == "off" else {
                throw WiltedMacControlRefusal("\(key.rawValue) takes on or off.")
            }
            return WiltedMacControlShowChange(kind: .flag(text == "on"), expected: text)
        case .loudness:
            guard let value = ["on": WiltedMacLoudnessOverride.on, "off": .off, "default": .inherit][text] else {
                throw WiltedMacControlRefusal("loudness takes on, off or default.")
            }
            return WiltedMacControlShowChange(
                kind: .loudness(value), expected: value == .inherit ? "default" : text)
        case .startOffset:
            guard let seconds = decimal(text), (0...LibraryShowStartOffset.maximumSeconds).contains(seconds) else {
                let limit = numberText(LibraryShowStartOffset.maximumSeconds)
                throw WiltedMacControlRefusal("start-offset takes seconds from 0 to \(limit).")
            }
            return WiltedMacControlShowChange(kind: .seconds(seconds), expected: numberText(seconds))
        case .speed:
            if text == "default" {
                return WiltedMacControlShowChange(kind: .speed(nil), expected: "default")
            }
            guard let speed = decimal(text), PlaybackSpeeds.contains(speed) else {
                let choices = PlaybackSpeeds.all.map(numberText).joined(separator: ", ")
                throw WiltedMacControlRefusal("speed takes one of \(choices), or default.")
            }
            return WiltedMacControlShowChange(kind: .speed(speed), expected: numberText(speed))
        }
    }
}
#endif

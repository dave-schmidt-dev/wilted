import Foundation

#if canImport(WiltedProducer)
import WiltedProducer

/// The app-wide automation settings that the control socket reads and writes, in the order `settings` lists them.
enum WiltedMacControlAppKey: String, CaseIterable {
    case transcription
    case processing
    case offPeakWindow = "off-peak-window"
    case refresh
    case download
    case removeAds = "remove-ads"
    case levelVoices = "level-voices"
    case autoKeep = "auto-keep"
    case prepareDownloaded = "prepare-downloaded"
    case downloadLarder = "download-larder"
    case keptLimit = "kept-limit"
    case cloudWindowLimit = "cloud-window-limit"
    case cloudRollingLimit = "cloud-30-day-limit"
}

/// A parsed app-setting value: how to change the settings and the text a read of them must give back.
struct WiltedMacControlAppEdit {
    let expected: String
    let apply: (WiltedAutomationSettings) -> WiltedAutomationSettings
}

extension WiltedAutomationOffPeakWindow {
    /// The window Settings offers when Off-peak is first chosen: 22:00 to 06:00.
    static let controlDefault = WiltedAutomationOffPeakWindow(
        start: WiltedAutomationLocalTime(hour: 22, minute: 0)!,
        end: WiltedAutomationLocalTime(hour: 6, minute: 0)!
    )!
}

extension WiltedAutomationSettings {
    /// These settings with the given values replaced; everything else, Cloud limits included, is kept.
    func controlReplacing(
        refreshPolicy: WiltedAutomationRefreshPolicy? = nil,
        downloadPolicy: WiltedAutomationDownloadPolicy? = nil,
        processingPolicy: WiltedAutomationProcessingPolicy? = nil,
        removeAds: Bool? = nil,
        levelVoices: Bool? = nil,
        downloadEverythingOnLarder: Bool? = nil,
        prepareEverythingDownloaded: Bool? = nil
    ) -> Self {
        Self(
            refreshPolicy: refreshPolicy ?? self.refreshPolicy,
            downloadPolicy: downloadPolicy ?? self.downloadPolicy,
            processingPolicy: processingPolicy ?? self.processingPolicy,
            transcriptPolicy: transcriptPolicy,
            transcriptionModel: transcriptionModel,
            transcriptionPrecision: transcriptionPrecision,
            removeAds: removeAds ?? self.removeAds,
            levelVoices: levelVoices ?? self.levelVoices,
            autoAddPreparedToLarder: autoAddPreparedToLarder,
            downloadEverythingOnLarder: downloadEverythingOnLarder ?? self.downloadEverythingOnLarder,
            prepareEverythingDownloaded: prepareEverythingDownloaded ?? self.prepareEverythingDownloaded,
            initialEpisodeMetadataCount: initialEpisodeMetadataCount,
            autoKeepNewEpisodes: autoKeepNewEpisodes,
            keptLimitPerFeed: keptLimitPerFeed
        ).carryingReports(of: self)
    }
}

@MainActor
enum WiltedMacControlAppSettings {
    private static func onOff(_ value: Bool) -> String { value ? "on" : "off" }

    static func windowText(_ window: WiltedAutomationOffPeakWindow) -> String {
        String(
            format: "%02d:%02d-%02d:%02d",
            window.start.hour, window.start.minute, window.end.hour, window.end.minute)
    }

    static func moneyText(_ amount: Double) -> String { String(format: "%.2f", amount) }

    /// The text `settings` gives for one key.
    static func value(_ key: WiltedMacControlAppKey, _ settings: WiltedAutomationSettings) -> String {
        switch key {
        case .transcription:
            switch settings.transcriptionModel {
            case .parakeet: return "parakeet"
            case .cohere2BQ4: return "cohere"
            case .cloud: return "cloud"
            }
        case .processing:
            switch settings.processingPolicy {
            case .immediate: return "immediate"
            case .manual: return "manual"
            case .offPeak: return "off-peak"
            }
        case .offPeakWindow:
            if case let .offPeak(window) = settings.processingPolicy { return windowText(window) }
            return "none"
        case .refresh:
            switch settings.refreshPolicy {
            case .manual: return "manual"
            case .onLaunch: return "on-launch"
            case let .whileOpen(everyHours: hours): return String(hours)
            }
        case .download:
            switch settings.downloadPolicy {
            case .manual: return "manual"
            case .newestOnePerEnabledFeed: return "newest-1"
            case .newestThreePerEnabledFeed: return "newest-3"
            case .allNewlyAdmittedUpToTwenty: return "all-new"
            }
        case .removeAds: return onOff(settings.removeAds)
        case .levelVoices: return onOff(settings.levelVoices)
        case .autoKeep: return onOff(settings.autoKeepNewEpisodes)
        case .prepareDownloaded: return onOff(settings.prepareEverythingDownloaded)
        case .downloadLarder: return onOff(settings.downloadEverythingOnLarder)
        case .keptLimit: return settings.keptLimitPerFeed.map(String.init) ?? "none"
        case .cloudWindowLimit: return moneyText(settings.cloudWindowCapUSD)
        case .cloudRollingLimit: return moneyText(settings.cloudRollingCapUSD)
        }
    }

    static func rows(_ settings: WiltedAutomationSettings) -> [WiltedMacControlSettingRow] {
        WiltedMacControlAppKey.allCases.map {
            WiltedMacControlSettingRow(key: $0.rawValue, value: value($0, settings), customised: nil)
        }
    }

    /// Reads dollars and cents, as the Cloud limit steppers do. Settings keeps whole cents.
    static func parseMoney(_ raw: String) throws -> Double {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "$", with: "")
        guard !text.isEmpty, text.allSatisfy({ "0123456789.".contains($0) }), let amount = Double(text),
              amount.isFinite, abs(amount * 100 - (amount * 100).rounded()) < 1e-6 else {
            throw WiltedMacControlRefusal("Give a limit in US dollars and cents, such as 1.50.")
        }
        guard WiltedMacModel.cloudCapRange.contains(amount) else {
            let range = WiltedMacModel.cloudCapRange
            throw WiltedMacControlRefusal(
                "A Cloud limit must be from $\(moneyText(range.lowerBound)) to $\(moneyText(range.upperBound)).")
        }
        return (amount * 100).rounded() / 100
    }

    private static func parseWindow(_ text: String) -> WiltedAutomationOffPeakWindow? {
        let ends = text.split(separator: "-", omittingEmptySubsequences: false)
        guard ends.count == 2 else { return nil }
        func time(_ part: Substring) -> WiltedAutomationLocalTime? {
            let fields = part.split(separator: ":", omittingEmptySubsequences: false)
            guard fields.count == 2, fields.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isASCII) }),
                  let hour = Int(fields[0]), let minute = Int(fields[1]) else { return nil }
            return WiltedAutomationLocalTime(hour: hour, minute: minute)
        }
        guard let start = time(ends[0]), let end = time(ends[1]) else { return nil }
        return WiltedAutomationOffPeakWindow(start: start, end: end)
    }

    /// Reads `raw` as a value for a key that changes the automation settings directly.
    /// Transcription and the Cloud limits have their own paths and are not handled here.
    static func parse(
        _ key: WiltedMacControlAppKey, _ raw: String, current: WiltedAutomationSettings
    ) throws -> WiltedMacControlAppEdit {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        func flag(_ name: String) throws -> Bool {
            guard text == "on" || text == "off" else { throw WiltedMacControlRefusal("\(name) takes on or off.") }
            return text == "on"
        }
        switch key {
        case .processing:
            let policy: WiltedAutomationProcessingPolicy
            switch text {
            case "immediate": policy = .immediate
            case "manual": policy = .manual
            case "off-peak":
                if case .offPeak = current.processingPolicy {
                    policy = current.processingPolicy
                } else {
                    policy = .offPeak(.controlDefault)
                }
            default: throw WiltedMacControlRefusal("processing takes immediate, manual or off-peak.")
            }
            return WiltedMacControlAppEdit(expected: text) { $0.controlReplacing(processingPolicy: policy) }
        case .offPeakWindow:
            guard case .offPeak = current.processingPolicy else {
                throw WiltedMacControlRefusal("Processing is not off-peak. Set processing to off-peak first.")
            }
            guard let window = parseWindow(text) else {
                throw WiltedMacControlRefusal("off-peak-window takes HH:MM-HH:MM with different start and end times.")
            }
            return WiltedMacControlAppEdit(expected: windowText(window)) {
                $0.controlReplacing(processingPolicy: .offPeak(window))
            }
        case .refresh:
            let policy: WiltedAutomationRefreshPolicy
            switch text {
            case "manual": policy = .manual
            case "on-launch": policy = .onLaunch
            default:
                let hours = Int(text).map { WiltedAutomationRefreshPolicy.whileOpen(everyHours: $0) }
                guard let hours, hours.isValid else {
                    let accepted = (1...168).filter { WiltedAutomationRefreshPolicy.whileOpen(everyHours: $0).isValid }
                    throw WiltedMacControlRefusal(
                        "refresh takes manual, on-launch or a number of hours: "
                            + accepted.map(String.init).joined(separator: ", ") + ".")
                }
                policy = hours
            }
            var hoursText = text
            if case let .whileOpen(everyHours: hours) = policy { hoursText = String(hours) }
            return WiltedMacControlAppEdit(expected: hoursText) { $0.controlReplacing(refreshPolicy: policy) }
        case .download:
            let policies: [String: WiltedAutomationDownloadPolicy] = [
                "manual": .manual, "newest-1": .newestOnePerEnabledFeed,
                "newest-3": .newestThreePerEnabledFeed, "all-new": .allNewlyAdmittedUpToTwenty,
            ]
            guard let policy = policies[text] else {
                throw WiltedMacControlRefusal("download takes manual, newest-1, newest-3 or all-new.")
            }
            return WiltedMacControlAppEdit(expected: text) { $0.controlReplacing(downloadPolicy: policy) }
        case .removeAds:
            let on = try flag(key.rawValue)
            return WiltedMacControlAppEdit(expected: text) { $0.controlReplacing(removeAds: on) }
        case .levelVoices:
            let on = try flag(key.rawValue)
            return WiltedMacControlAppEdit(expected: text) { $0.controlReplacing(levelVoices: on) }
        case .downloadLarder:
            let on = try flag(key.rawValue)
            return WiltedMacControlAppEdit(expected: text) { $0.controlReplacing(downloadEverythingOnLarder: on) }
        case .prepareDownloaded:
            let on = try flag(key.rawValue)
            if on, current.processingPolicy.isOffPeak {
                throw WiltedMacControlRefusal(
                    "Off-peak processing decides when episodes prepare. Set processing to immediate or manual first.")
            }
            return WiltedMacControlAppEdit(expected: text) { $0.controlReplacing(prepareEverythingDownloaded: on) }
        case .autoKeep:
            let on = try flag(key.rawValue)
            return WiltedMacControlAppEdit(expected: text) { $0.settingAutoKeepNewEpisodes(on) }
        case .keptLimit:
            if text == "none" {
                return WiltedMacControlAppEdit(expected: text) { $0.settingKeptLimitPerFeed(nil) }
            }
            guard let count = Int(text), count >= 1 else {
                throw WiltedMacControlRefusal("kept-limit takes a whole number of 1 or more, or none.")
            }
            return WiltedMacControlAppEdit(expected: String(count)) { $0.settingKeptLimitPerFeed(count) }
        case .transcription, .cloudWindowLimit, .cloudRollingLimit:
            throw WiltedMacControlRefusal("Unsupported setting.")
        }
    }
}
#endif

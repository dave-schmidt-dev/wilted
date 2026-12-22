import Foundation

#if canImport(WiltedProducer)
import WiltedProducer

/// Show and app settings commands. They go through the same board setters and model functions the
/// screens use, and report success only when a fresh read of the saved value matches.
extension WiltedMacControlCommands {
    func runSettingsCommand(_ request: WiltedMacControlRequest) async -> WiltedMacControlResponse {
        switch request {
        case let .show(feed):
            return await runShow(feed: feed)
        case let .showSet(feed, key, value, confirm):
            return await runShowSet(feed: feed, key: key, value: value, confirm: confirm)
        case .settings:
            let rows = WiltedMacControlAppSettings.rows(model.automationSettings)
            return .ok("\(rows.count) settings.", settings: rows)
        case let .set(key, value, confirm):
            return await runSet(key: key, value: value, confirm: confirm)
        default:
            return .error(.failed, "Unsupported command.")
        }
    }

    // MARK: Show settings

    /// A board of its own, read fresh from the store, so a command never leans on what a screen holds.
    private func loadedBoard(feedID: String, forTesting: Bool) async -> WiltedMacFeedPolicyBoard? {
        let board = WiltedMacFeedPolicyBoard(model: model, observesControlChanges: false)
        if forTesting { configureBoardForTesting?(board) }
        await board.reload()
        guard board.loadState == .loaded, board.isLoaded(feedID) else { return nil }
        return board
    }

    private func runShow(feed: String) async -> WiltedMacControlResponse {
        guard let subscription = resolveFeed(feed) else {
            return .error(.notFound, "Feed not found.")
        }
        guard let board = await loadedBoard(feedID: subscription.id, forTesting: true) else {
            return .error(.failed, "Could not read settings for \(subscription.title).")
        }
        let rows = WiltedMacControlShowSettings.rows(board: board, feedID: subscription.id)
        return .ok("\(rows.count) settings for \(subscription.title).", settings: rows)
    }

    private func runShowSet(
        feed: String, key: String, value: String, confirm: Bool
    ) async -> WiltedMacControlResponse {
        guard let subscription = resolveFeed(feed) else {
            return .error(.notFound, "Feed not found.")
        }
        guard let setting = WiltedMacControlShowKey(rawValue: key) else {
            return .error(.badRequest, "Unknown show setting.")
        }
        let feedID = subscription.id
        let title = subscription.title
        guard let board = await loadedBoard(feedID: feedID, forTesting: true) else {
            return .error(.failed, "Could not read settings for \(title).")
        }
        if board.isArticleFeed(feedID), !setting.appliesToArticleFeeds {
            return .error(.badRequest, "\(title) is an article feed. \(key) applies to podcast feeds only.")
        }
        let change: WiltedMacControlShowChange
        do {
            change = try WiltedMacControlShowSettings.parse(setting, value)
        } catch let refusal as WiltedMacControlRefusal {
            return .error(.badRequest, refusal.message)
        } catch {
            return .error(.badRequest, "Could not read that value.")
        }
        if setting == .adFinding, case .flag(true) = change.kind, !board.sendsForAdFinding(feedID), !confirm {
            return .error(.needsConfirm, "Confirm sending \(title)'s transcripts to the online ad finder.")
        }

        let refusal = await applyShowChange(change, setting: setting, board: board, feedID: feedID)
        await board.settle()
        // Boards already on screen reload from what was just saved, whether or not it was kept.
        model.controlSettingsRevision &+= 1
        if let refusal { return .error(.failed, refusal) }
        guard !board.failedFeedIDs.contains(feedID) else {
            return .error(.failed, "Could not save \(key) for \(title).")
        }
        guard let fresh = await loadedBoard(feedID: feedID, forTesting: false),
              WiltedMacControlShowSettings.value(setting, board: fresh, feedID: feedID) == change.expected else {
            return .error(.failed, "Could not confirm \(key) for \(title).")
        }
        return .ok("\(key) set to \(change.expected) for \(title).")
    }

    /// Returns why the change was refused, or nil when the board accepted it.
    private func applyShowChange(
        _ change: WiltedMacControlShowChange, setting: WiltedMacControlShowKey,
        board: WiltedMacFeedPolicyBoard, feedID: String
    ) async -> String? {
        let accepted: Bool
        switch change.kind {
        case let .override(value):
            switch setting {
            case .autoKeep: accepted = board.update(feedID, autoKeep: value)
            case .autoDownload: accepted = board.update(feedID, autoDownload: value)
            default: accepted = board.update(feedID, autoPrepare: value)
            }
        case let .keptLimit(limit):
            accepted = board.update(feedID, keptLimit: limit)
        case let .flag(on):
            switch setting {
            case .adFree:
                // The same path the picker and Reset take, so turning it off also revokes ad-finding consent.
                board.setRemoveAdsOverride(on, for: feedID)
                accepted = true
            case .removeSelfPromotion: accepted = board.setRemoveSelfPromotion(on, for: feedID)
            default: accepted = board.setSendForAdFinding(on, for: feedID)
            }
        case let .loudness(value):
            accepted = board.setLoudnessOverride(value, for: feedID)
        case let .seconds(seconds):
            guard board.canEditStartOffset(feedID) else {
                return "Start offset is read only until iCloud sync is available."
            }
            accepted = await board.setStartOffsetSeconds(seconds, for: feedID) != nil
        case let .speed(speed):
            guard board.canEditShowPlaybackSpeed(feedID) else {
                return "Speed is read only until iCloud sync is available."
            }
            accepted = await board.setShowPlaybackSpeed(speed, for: feedID) != nil
        }
        return accepted ? nil : "Could not save \(setting.rawValue)."
    }

    // MARK: App settings

    private func runSet(key: String, value: String, confirm: Bool) async -> WiltedMacControlResponse {
        guard let setting = WiltedMacControlAppKey(rawValue: key) else {
            return .error(.badRequest, "Unknown setting.")
        }
        switch setting {
        case .transcription:
            return await setTranscription(value, confirm: confirm)
        case .cloudWindowLimit, .cloudRollingLimit:
            return setCloudLimit(setting, value, confirm: confirm)
        default:
            let edit: WiltedMacControlAppEdit
            do {
                edit = try WiltedMacControlAppSettings.parse(setting, value, current: model.automationSettings)
            } catch let refusal as WiltedMacControlRefusal {
                return .error(.badRequest, refusal.message)
            } catch {
                return .error(.badRequest, "Could not read that value.")
            }
            model.updateAutomationSettings(edit.apply)
            guard let confirmed = savedAppValue(setting, expected: edit.expected) else {
                return .error(.failed, "Could not save \(key).")
            }
            // The same fill of open places the Settings controls start after these two change.
            if setting == .autoKeep || setting == .keptLimit {
                await model.releaseWaitingEpisodes(feedIDs: Set(model.subscriptions.map(\.id)))
            }
            return .ok("\(key) set to \(confirmed).")
        }
    }

    /// The value a fresh read of the saved settings gives for `key`, only when it is the expected one
    /// and the app is using it too.
    private func savedAppValue(_ key: WiltedMacControlAppKey, expected: String) -> String? {
        let saved = WiltedMacModel.loadAutomationSettings(from: model.preferences)
        let savedValue = WiltedMacControlAppSettings.value(key, saved)
        guard savedValue == expected,
              WiltedMacControlAppSettings.value(key, model.automationSettings) == expected else { return nil }
        return savedValue
    }

    private func setTranscription(_ raw: String, confirm: Bool) async -> WiltedMacControlResponse {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ["cloud", "mac", "parakeet", "cohere"].contains(text) else {
            return .error(.badRequest, "transcription takes cloud, mac, parakeet or cohere.")
        }
        let before = model.automationSettings
        let currentName = WiltedMacControlAppSettings.value(.transcription, before)
        if text == "cloud", !before.transcriptionModel.isCloud, !confirm {
            return .error(
                .needsConfirm,
                "Confirm switching transcription from \(currentName) to cloud. Google Cloud transcription costs money.")
        }
        switch text {
        case "cloud": await model.selectTranscriptionModel(.cloud, managedAssets: managedAssetsForTesting)
        case "mac":
            if before.transcriptionModel.isCloud { await model.selectOnThisMac(managedAssets: managedAssetsForTesting) }
        case "parakeet":
            await model.selectTranscriptionModel(.parakeet, managedAssets: managedAssetsForTesting)
        default:
            await model.selectTranscriptionModel(.cohere2BQ4, managedAssets: managedAssetsForTesting)
        }
        let saved = WiltedMacModel.loadAutomationSettings(from: model.preferences).transcriptionModel
        let savedName = WiltedMacControlAppSettings.value(.transcription, model.automationSettings)
        let matches: Bool
        switch text {
        case "cloud": matches = saved == .cloud
        case "mac": matches = !saved.isCloud
        case "parakeet": matches = saved == .parakeet
        default: matches = saved == .cohere2BQ4
        }
        guard matches, saved == model.automationSettings.transcriptionModel else {
            let reason = switch text {
            case "cloud": "Google Cloud is not set up"
            case "cohere": "Cohere 2B Q4 is not installed"
            default: "The choice could not be saved"
            }
            return .error(.failed, "\(reason), so transcription stays on \(currentName).")
        }
        return .ok("transcription set to \(savedName).")
    }

    private func setCloudLimit(
        _ setting: WiltedMacControlAppKey, _ raw: String, confirm: Bool
    ) -> WiltedMacControlResponse {
        let requested: Double
        do {
            requested = try WiltedMacControlAppSettings.parseMoney(raw)
        } catch let refusal as WiltedMacControlRefusal {
            return .error(.badRequest, refusal.message)
        } catch {
            return .error(.badRequest, "Could not read that value.")
        }
        let before = model.automationSettings
        let isWindow = setting == .cloudWindowLimit
        let current = isWindow ? before.cloudWindowCapUSD : before.cloudRollingCapUSD
        let name = isWindow ? "per window" : "per 30 days"
        if requested > current, !confirm {
            return .error(
                .needsConfirm,
                "Confirm raising the Cloud limit \(name) from \(WiltedCloudSpendRefusal.money(current)) "
                    + "to \(WiltedCloudSpendRefusal.money(requested)).")
        }
        if isWindow { model.setCloudCaps(windowUSD: requested) } else { model.setCloudCaps(rollingUSD: requested) }
        guard let confirmed = savedAppValue(setting, expected: WiltedMacControlAppSettings.moneyText(requested)) else {
            return .error(.failed, "Could not save the Cloud limit \(name).")
        }
        return .ok("\(setting.rawValue) set to \(confirmed).")
    }
}
#endif

import Foundation
import WiltedDomain
import WiltedLibrary

extension LibraryAppModel {
    var cloudPreparationSettingsSummary: CloudPreparationSettingsSummary {
        guard !accountQuarantined else {
            return CloudPreparationSettingsSummary(
                phase: .blocked,
                reason: "The phone's account changed, so preparation status is hidden until review."
            )
        }
        guard cloudState.isInjected else {
            return CloudPreparationSettingsSummary(
                phase: .unavailable,
                reason: "Cloud setup is unavailable on this phone."
            )
        }
        let feedName: String? = {
            guard cloudCatalogIsCurrent,
                  let rawID = cloudState.catalog?.scope.feedID,
                  let feedID = try? ItemID(rawValue: rawID) else { return nil }
            return decisionContent.sources[feedID]?.title ?? "Selected podcast"
        }()
        if cloudState.refreshing {
            return CloudPreparationSettingsSummary(phase: .checking, feedName: feedName)
        }
        guard cloudCatalogIsCurrent,
              let binding = cloudState.ownerBinding,
              cloudState.livePreparationSettingsScope == binding.scope else {
            return CloudPreparationSettingsSummary(
                phase: .cloudUnverified, feedName: feedName,
                reason: canRefreshCloudPreparationSettings
                    ? "Cached feed data cannot confirm its current owner. Refresh cloud status or review it on the Mac."
                    : "The phone cannot verify this feed. Review its current owner in Settings on the Mac."
            )
        }
        return CloudPreparationSettingsSummary(
            phase: .cloudConnected, feedName: feedName,
            reason: "To change preparation ownership, use Settings on the Mac."
        )
    }

    var canRefreshCloudPreparationSettings: Bool {
        guard !accountQuarantined, let owner = outboxState.ownerToken,
              let delivery = cloudState.delivery,
              let binding = cloudState.ownerBinding,
              cloudState.isBound(to: owner, delivery: delivery) else { return false }
        return binding.scope == delivery.scope
    }

    func refreshCloudPreparationSettings() async {
        guard canRefreshCloudPreparationSettings else { return }
        await refreshCloudLarder()
    }
}

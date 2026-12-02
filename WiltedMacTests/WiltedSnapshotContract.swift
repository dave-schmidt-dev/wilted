import AppKit
import SwiftUI
import XCTest
@testable import WiltedMac
import WiltedDomain
import WiltedProducer

enum WiltedSnapshotContract {
    static let stateCount = WiltedPreviewState.allCases.count
    /// State cards render identically at every text size and motion setting, so only the appearance
    /// pair at standard size and full motion is recorded; the full matrix stays a model-level contract.
    static let renderedVariants = WiltedVisualVariant.matrix.filter { $0.dynamicType == .standard && !$0.reduceMotion }
    static let variantCount = renderedVariants.count
    static let shellCount = 78
    static let expectedPixelBaselineCount = stateCount * variantCount + shellCount

    static var recordMode: Bool {
        ProcessInfo.processInfo.environment["WILTED_RECORD_SNAPSHOTS"] == "1"
    }

    static var forceRecordMode: Bool {
        ProcessInfo.processInfo.environment["WILTED_FORCE_RECORD_SNAPSHOTS"] == "1"
    }

    static func stateName(state: WiltedPreviewState, variant: WiltedVisualVariant) -> String {
        "state-\(state.id)-\(variant.id)"
    }

    static func shellName(kind: String, appearance: WiltedAppearance) -> String {
        "mac-shell-\(kind)-\(appearance.rawValue)"
    }
}

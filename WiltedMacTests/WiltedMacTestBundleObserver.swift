import Foundation
import XCTest
@testable import WiltedMac

/// Drains the bundle while managed roots remain owned until the host is terminal.
@MainActor
final class WiltedMacTestBundleObserver: NSObject, @preconcurrency XCTestObservation {
    override init() {
        super.init()
        // The reference images show scroll bars. Without a mouse connected macOS
        // hides them, which moves every scrolled layout, so this process asks for
        // them. AppKit reads the setting only once, before the first test runs.
        var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments["AppleShowScrollBars"] = "Always"
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        XCTestObservationCenter.shared.addTestObserver(self)
    }

    func testBundleDidFinish(_ testBundle: Bundle) {
        let stateDirectory = WiltedMacModel.testHostStateDirectory
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: stateDirectory.path) else { return }

        do {
            try WiltedMacTestTemporaryState.dispose(root: stateDirectory)
        } catch {
            XCTFail("Could not dispose XCTest host root: \(error)")
        }
    }
}

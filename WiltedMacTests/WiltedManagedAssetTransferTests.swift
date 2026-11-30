import Foundation
import XCTest
@testable import WiltedMac

final class WiltedManagedAssetTransferTests: XCTestCase {
    func testAlreadyCancelledTransferReportsCancellationBeforeNetworkOrDiskWork() async {
        let artifact = WiltedManagedAssets.pinnedArtifacts[0]
        let destination = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await URLSessionWiltedAssetTransfer().transfer(artifact, from: nil, to: destination) { _ in
                XCTFail("A cancelled download must not publish progress.")
            }
        }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation.")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }
}

import Foundation
import WiltedLibrary
@testable import WiltedMac

extension WiltedMacMediaService {
    /// What the poller does with an acknowledgment, minus the ledger: accept it, then run the sweep.
    func deliver(_ ack: LibraryIntent) async throws {
        try accept(ack)
        await scheduleSweep().value
    }
}

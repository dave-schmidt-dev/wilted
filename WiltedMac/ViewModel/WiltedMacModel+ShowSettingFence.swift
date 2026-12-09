import Foundation
import WiltedLibrary

#if canImport(WiltedProducer)
extension WiltedMacModel {
    /// Fences a Mac-local show-setting edit to the owner and sync session running now. Owner and
    /// generation are read from the model's current sync session at every check, so an account
    /// change or a sync restart makes the edit throw `superseded` instead of writing.
    func showSettingFence(owner: String) async throws -> WiltedMacShowSettingCommandFence {
        let fence = try await WiltedMacShowSettingCommandFence.capture(source: { [weak self] in
            await self?.showSettingSession(owner: owner) ?? .init(owner: nil, generation: 0, identity: nil)
        })
        // The edit read `owner` before this capture; if the live session already moved to another
        // owner, the store would write under `owner` while the fence validates the new one.
        guard fence.owner == owner else { throw LibraryTransportError.superseded }
        return fence
    }

    /// The owner, generation and sync session running now. With no sync running the owner is the
    /// one given and the identity is nil, so a command that began under a session no longer matches.
    /// The generation read suspends; if the session or its owner changed meanwhile, the reading is
    /// marked superseded rather than returned as current.
    /// - Parameter generation: reads the controller's operation generation (a seam for tests).
    func showSettingSession(
        owner: String?,
        generation: ((WiltedMacLibrarySyncController) async -> UInt64)? = nil
    ) async -> WiltedMacShowSettingCommandFence.Session {
        guard let controller = librarySyncController else {
            return .init(owner: owner, generation: 0, identity: nil)
        }
        let liveOwner = controller.account == nil ? owner : controller.account?.approvedPublicationOwner
        let read = if let generation { await generation(controller) } else { await controller.publisher.currentOperationGeneration() }
        let unchanged = librarySyncController === controller
            && (controller.account == nil ? owner : controller.account?.approvedPublicationOwner) == liveOwner
        return .init(owner: liveOwner, generation: read, identity: ObjectIdentifier(controller), isSuperseded: !unchanged)
    }
}
#endif

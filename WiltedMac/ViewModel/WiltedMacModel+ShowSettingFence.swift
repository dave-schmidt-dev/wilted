import Foundation

#if canImport(WiltedProducer)
extension WiltedMacModel {
    /// Fences a Mac-local show-setting edit to the owner and sync session running now. Owner and
    /// generation are read from the model's current sync session at every check, so an account
    /// change or a sync restart makes the edit throw `superseded` instead of writing.
    func showSettingFence(owner: String) async throws -> WiltedMacShowSettingCommandFence {
        try await .capture(source: { [weak self] in
            await self?.showSettingSession(owner: owner) ?? .init(owner: nil, generation: 0, identity: nil)
        })
    }

    private func showSettingSession(owner: String) async -> WiltedMacShowSettingCommandFence.Session {
        guard let controller = librarySyncController else {
            return .init(owner: owner, generation: 0, identity: nil)
        }
        let liveOwner = controller.account == nil ? owner : controller.account?.approvedPublicationOwner
        return .init(
            owner: liveOwner, generation: await controller.publisher.currentOperationGeneration(),
            identity: ObjectIdentifier(controller))
    }
}
#endif

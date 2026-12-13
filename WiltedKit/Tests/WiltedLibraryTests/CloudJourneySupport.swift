import Foundation
@testable import WiltedLibrary

enum CloudJourneyReturnError: Error {
    case acknowledgementLost
}

/// Drops one finishReturn response only after the signed server accepted it.
actor CloudJourneyLostReturnAcknowledgement: PreparationAuthorityTransport {
    private let session: CloudSession
    private var didLoseAcknowledgement = false

    init(session: CloudSession) { self.session = session }

    func send(_ request: PreparationAuthorityRequest) async throws -> PreparationAuthorityReply {
        let reply = try await session.send(request)
        if request.operation == .finishReturn && reply.accepted && !didLoseAcknowledgement {
            didLoseAcknowledgement = true
            throw CloudJourneyReturnError.acknowledgementLost
        }
        return reply
    }

    func lostAcknowledgement() -> Bool { didLoseAcknowledgement }
}

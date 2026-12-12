import Foundation
import WiltedDomain

/// Typed client for the owner-scoped catalog, media, listener-intent and receipt routes.
public struct CloudLibraryClient: Sendable {
    public static let pageSize = 50
    private let session: CloudSession

    public init(session: CloudSession) { self.session = session }

    func catalogPage(scope: PreparationAuthorityScope, afterSequence: Int64,
                     snapshotSequence: Int64?, afterEpisodeID: String?) async throws -> CloudCatalogPage {
        let body: Data
        do {
            body = try CloudWireEncoding.encode(CloudCatalogRequest(
                scope: scope, afterSequence: afterSequence, pageSize: Self.pageSize,
                snapshotSequence: snapshotSequence, afterEpisodeID: afterEpisodeID
            ))
        } catch { throw CloudSessionError.rejectedOperation }
        let response = try await session.exchange(scope: scope, route: "/v1/catalog", body: body)
        guard response.status == 200 else { throw CloudSessionError.rejectedStatus(response.status) }
        guard response.body.count <= 2_000_000 else { throw CloudSessionError.responseTooLarge }
        do { return try JSONDecoder().decode(CloudCatalogPage.self, from: response.body) }
        catch { throw CloudSessionError.invalidResponse }
    }

    func mediaRange(scope: PreparationAuthorityScope, entryID: ItemID,
                    descriptor: CloudRevisionDescriptor, start: Int64, end: Int64,
                    allowIdentityRefresh: Bool) async throws -> CloudMediaRangeResponse {
        guard start >= 0, end >= start, end < descriptor.byteCount,
              end - start < 1_048_576 else { throw CloudMediaError.invalidDescriptor }
        let range = "bytes=\(start)-\(end)"
        let body: Data
        do {
            body = try CloudWireEncoding.encode(CloudMediaRequest(
                scope: scope, episodeID: entryID.rawValue,
                revisionID: descriptor.revisionID.rawValue,
                manifestSHA256: descriptor.manifestSHA256, sha256: descriptor.sha256,
                byteCount: descriptor.byteCount, generation: descriptor.generation, etag: descriptor.etag
            ))
        } catch { throw CloudMediaError.invalidDescriptor }
        let response = try await session.exchange(scope: scope, route: "/v1/media", body: body,
                                                  byteRange: range,
                                                  allowIdentityRefresh: allowIdentityRefresh)
        guard response.status == 206 else { throw CloudSessionError.rejectedStatus(response.status) }
        let expectedLength = end - start + 1
        guard Int64(response.body.count) == expectedLength,
              response.header(named: "content-length") == String(expectedLength),
              response.header(named: "content-range") == "bytes \(start)-\(end)/\(descriptor.byteCount)",
              response.header(named: "etag") == descriptor.etag,
              response.header(named: "content-type") == descriptor.mediaType,
              response.header(named: "x-wilted-episode-id") == entryID.rawValue,
              response.header(named: "x-wilted-revision-id") == descriptor.revisionID.rawValue,
              response.header(named: "x-wilted-manifest-sha256") == descriptor.manifestSHA256,
              response.header(named: "x-wilted-sha256") == descriptor.sha256,
              response.header(named: "x-wilted-generation") == String(descriptor.generation) else {
            throw CloudMediaError.invalidRangeResponse
        }
        return CloudMediaRangeResponse(data: response.body, identityRefreshUsed: response.identityRefreshUsed)
    }

    func submit(_ intent: CloudListenerIntent, using scope: PreparationAuthorityScope) async throws -> CloudIntentReceipt {
        guard intent.scope == scope else { throw CloudSessionError.rejectedOperation }
        let body: Data
        do { body = try CloudWireEncoding.encode(intent) }
        catch { throw CloudSessionError.rejectedOperation }
        let response = try await session.exchange(scope: scope, route: "/v1/intents", body: body)
        guard response.status == 200 else { throw CloudSessionError.rejectedStatus(response.status) }
        guard response.body.count <= 65_536 else { throw CloudSessionError.responseTooLarge }
        do {
            let reply = try JSONDecoder().decode(CloudIntentReply.self, from: response.body)
            guard reply.protocolVersion == PreparationAuthorityScope.currentProtocolVersion,
                  reply.accepted,
                  reply.receipt.operationID == intent.operationID,
                  reply.receipt.entryID == intent.entryID,
                  reply.receipt.revisionID == intent.revisionID,
                  reply.receipt.kind == intent.kind,
                  reply.receipt.expectedEpoch == intent.expectedEpoch else {
                throw CloudSessionError.invalidResponse
            }
            return reply.receipt
        } catch let error as CloudSessionError {
            throw error
        } catch { throw CloudSessionError.invalidResponse }
    }

    func receipts(scope: PreparationAuthorityScope, afterSequence: Int64) async throws -> CloudReceiptPage {
        let body: Data
        do {
            body = try CloudWireEncoding.encode(CloudReceiptsRequest(
                scope: scope, afterSequence: afterSequence, pageSize: Self.pageSize
            ))
        } catch { throw CloudSessionError.rejectedOperation }
        let response = try await session.exchange(scope: scope, route: "/v1/receipts", body: body)
        guard response.status == 200 else { throw CloudSessionError.rejectedStatus(response.status) }
        guard response.body.count <= 1_000_000 else { throw CloudSessionError.responseTooLarge }
        do {
            let page = try JSONDecoder().decode(CloudReceiptPage.self, from: response.body)
            guard page.protocolVersion == PreparationAuthorityScope.currentProtocolVersion,
                  page.highWater >= afterSequence,
                  page.nextCursor >= afterSequence, page.nextCursor <= page.highWater,
                  page.receipts.count <= Self.pageSize,
                  page.complete || !page.receipts.isEmpty,
                  page.receipts.allSatisfy({ $0.serverSequence <= page.nextCursor }) else {
                throw CloudSessionError.invalidResponse
            }
            return page
        } catch let error as CloudSessionError {
            throw error
        } catch { throw CloudSessionError.invalidResponse }
    }
}

private struct CloudCatalogRequest: Encodable {
    let scope: PreparationAuthorityScope
    let afterSequence: Int64
    let pageSize: Int
    let snapshotSequence: Int64?
    let afterEpisodeID: String?

    private enum CodingKeys: String, CodingKey { case scope, afterSequence, pageSize, snapshotSequence, afterEpisodeID }
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(scope, forKey: .scope)
        try values.encode(afterSequence, forKey: .afterSequence)
        try values.encode(pageSize, forKey: .pageSize)
        if let snapshotSequence { try values.encode(snapshotSequence, forKey: .snapshotSequence) }
        else { try values.encodeNil(forKey: .snapshotSequence) }
        if let afterEpisodeID { try values.encode(afterEpisodeID, forKey: .afterEpisodeID) }
        else { try values.encodeNil(forKey: .afterEpisodeID) }
    }
}

private struct CloudMediaRequest: Encodable {
    let scope: PreparationAuthorityScope
    let episodeID: String
    let revisionID: String
    let manifestSHA256: String
    let sha256: String
    let byteCount: Int64
    let generation: Int64
    let etag: String
}

private struct CloudReceiptsRequest: Encodable {
    let scope: PreparationAuthorityScope
    let afterSequence: Int64
    let pageSize: Int
}

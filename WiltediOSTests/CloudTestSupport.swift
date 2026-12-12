import Foundation
import WiltedLibrary

struct LibraryCloudNoopKeyStore: CloudDeviceKeyStore {
    let deviceID = "phone-fixture"
    func publicKey() throws -> Data { Data(repeating: 0, count: 32) }
    func sign(_ message: Data) throws -> Data { Data(repeating: 0, count: 64) }
}

struct LibraryCloudNoIdentityStore: CloudIdentityTokenStore {
    func loadIdentityToken() throws -> String? { nil }
}

actor LibraryCloudCountingTransport: CloudRequestTransport {
    private(set) var requests = 0

    func send(_ request: CloudHTTPRequest) async throws -> CloudHTTPResponse {
        requests += 1
        return CloudHTTPResponse(status: 503, body: Data())
    }
}

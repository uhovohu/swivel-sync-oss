import Foundation
import Testing
@testable import SwivelCore

@Suite("Local OAuth")
struct LocalLoginTests {
    private let plain = Data(#"{"access_token":"access-for-test","refresh_token":"refresh-for-test","expiry":"2026-11-22T12:00:00Z"}"#.utf8)

    @Test func plainJSON() throws {
        let credential = try LocalOAuthCredential.decode(plain)
        #expect(credential.access.value == "access-for-test")
        #expect(credential.refreshToken == "refresh-for-test")
        #expect(credential.access.expiry == ISO8601DateFormatter().date(from: "2026-11-22T12:00:00Z"))
    }

    @Test func goKeyringBase64WithGoTimestamp() throws {
        let json = Data(#"{"access_token":"access-for-test","refresh_token":"refresh-for-test","expiry":"2026-11-22T20:00:00.125123456+08:00"}"#.utf8)
        let wrapped = Data(("go-keyring-base64:" + json.base64EncodedString()).utf8)
        let credential = try LocalOAuthCredential.decode(wrapped)
        let base = try #require(ISO8601DateFormatter().date(from: "2026-11-22T12:00:00Z"))
        let expiry = try #require(credential.access.expiry)
        #expect(credential.access.value == "access-for-test")
        #expect(credential.refreshToken == "refresh-for-test")
        #expect(abs(expiry.timeIntervalSince(base) - 0.125) < 0.001)
    }

    @Test func agyEnvelope() throws {
        let json = Data(#"{"token":{"access_token":"access-for-test","token_type":"Bearer","refresh_token":"refresh-for-test","expiry":"2026-11-22T21:03:18.244168+08:00","expires_in":3599},"auth_method":"consumer","id_token_email":"person@example.com"}"#.utf8)
        let credential = try LocalOAuthCredential.decode(Data(("go-keyring-base64:" + json.base64EncodedString()).utf8))
        #expect(credential.access.value == "access-for-test")
        #expect(credential.refreshToken == "refresh-for-test")
        #expect(credential.email == "person@example.com")
        #expect(credential.access.expiry != nil)
    }

    @Test func invalidCredential() {
        #expect(throws: (any Error).self) {
            try LocalOAuthCredential.decode(Data("go-keyring-base64:???".utf8))
        }
        #expect(throws: (any Error).self) {
            try LocalOAuthCredential.decode(Data(#"{"access_token":"access-for-test","refresh_token":""}"#.utf8))
        }
    }

    @Test func expiredOrNearExpiry() {
        let now = Date(timeIntervalSince1970: 1_000)
        for seconds in [-1.0, 0, 59, 60, 61] {
            let token = LocalAccessToken(value: "token-for-test", expiry: now.addingTimeInterval(seconds))
            #expect(token.needsRefresh(at: now) == (seconds <= 60))
        }
        #expect(LocalAccessToken(value: "token-for-test", expiry: nil).needsRefresh(at: now))
    }

    @Test func preparesProject() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LocalPreparationURLProtocol.self]
        let client = CPAQuotaClient(session: URLSession(configuration: configuration))
        let login = try #require(LocalLogin.registry.first)
        let file = CPAAuthFile(id: login.id, kind: login.kind, email: "", authIndex: "")
        let prepared = try await login.prepare(file, "token-for-test", client)
        #expect(prepared.projectID == "fixture-project")
    }

    @Test func agyHomesAreFoldersWithTheirOwnKeychain() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("agy-homes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["work", "alt"] {
            let keychains = root.appendingPathComponent("\(name)/Library/Keychains")
            try FileManager.default.createDirectory(at: keychains, withIntermediateDirectories: true)
            try Data().write(to: keychains.appendingPathComponent("login.keychain-db"))
        }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("stray"), withIntermediateDirectories: true)
        #expect(LocalLogin.agyHomes(in: root).map(\.name) == ["alt", "work"])
        #expect(LocalLogin.agyHomes(in: root.appendingPathComponent("missing")).isEmpty)
    }
}

private final class LocalPreparationURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let authorization = request.value(forHTTPHeaderField: "Authorization"),
              authorization == "Bearer token-for-test" else {
            client?.urlProtocol(self, didFailWithError: URLError(.userAuthenticationRequired))
            return
        }
        let status: Int
        let body: String
        switch (request.httpMethod, url.absoluteString) {
        case ("POST", "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist"):
            (status, body) = (200, #"{"cloudaicompanionProject":"fixture-project"}"#)
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

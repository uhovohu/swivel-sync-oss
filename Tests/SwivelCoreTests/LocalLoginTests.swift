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
        let login = LocalLogin(id: "agy:test", name: "Test", kind: "antigravity",
                               isPresent: { true }, read: { throw URLError(.fileDoesNotExist) })
        let prepared = try await login.prepare(token: "token-for-test", client: client)
        #expect(prepared.projectID == "fixture-project")
        #expect(prepared.planType == "Ultra")
    }

    @Test func agyPlanPrefersPaidTier() {
        let reply: [String: Any] = [
            "paidTier": ["id": "g1-pro-tier", "name": "Google AI Pro"],
            "currentTier": ["id": "g1-ultra-tier", "name": "Google AI Ultra"]
        ]
        #expect(LocalLogin.agyPlan(reply) == "Pro")
    }

    @Test func agyPlanMapsKnownTiers() {
        #expect(LocalLogin.agyPlan(["currentTier": ["id": "g1-ultra-tier", "name": "Google AI Ultra"]]) == "Ultra")
        #expect(LocalLogin.agyPlan(["currentTier": ["id": "custom", "name": "Google AI Pro"]]) == "Pro")
        #expect(LocalLogin.agyPlan(["currentTier": ["id": "free-tier", "name": "Google AI"]]) == "Free")
    }

    @Test func agyPlanUsesUnknownTierName() {
        #expect(LocalLogin.agyPlan(["currentTier": ["id": "standard-tier", "name": "Google AI Standard"]]) == "Standard")
        #expect(LocalLogin.agyPlan(["currentTier": ["id": "custom-tier", "name": "Custom Plan"]]) == "Custom Plan")
    }

    @Test func agyPlanHandlesMissingFields() {
        #expect(LocalLogin.agyPlan([:]) == nil)
        #expect(LocalLogin.agyPlan(["currentTier": ["id": "standard-tier"]]) == nil)
        #expect(LocalLogin.agyPlan(["currentTier": ["name": "Google AI Ultra"]]) == "Ultra")
        #expect(LocalLogin.agyPlan([
            "paidTier": ["id": "standard-tier"],
            "currentTier": ["id": "g1-pro-tier", "name": "Google AI Pro"]
        ]) == "Pro")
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

    @Test func agyHomesAlsoCountFoldersWithOnlyTheLoginFile() throws {
        let root = temporaryHome()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeLoginFile(home: root.appendingPathComponent("filed"), envelope("file@example.com"))
        let keychains = root.appendingPathComponent("chained/Library/Keychains")
        try FileManager.default.createDirectory(at: keychains, withIntermediateDirectories: true)
        try Data().write(to: keychains.appendingPathComponent("login.keychain-db"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("stray/.gemini"), withIntermediateDirectories: true)
        #expect(LocalLogin.agyHomes(in: root).map(\.name) == ["chained", "filed"])
    }

    @Test func loginFileWinsWithoutTouchingTheKeychain() throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try writeLoginFile(home: home, envelope("file@example.com"))
        let keychain = FakeKeychain(data: Data(("go-keyring-base64:" + envelope("keychain@example.com").base64EncodedString()).utf8))
        let source = AgyLoginSource(home: home, keychain: keychain)
        #expect(source.isPresent())
        #expect(try source.read().email == "file@example.com")
        #expect(keychain.calls == 0)
    }

    @Test func keychainStillReadWithoutTheFile() throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let keychain = FakeKeychain(data: Data(("go-keyring-base64:" + envelope("keychain@example.com").base64EncodedString()).utf8))
        let source = AgyLoginSource(home: home, keychain: keychain)
        #expect(source.isPresent())
        #expect(try source.read().email == "keychain@example.com")
        #expect(!AgyLoginSource(home: home, keychain: FakeKeychain(data: nil)).isPresent())
    }

    @Test func brokenLoginFileIsAnErrorNotAFallback() throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try writeLoginFile(home: home, Data("{not json".utf8))
        let keychain = FakeKeychain(data: Data(("go-keyring-base64:" + envelope("keychain@example.com").base64EncodedString()).utf8))
        let source = AgyLoginSource(home: home, keychain: keychain)
        #expect(source.isPresent())
        let error = #expect(throws: (any Error).self) { try source.read() }
        #expect(error?.localizedDescription.contains("登录文件格式不正确") == true)
        #expect(keychain.calls == 0)
    }

    @Test func subaccountDiscoveryReadsEmail() {
        let subaccount = LoginCallCounter()
        let login = LocalLogin(id: "agy:work", name: "Work", kind: "antigravity",
                               isPresent: { subaccount.present() }, read: { try subaccount.read(email: "work@example.com") })

        let detected = LocalLoginDiscovery.detect([login])
        #expect(detected["agy:work"]! == "work@example.com")
        #expect(subaccount.readCalls == 1)
    }

    @Test @MainActor func loadingDropsMainLoginSelectionAndRecord() throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = ProfileManager(
            home: home,
            keychainReader: { "test-key" },
            claudeApp: ClaudeAppHooks(isRunning: { false }, quitAndWait: { _ in true }, launch: {})
        )
        let main = LocalLoginSelection(id: "agy", name: "main@example.com", kind: "antigravity")
        let work = LocalLoginSelection(id: "agy:work", name: "work@example.com", kind: "antigravity")
        try manager.saveLocalLogins([main, work])
        let recordsURL = home.appendingPathComponent("Library/Application Support/Swivel/quota-records.json")
        let records = QuotaRecordStore(url: recordsURL)
        records.update("local/agy") { $0.plan = "Pro" }
        records.update("local/agy:work") { $0.plan = "Ultra" }
        let login = LocalLogin(id: work.id, name: "Work", kind: work.kind,
                               isPresent: { true }, read: { throw URLError(.fileDoesNotExist) })

        let store = LocalQuotaStore(manager: manager, records: records, logins: [login])

        #expect(store.selections.map(\.id) == [work.id])
        #expect(manager.localLogins().map(\.id) == [work.id])
        #expect(records.record("local/agy") == nil)
        #expect(records.record("local/agy:work")?.plan == "Ultra")
        let reloaded = QuotaRecordStore(url: recordsURL)
        #expect(reloaded.record("local/agy") == nil)
        #expect(reloaded.record("local/agy:work")?.plan == "Ultra")
    }

    private func temporaryHome() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("agy-home-\(UUID().uuidString)")
    }

    private func envelope(_ email: String) -> Data {
        Data(#"{"token":{"access_token":"access-for-test","token_type":"Bearer","refresh_token":"refresh-for-test","expiry":"2026-11-22T21:03:18.244168+08:00","expires_in":3599},"auth_method":"consumer","id_token_email":"\#(email)"}"#.utf8)
    }

    private func writeLoginFile(home: URL, _ data: Data) throws {
        let file = home.appendingPathComponent(AgyLoginSource.filePath)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
    }
}

private final class LoginCallCounter: @unchecked Sendable {
    private(set) var presentCalls = 0
    private(set) var readCalls = 0

    func present() -> Bool {
        presentCalls += 1
        return true
    }

    func read(email: String) throws -> LocalOAuthCredential {
        readCalls += 1
        let data = Data(#"{"access_token":"access-for-test","refresh_token":"refresh-for-test"}"#.utf8)
        var credential = try LocalOAuthCredential.decode(data)
        credential.email = email
        return credential
    }
}

/// Stands in for a keychain item and counts every access.
private final class FakeKeychain: LocalCredentialSource, @unchecked Sendable {
    let data: Data?
    private(set) var calls = 0
    init(data: Data?) { self.data = data }

    func isPresent() -> Bool { calls += 1; return data != nil }
    func read() throws -> Data {
        calls += 1
        guard let data else { throw URLError(.fileDoesNotExist) }
        return data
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
            (status, body) = (200, #"{"cloudaicompanionProject":"fixture-project","paidTier":{"id":"g1-ultra-tier","name":"Google AI Ultra"}}"#)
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

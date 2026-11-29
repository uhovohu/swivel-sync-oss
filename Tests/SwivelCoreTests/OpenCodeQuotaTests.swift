import Foundation
import Testing
@testable import SwivelCore

@Suite("OpenCode Go quota")
struct OpenCodeQuotaTests {
    @Test func parsesThreeSubscriptionWindows() async throws {
        let result = await balance(secret: "valid")
        let formatter = ISO8601DateFormatter()
        let rolling = try #require(formatter.date(from: "2026-11-29T15:00:00Z"))
        let weekly = try #require(formatter.date(from: "2026-12-06T12:00:00Z"))
        let monthly = try #require(formatter.date(from: "2026-12-29T12:00:00Z"))

        #expect(result.error == nil)
        #expect(result.balance == nil)
        #expect(result.cooldowns.isEmpty)
        #expect(result.subscriptionWindows == [
            CPAQuotaBucket(window: "5h", remainingFraction: 0.75, resetTime: rolling),
            CPAQuotaBucket(window: "7d", remainingFraction: 0.5, resetTime: weekly),
            CPAQuotaBucket(window: "1M", remainingFraction: 1, resetTime: monthly)
        ])
    }

    @Test func rateLimitedWindowCreatesCooldown() async throws {
        let result = await balance(secret: "limited")
        #expect(result.error == nil)
        #expect(result.subscriptionWindows.count == 3)
        let rolling = try #require(result.subscriptionWindows.first)
        let reset = try #require(rolling.resetTime)
        #expect(rolling.remainingFraction == 0)
        #expect(result.cooldowns == [CPACooldown(model: "5h", until: reset)])
    }

    @Test(arguments: [
        ("invalid", "密钥无效"),
        ("no-entitlement", "没有 Go 订阅，或密钥不在覆盖范围")
    ])
    func mapsHTTPFailures(_ secret: String, _ message: String) async {
        let result = await balance(secret: secret)
        #expect(result.error == message)
        #expect(result.subscriptionWindows.isEmpty)
        #expect(result.cooldowns.isEmpty)
    }

    private func balance(secret: String) async -> APIBalance {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OpenCodeURLProtocol.self]
        let client = CPAQuotaClient(session: URLSession(configuration: configuration))
        let source = APISource(id: "go", kind: .opencode, name: "OpenCode Go")
        return await client.fetchAPI(source: source, secret: secret, cpaSources: [], now: Date())
    }
}

private final class OpenCodeURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        #expect(url.absoluteString == "https://opencode.ai/inference/go/v1/usage")
        #expect(request.httpMethod == "GET")
        let status: Int
        let body: String
        let authorization = request.value(forHTTPHeaderField: "Authorization")
        switch authorization {
        case "Bearer invalid":
            status = 401
            body = "{}"
        case "Bearer no-entitlement":
            status = 403
            body = "{}"
        case "Bearer valid", "Bearer limited":
            status = 200
            let limited = authorization == "Bearer limited"
            body = """
            {"usage":{
              "rolling":{"status":"\(limited ? "rate-limited" : "ok")","percent":\(limited ? 100 : 25),"resetsAt":"2026-11-29T15:00:00Z"},
              "weekly":{"status":"ok","percent":50,"resetsAt":"2026-12-06T12:00:00Z"},
              "monthly":{"status":"ok","percent":0,"resetsAt":"2026-12-29T12:00:00Z"}
            }}
            """
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.userAuthenticationRequired))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

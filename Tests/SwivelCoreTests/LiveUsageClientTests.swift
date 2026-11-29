import Foundation
import Testing
@testable import SwivelCore

@Suite("Live usage response validation")
struct LiveUsageResponseValidationTests {
    private let client = LiveUsageClient()

    @Test func normalEmptyQuotaIsSuccessful() throws {
        let payloads: [[String: Any]] = [
            ["five_hour": NSNull(), "seven_day": NSNull()],
            ["five_hour": ["utilization": NSNull(), "resets_at": NSNull()]],
            ["limits": []],
            ["extra_usage": NSNull()],
            ["extra_usage": ["is_enabled": false, "utilization": NSNull()]]
        ]
        for json in payloads {
            let usage = try client.parseUsageResponse(json).get()
            #expect(usage.fiveHour == nil)
            #expect(usage.sevenDay == nil)
            #expect(usage.sevenDayFable == nil)
            #expect(!usage.overageActive)
        }
    }

    @Test func unknownOrErrorPayloadFails() {
        let payloads: [[String: Any]] = [
            [:], ["message": "not a usage payload"],
            ["error": "expired", "five_hour": NSNull()],

        ]
        for json in payloads {
            switch client.parseUsageResponse(json) {
            case .success: Issue.record("Accepted unknown or error payload: \(json)")
            case .failure(let error): #expect(error == .invalidResponse)
            }
        }
    }

    @Test func validQuotaAndLegacyFableAreAccepted() throws {
        let usage = try client.parseUsageResponse([
            "five_hour": ["utilization": 48, "resets_at": "2026-06-12T18:20:00Z"],
            "seven_day": NSNull(),
            "seven_day_fable": ["utilization": 10],
            "extra_usage": ["utilization": 5]
        ]).get()
        #expect(usage.fiveHour?.utilization == 0.48)
        #expect(usage.fiveHour?.resetsAt != nil)
        #expect(usage.sevenDayFable?.utilization == 0.1)
        #expect(usage.overageActive)
    }

    @Test func scopedFableQuotaIsAccepted() throws {
        let usage = try client.parseUsageResponse([
            "limits": [["kind": "weekly_scoped", "percent": 30,
                        "scope": ["model": ["display_name": "Fable"]]]]
        ]).get()
        #expect(usage.sevenDayFable?.utilization == 0.3)
    }

    @Test func missingProfileReportsCookieStoreFailure() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        switch client.fetch(claudeDir: directory, safeStorageKey: "test-only-key") {
        case .success: Issue.record("Accepted a nonexistent cookie store")
        case .failure(let error): #expect(error == .cookieStoreMissing)
        }
    }
}

private final class LiveUsageProtocolState: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []
    private var stops = Set<String>()

    func record(_ request: URLRequest) {
        lock.lock()
        defer { lock.unlock() }
        requests.append(request)
    }

    func stopped(_ path: String) {
        lock.lock()
        defer { lock.unlock() }
        stops.insert(path)
    }

    func requests(for path: String) -> [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests.filter { $0.url?.path == path }
    }

    func didStop(_ path: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stops.contains(path)
    }
}

private final class LiveUsageTestProtocol: URLProtocol, @unchecked Sendable {
    static let state = LiveUsageProtocolState()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.state.record(request)
        let path = request.url!.path
        if path.hasPrefix("/stall/") { return }
        if path.hasPrefix("/network/") {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        if path.hasPrefix("/timeout/") {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        let status = path.hasPrefix("/http/") ? 401 : 200
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                       headerFields: ["Set-Cookie": "sessionKey=server-cookie; Path=/; Secure",
                                                      "Cache-Control": "private, max-age=3600"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .allowed)
        let body = path.hasPrefix("/invalid/") ? "not JSON" : "{\"five_hour\":null,\"seven_day\":null}"
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        Self.state.stopped(request.url!.path)
    }
}

@Suite("Live usage isolated networking")
struct LiveUsageNetworkingTests {
    private func client(waitTimeout: TimeInterval = 1) -> LiveUsageClient {
        LiveUsageClient(protocolClasses: [LiveUsageTestProtocol.self], requestTimeout: 2, waitTimeout: waitTimeout)
    }

    @Test func configurationDisablesCookieAndCacheStorage() {
        let configuration = LiveUsageClient.sessionConfiguration()
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.httpShouldSetCookies == false)
        #expect(configuration.httpCookieAcceptPolicy == .never)
        #expect(configuration.urlCache == nil)
        #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
    }

    @Test func consecutiveAccountsUseOnlyTheirExplicitCookieAndBypassCache() throws {
        let client = client()
        let path = "/success/\(UUID().uuidString)"
        let url = "https://claude.ai\(path)"
        _ = try client.getJSON(url, sessionCookie: "account-one").get()
        _ = try client.getJSON(url, sessionCookie: "account-two").get()
        let requests = LiveUsageTestProtocol.state.requests(for: path)
        #expect(requests.count == 2)
        #expect(requests.map { $0.value(forHTTPHeaderField: "Cookie") } == ["sessionKey=account-one", "sessionKey=account-two"])
        #expect(requests.allSatisfy { !$0.httpShouldHandleCookies })
        #expect(requests.allSatisfy { $0.cachePolicy == .reloadIgnoringLocalCacheData })
    }

    @Test func requestFailuresRetainTheirReasons() {
        let client = client()
        let cases: [(String, LiveUsageError)] = [
            ("http", .http(401)), ("invalid", .invalidResponse),
            ("network", .connection), ("timeout", .timedOut)
        ]
        for (kind, expected) in cases {
            switch client.getJSON("https://claude.ai/\(kind)/\(UUID().uuidString)", sessionCookie: "test") {
            case .success: Issue.record("Accepted failed \(kind) request")
            case .failure(let error): #expect(error == expected)
            }
        }
    }

    @Test func waitTimeoutCancelsOutstandingTask() async throws {
        let client = client(waitTimeout: 0.05)
        let path = "/stall/\(UUID().uuidString)"
        let result = client.getJSON("https://claude.ai\(path)", sessionCookie: "test")
        switch result {
        case .success: Issue.record("Stalled request succeeded")
        case .failure(let error): #expect(error == .timedOut)
        }
        // URLSession delivers cancellation to URLProtocol on its own queue.
        for _ in 0..<100 where !LiveUsageTestProtocol.state.didStop(path) {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        #expect(LiveUsageTestProtocol.state.didStop(path))
        #expect(LiveUsageTestProtocol.state.requests(for: path).count == 1)
    }
}

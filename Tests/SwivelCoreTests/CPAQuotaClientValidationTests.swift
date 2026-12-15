import Foundation
import Testing
@testable import SwivelCore

@Suite("CPAQuotaClient validation")
struct CPAQuotaClientValidationTests {
    private func client() -> CPAQuotaClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CPAValidationURLProtocol.self]
        return CPAQuotaClient(session: URLSession(configuration: configuration))
    }

    private func source(_ host: String) -> CPASource {
        CPASource(id: "fixture", name: "Fixture", baseURL: "https://\(host).invalid")
    }

    private func account(_ kind: String) -> CPAAuthFile {
        CPAAuthFile(id: "fixture.json", kind: kind, email: "", authIndex: "fixture")
    }

    @Test func quickUsesFullBearerEndpointAndParsesAccounts() async throws {
        let source = QuickSource(id: "fixture", name: "Quick", url: "https://quick.invalid/query/?scope=all")
        let result = try await client().fetchQuick(source: source, secret: "fixture")
        let account = try #require(result.accounts.first)
        let buckets = try #require(account.groups.first?.buckets)
        #expect(result.fetchedAt == Date(timeIntervalSince1970: 1795367515))
        #expect(account.id == "1")
        #expect(account.plan == "Plus 试用")
        #expect(account.cooldowns.first?.until == Date(timeIntervalSince1970: 1795367515 + 300))
        #expect(buckets.map(\.window) == ["S", "M"])
        #expect(buckets.map(\.remainingFraction) == [0.75, 1])
        #expect(buckets.map(\.resetTime) == [nil, Date(timeIntervalSince1970: 1796083200)])
        let failed = try #require(result.accounts.last)
        #expect(failed.error == "登录过期")
        #expect(failed.groups.isEmpty)
    }

    @Test func booleanAccountMetadataDoesNotBecomeStrings() throws {
        let json = try #require(JSONSerialization.jsonObject(with: Data(#"""
        {"files":[
          {"name":true,"type":false,"email":true,"auth_index":false,
           "metadata":{"plan_type":true,"chatgpt_account_id":false,"project_id":true,"sub":false}},
          {"name":42,"type":"codex","email":0,"auth_index":1,"metadata":{"project_id":17}}
        ]}
        """#.utf8)) as? [String: Any])
        let accounts = try client().parseAuthFiles(json)
        let malformed = try #require(accounts.first(where: { $0.kind == "unknown" }))
        #expect(malformed.id == "account-0")
        #expect(malformed.email.isEmpty)
        #expect(malformed.authIndex.isEmpty)
        #expect(malformed.planType == nil)
        #expect(malformed.chatgptAccountID == nil)
        #expect(malformed.projectID == nil)
        #expect(malformed.xaiUserID == nil)
        let numeric = try #require(accounts.first(where: { $0.kind == "codex" }))
        #expect(numeric.id == "42")
        #expect(numeric.email == "0")
        #expect(numeric.authIndex == "1")
        #expect(numeric.projectID == "17")
    }

    @Test func parseAuthFilesRecognizesOpenCodeGoAfterXAI() throws {
        let json = try #require(JSONSerialization.jsonObject(with: Data(#"""
        {"files":[
          {"name":"other.json","type":"custom","email":"other@fake.invalid","auth_index":"idx-other"},
          {"name":"Personal.json","type":"opencode-go","label":"Personal","auth_index":"idx-ocgo-1"},
          {"name":"grok.json","type":"xai","email":"grok@fake.invalid","auth_index":"idx-xai"},
          {"name":"Work.json","provider":"opencode-go","email":"Work","auth_index":"idx-ocgo-2"}
        ]}
        """#.utf8)) as? [String: Any])
        let accounts = try client().parseAuthFiles(json)
        #expect(accounts.map(\.kind) == ["xai", "opencode-go", "opencode-go", "custom"])
        let personal = try #require(accounts.first(where: { $0.id == "Personal.json" }))
        #expect(personal.email == "Personal")
        #expect(personal.authIndex == "idx-ocgo-1")
        let work = try #require(accounts.first(where: { $0.id == "Work.json" }))
        #expect(work.email == "Work")
        #expect(work.authIndex == "idx-ocgo-2")
    }

    @Test func openCodeGoPluginQuotaParsesWindowsIncludingRateLimited() async throws {
        let quota = try await client().fetchQuota(
            source: source("opencode-go"), secret: "fixture", file: account("opencode-go"))
        let formatter = ISO8601DateFormatter()
        let rolling = try #require(formatter.date(from: "2026-10-01T00:00:00Z"))
        let weekly = try #require(formatter.date(from: "2026-10-07T00:00:00Z"))
        let monthly = try #require(formatter.date(from: "2026-11-01T00:00:00Z"))

        #expect(quota.plan == "Go")
        #expect(quota.groups == [
            CPAQuotaGroup(name: "OpenCode Go", buckets: [
                CPAQuotaBucket(window: "five_hour", remainingFraction: 0, resetTime: rolling),
                CPAQuotaBucket(window: "weekly", remainingFraction: 0.5, resetTime: weekly),
                CPAQuotaBucket(window: "monthly", remainingFraction: 1, resetTime: monthly)
            ])
        ])
    }

    @Test func openCodeGoPluginQuota404DoesNotTripCPACircuitBreaker() async throws {
        let client = client()
        let source = source("fetch-404")
        do {
            _ = try await client.fetchQuota(source: source, secret: "fixture", file: account("opencode-go"))
            Issue.record("A missing OpenCode Go quota plugin must fail the account query")
        } catch {
            #expect(!CPAQuotaClient.isCPAFailure(error))
            #expect(error.localizedDescription == "暂不支持查询这类账号的额度")
        }
        let codex = try await client.fetchQuota(source: source, secret: "fixture", file: account("codex"))
        #expect(!codex.groups.isEmpty)
    }

    @Test(arguments: ["401", "403", "connection"])
    func openCodeGoPluginQuotaAuthAndConnectionErrorsTripCPACircuitBreaker(_ error: String) async {
        do {
            _ = try await client().fetchQuota(
                source: source("fetch-\(error)"), secret: "fixture", file: account("opencode-go"))
            Issue.record("The fixture must fail at the OpenCode Go quota plugin")
        } catch {
            #expect(CPAQuotaClient.isCPAFailure(error))
        }
    }

    @Test(arguments: ["true", "false"])
    func booleanQuotaFieldsDoNotBecomeNumbersDatesOrPlan(_ value: String) async throws {
        let quota = try await client().fetchQuota(
            source: source("boolean-\(value)"), secret: "fixture", file: account("codex"))
        let bucket = try #require(quota.groups.first?.buckets.first)
        #expect(bucket.remainingFraction == nil)
        #expect(bucket.resetTime == nil)
        #expect(quota.plan == nil)
        #expect(quota.resetCredits == nil)
    }

    @Test(arguments: ["true", "false"])
    func booleanForwardedStatusIsInvalidResponse(_ value: String) async {
        do {
            _ = try await client().fetchQuota(
                source: source("status-\(value)"), secret: "fixture", file: account("codex"))
            Issue.record("A boolean forwarding status must fail parsing")
        } catch {
            #expect(error.localizedDescription == "服务返回的数据格式不正确。")
        }
    }

    @Test func numericAndNumericStringQuotaFieldsStillParse() async throws {
        let quota = try await client().fetchQuota(
            source: source("numeric"), secret: "fixture", file: account("codex"))
        let buckets = try #require(quota.groups.first?.buckets)
        #expect(quota.plan == "42")
        #expect(quota.resetCredits == 1)
        #expect(buckets.count == 2)
        #expect(buckets[0].remainingFraction == 1)
        #expect(buckets[0].resetTime == Date(timeIntervalSince1970: 1))
        #expect(buckets[1].remainingFraction == 0.75)
        #expect(buckets[1].resetTime == Date(timeIntervalSince1970: 1794817800))
    }

    @Test(arguments: ["list", "quota"])
    func optionalPlugin404DoesNotTripCPACircuitBreaker(_ stage: String) async throws {
        let client = client()
        let source = source("\(stage)-404")
        do {
            _ = try await client.fetchQuota(source: source, secret: "fixture", file: account("gemini-web2api"))
            Issue.record("A missing plugin endpoint must fail the account query")
        } catch {
            #expect(!CPAQuotaClient.isCPAFailure(error))
            #expect(error.localizedDescription == "暂不支持查询这类账号的额度")
        }
        let codex = try await client.fetchQuota(source: source, secret: "fixture", file: account("codex"))
        #expect(!codex.groups.isEmpty)
    }

    @Test(arguments: ["list", "quota"], ["401", "403", "connection"])
    func pluginAuthenticationAndConnectionErrorsStillTripCPACircuitBreaker(_ stage: String, _ error: String) async {
        do {
            _ = try await client().fetchQuota(
                source: source("\(stage)-\(error)"), secret: "fixture", file: account("gemini-web2api"))
            Issue.record("The fixture must fail at the requested plugin endpoint")
        } catch {
            #expect(CPAQuotaClient.isCPAFailure(error))
        }
    }

    @Test func missingAccountListStillTripsCPACircuitBreaker() async {
        do {
            _ = try await client().authFiles(source: source("auth-404"), secret: "fixture")
            Issue.record("The fixture must reject the account list")
        } catch {
            #expect(CPAQuotaClient.isCPAFailure(error))
        }
    }

    @Test func missingForwardingEndpointStillTripsCPACircuitBreaker() async {
        do {
            _ = try await client().fetchQuota(
                source: source("forward-404"), secret: "fixture", file: account("codex"))
            Issue.record("The fixture must reject the forwarding endpoint")
        } catch {
            #expect(CPAQuotaClient.isCPAFailure(error))
        }
    }

    private func utcDate(_ year: Int, _ month: Int, _ day: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar.date(from: DateComponents(year: year, month: month, day: day))!
    }

    @Test func exaBalanceSpillsPastMonthlyGrantToPermanentAndResetsNextMonth() {
        let setAt = utcDate(2026, 11, 1)
        let now = utcDate(2026, 12, 15)
        let entries = [
            ExaSpendEntry(ts: utcDate(2026, 11, 5), cost: 12),
            ExaSpendEntry(ts: utcDate(2026, 12, 3), cost: 3)
        ]
        let balance = CPAQuotaClient.exaBalance(entries: entries, setAt: setAt, permanent: 10,
                                                monthlyGrant: 10, now: now)
        #expect(balance == ExaBalance(monthly: 7, permanent: 8))
    }

    @Test func exaBalanceCountsPreSetAtSpendAgainstGrantOnly() {
        let setAt = utcDate(2026, 11, 20)
        let now = utcDate(2026, 11, 30)
        let entries = [
            ExaSpendEntry(ts: utcDate(2026, 11, 10), cost: 8),
            ExaSpendEntry(ts: utcDate(2026, 11, 25), cost: 5)
        ]
        let balance = CPAQuotaClient.exaBalance(entries: entries, setAt: setAt, permanent: 10,
                                                monthlyGrant: 10, now: now)
        #expect(balance == ExaBalance(monthly: 0, permanent: 7))
    }

    @Test func exaBalanceResetsMonthlyWhenANewMonthHasNoSpend() {
        let setAt = utcDate(2026, 11, 1)
        let now = utcDate(2026, 12, 1)
        let entries = [ExaSpendEntry(ts: utcDate(2026, 11, 5), cost: 12)]
        let balance = CPAQuotaClient.exaBalance(entries: entries, setAt: setAt, permanent: 10,
                                                monthlyGrant: 10, now: now)
        #expect(balance == ExaBalance(monthly: 10, permanent: 8))
    }

    @Test func exaSpentEntriesParsesLedgerAndSkipsBadLines() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("exa-ledger-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("exa-spend.jsonl")
        try Data(#"""
        {"ts":"2026-11-30T16:10:37+00:00","cost":0.004}
        {"ts":"2026-11-30T16:11:00Z","cost":0.006}
        not-json
        {"ts":"bad","cost":1}
        {"ts":"2026-11-30T16:12:00+00:00","cost":"0.002"}
        """#.utf8).write(to: url)

        let formatter = ISO8601DateFormatter()
        let entries = CPAQuotaClient.exaSpentEntries(at: url)
        #expect(entries == [
            ExaSpendEntry(ts: formatter.date(from: "2026-11-30T16:10:37+00:00")!, cost: 0.004),
            ExaSpendEntry(ts: formatter.date(from: "2026-11-30T16:11:00+00:00")!, cost: 0.006)
        ])
        #expect(CPAQuotaClient.exaSpentEntries(at: directory.appendingPathComponent("missing.jsonl")).isEmpty)
    }
}

/// All responses are in-memory fixtures; no request can reach the network.
private final class CPAValidationURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let isQuota = url.path.hasSuffix("/quota")
        let isGenericQuota = url.path == "/v8/management/plugins/cpa-opencode-go/quota"
        let isErrorEndpoint = url.path == "/v8/management/credentials"
            || (host.hasPrefix("list-") && url.path.hasSuffix("/plugins"))
            || (host.hasPrefix("quota-") && isQuota && !isGenericQuota)
            || (host.hasPrefix("fetch-") && isGenericQuota)
            || (host.hasPrefix("forward-") && url.path.hasSuffix("/api-call"))
        if isErrorEndpoint && host.contains("connection") {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let status = isErrorEndpoint
            ? ([401, 403, 404].first(where: { host.contains(String($0)) }) ?? 200) : 200
        let body: String
        if isGenericQuota && status == 200 {
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
            let payloadData = Self.bodyData(from: request)
            let payload = payloadData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            #expect(payload?["auth_index"] as? String == "fixture")
            body = #"""
            {"groups":[{"displayName":"OpenCode Go","buckets":[
              {"window":"rolling","remainingFraction":0,"resetTime":"2026-10-01T00:00:00Z"},
              {"window":"weekly","remainingFraction":0.5,"resetTime":"2026-10-07T00:00:00Z"},
              {"window":"monthly","remainingFraction":1,"resetTime":"2026-11-01T00:00:00Z"}
            ]}]}
            """#
        } else if host == "quick.invalid" {
            #expect(url.absoluteString == "https://quick.invalid/query/?scope=all")
            #expect(request.httpMethod == "GET")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
            body = #"""
            {"fetched_at":1795367515,"accounts":[
              {"id":1,"email":"one@fake.invalid","error":"","usage":{
                "session":{"used":25,"limit":100,"percent":null,"resets_at":null,"resume_in_minutes":5},
                "monthly":{"used":1,"limit":600,"percent":0,"resets_at":1796083200},
                "subscription":{"subscription_type":"QUICK_LITE_FREE_TRIAL",
                  "free_trial_metadata":{"status":"ACTIVE","expiry_date":1797957571}}}},
              {"id":2,"email":"two@fake.invalid","error":"登录过期","usage":null}
            ]}
            """#
        } else if url.path.hasSuffix("/plugins") {
            body = #"{"plugins":[{"id":"gemini","quota_provider":"gemini-web2api"},{"id":"cpa-opencode-go","quota_provider":"opencode-go"}]}"#
        } else if host.hasPrefix("boolean-") {
            let value = host.contains("true") ? "true" : "false"
            body = """
            {"status_code":200,"body":{"plan_type":\(value),
            "rate_limit":{"primary_window":{"used_percent":\(value),"reset_at":\(value)}},
            "rate_limit_reset_credits":{"available_count":\(value)}}}
            """
        } else if host.hasPrefix("status-") {
            body = "{\"status_code\":\(host.contains("true") ? "true" : "false"),\"body\":{}}"
        } else {
            body = #"""
            {"status_code":"200","body":{"plan_type":42,
            "rate_limit":{"primary_window":{"used_percent":0,"reset_at":1},
                          "secondary_window":{"used_percent":"25","reset_at":"1794817800"}},
            "rate_limit_reset_credits":{"available_count":1}}}
            """#
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func bodyData(from request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

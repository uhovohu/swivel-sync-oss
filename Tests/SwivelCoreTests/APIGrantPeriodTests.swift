import Foundation
import Testing
@testable import SwivelCore

@Suite("APIGrantPeriod")
struct APIGrantPeriodTests {
    @Test func grantBoundariesUseUTCForBothProviders() throws {
        let formatter = ISO8601DateFormatter()
        let client = CPAQuotaClient()
        let cases = [
            // Before and exactly at the grant boundary, including a year rollover.
            ("2026-11-16T23:59:59Z", 17, "2026-10-17T00:00:00Z", "2026-11-17T00:00:00Z"),
            ("2026-11-17T00:00:00Z", 17, "2026-11-17T00:00:00Z", "2026-12-17T00:00:00Z"),
            ("2026-01-01T00:00:00Z", 28, "2025-12-28T00:00:00Z", "2026-01-28T00:00:00Z"),
            ("2028-02-29T12:00:00Z", 28, "2028-02-28T00:00:00Z", "2028-03-28T00:00:00Z")
        ]
        for kind in [APIKind.openAI, .claudeGrant] {
            let source = APISource(id: "grant", kind: kind, name: "Grant", grantDay: 17, grantAmount: 40)
            for (now, day, start, end) in cases {
                var source = source
                source.grantDay = day
                let period = try client.grantPeriod(source: source, now: #require(formatter.date(from: now)))
                #expect(period.start == formatter.date(from: start))
                #expect(period.end == formatter.date(from: end))
                #expect(period.amount == 40)
            }
        }
    }

    @Test func savedClaudeGrantWithAddressStillDecodes() throws {
        // A Claude grant saved while it was read through a CPA plugin carries
        // a baseURL; the field is gone and must simply be ignored.
        let data = Data(#"{"id":"c","kind":"claudeGrant","name":"uhovohu","grantDay":11,"grantAmount":40,"baseURL":"https://example.test"}"#.utf8)
        let source = try JSONDecoder().decode(APISource.self, from: data)
        #expect(source.kind == .claudeGrant)
        #expect(source.grantDay == 11)
        #expect(source.grantAmount == 40)
        #expect(source.cpaBilling.isEmpty)
    }

    @Test(arguments: [APIKind.openAI, .claudeGrant])
    func grantUsesOfficialDaysAndSuccessfulCPACosts(_ kind: APIKind) async throws {
        let hosts = ["deleted", "no-match", kind == .openAI ? "paged" : "larger-limit"]
        let source = APISource(id: "grant", kind: kind, name: "Grant", grantDay: 17, grantAmount: 40,
                               cpaBilling: CPABillingRef.upstream("example-upstream", on: hosts))
        let result = try await balance(source, hosts: Array(hosts.dropFirst()))
        #expect(result.error == nil)
        #expect(result.balance == 31.25)
        #expect(result.cpaCost == 3.75)
    }

    @Test(arguments: ["", "unconfigured", "zero", "offline", "no-match", "truncated"])
    func grantKeepsOfficialBalanceWithoutPositiveCompleteCPAData(_ host: String) async throws {
        let source = APISource(id: "grant", kind: .openAI, name: "Grant", grantDay: 17, grantAmount: 40,
                               cpaBilling: host == "unconfigured" ? [] : [CPABillingRef(cpa: host, match: "example-upstream")])
        let result = try await balance(source, hosts: host.isEmpty ? [] : [host == "unconfigured" ? "larger-limit" : host])
        #expect(result.error == nil)
        #expect(result.balance == 35)
        #expect(result.cpaCost == nil)
    }

    @Test func grantStartingTodayOnlySubtractsCPA() async throws {
        let source = APISource(id: "grant", kind: .claudeGrant, name: "Grant", grantDay: 20, grantAmount: 40,
                               cpaBilling: [CPABillingRef(cpa: "larger-limit", match: "example-upstream")])
        let result = try await balance(source, hosts: ["larger-limit"])
        #expect(result.error == nil)
        #expect(result.balance == 36.25)
        #expect(result.cpaCost == 3.75)
    }

    @Test func geminiSubtractsCPACostFromTheSavedTimeAndKeepsExpiry() async throws {
        let start = try #require(ISO8601DateFormatter().date(from: "2026-11-20T06:00:00Z"))
        let expiry = try #require(APISource.parseExpiryDate("2027-01-31"))
        var source = APISource(id: "gemini", kind: .gemini, name: "Gemini",
                               balance: 73.84, balanceSetAt: start, expiresAt: expiry)
        let unconfigured = try await balance(source, hosts: ["gemini"])
        #expect(unconfigured.error == "请在「设置 → API」里选择 CPA 上游")

        source.cpaBilling = CPABillingRef.upstream("gemini-paid", on: ["offline", "gemini", "gemini-zero"])
        let result = try await balance(source, hosts: ["offline", "gemini"])
        #expect(result.error == nil)
        #expect(result.balance == 70.09)
        #expect(result.cpaCost == 3.75)
        #expect(result.expiresAt == expiry.addingTimeInterval(86_400))
        #expect(result.allowance == nil)

        let zero = try await balance(source, hosts: ["gemini-zero"])
        #expect(zero.balance == source.balance)
        #expect(zero.cpaCost == 0)
        let unavailable = try await balance(source, hosts: ["offline"])
        #expect(unavailable.balance == nil)
        #expect(unavailable.error != nil)
    }

    @Test func sumsDistinctCredentialsAcrossCPAsWithPartialFailures() async throws {
        let source = APISource(id: "grant", kind: .openAI, name: "Grant", grantDay: 17, grantAmount: 40,
                               cpaBilling: [
                                   CPABillingRef(cpa: "multi", match: "example-upstream"),
                                   CPABillingRef(cpa: "multi", match: "sha256:1"),
                                   CPABillingRef(cpa: "multi", match: "sha256:2"),
                                   CPABillingRef(cpa: "multi", match: "sha256:2"),
                                   CPABillingRef(cpa: "renamed", match: "sha256:1"),
                               ])
        let result = try await balance(source, hosts: ["multi", "renamed", "larger-limit"])
        #expect(result.error == nil)
        #expect(result.cpaCost == 8)
        #expect(result.balance == 27)
    }

    @Test func billingRefMatchesByValueOrUpstreamPrefix() {
        let original = CPABillingCredential(value: "88246102e75e97147fc7", label: "example-upstream · key")
        let renamed = CPABillingCredential(value: original.value, label: "example-upstream-extra · key")
        let other = CPABillingCredential(value: "3e9a4c0b11aa52d0e8f1", label: original.label)
        let ref = CPABillingRef(cpa: "cpa", match: original.value)
        #expect(ref.matches(original))
        #expect(ref.matches(renamed))
        #expect(!ref.matches(other))
        let upstream = CPABillingRef(cpa: "cpa", match: "example-upstream")
        #expect(upstream.matches(original))
        #expect(upstream.matches(other))
        #expect(!upstream.matches(renamed))
        #expect(CPABillingRef(cpa: "cpa", match: original.label).matches(original))
        #expect(CPABillingCredential(value: "sha256:3", label: "g · AQ.Ab8…0Vmw").isAPIKey)
        #expect(!CPABillingCredential(value: "sha256:4", label: "person@example.com").isAPIKey)
    }

    @Test func matchesOnlyTheSameMaskedKey() {
        let first = "openai-1 · sk-pro…dTgA"
        let second = "openai-2 · sk-pro…dTgA"
        let labels = [first, "openai-1 · sk-pro…different", second, "openai-3 · sk-abc…dTgA", "sk-pro…dTgA"]
        let credentials = labels.enumerated().map { CPABillingCredential(value: "sha256:\($0.offset)", label: $0.element) }
        #expect(CPABillingCredential.matching(credentials, secret: " sk-project-example-dTgA\n").map(\.value) == ["sha256:0", "sha256:2"])
        #expect(CPABillingCredential.matching(credentials, secret: "short").isEmpty)
    }

    private func balance(_ source: APISource, hosts: [String]) async throws -> APIBalance {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GrantURLProtocol.self]
        let client = CPAQuotaClient(session: URLSession(configuration: configuration))
        let now = try #require(ISO8601DateFormatter().date(from: "2026-11-20T10:00:00Z"))
        let cpas = hosts.map { (CPASource(id: $0, name: $0, baseURL: "https://\($0).invalid"), "cpa-test-key") }
        return await client.fetchAPI(source: source, secret: source.kind.requiresSecret ? "admin-test-key" : "",
                                     cpaSources: cpas, now: now)
    }
}

private final class GrantURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host, host != "offline.invalid" else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
        let body: String
        switch host {
        case "api.openai.com":
            #expect(url.path == "/v1/organization/costs")
            #expect(value("start_time") == "1794873600")
            #expect(value("end_time") == "1795132800")
            #expect(value("bucket_width") == "1d")
            body = #"{"data":[{"results":[{"amount":{"value":5}}]}]}"#
        case "api.anthropic.com":
            #expect(url.path == "/v1/organizations/cost_report")
            #expect(value("starting_at") == "2026-11-17T00:00:00Z")
            #expect(value("ending_at") == "2026-11-20T00:00:00Z")
            #expect(value("bucket_width") == "1d")
            body = #"{"data":[{"results":[{"amount":"500"}]}]}"#
        case "gemini.invalid", "gemini-zero.invalid":
            #expect(url.path == "/v0/management/plugins/cpa-key-billing/events")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer cpa-test-key")
            #expect(value("from") == "2026-11-20T06:00:00Z")
            if value("credential") == nil {
                body = #"{"filter_options":{"credential_options":[{"value":"id-gemini","label":"gemini-paid · key"}]}}"#
            } else {
                #expect(value("credential") == "id-gemini")
                body = host == "gemini-zero.invalid" ? #"{"entries":[],"total":0}"# : #"""
                    {"entries":[{"at":"2026-11-20T05:59:59Z","failed":false,"cost":{"total":20}},
                    {"at":"2026-11-20T06:00:00Z","failed":false,"cost":{"total":1.25}},
                    {"at":"2026-11-20T09:00:00Z","failed":false,"cost":{"total":2.5}},
                    {"at":"2026-11-20T11:00:00Z","failed":false,"cost":{"total":20}}],"total":4}
                    """#
            }
        case "multi.invalid", "renamed.invalid":
            switch value("credential") {
            case nil:
                body = host == "renamed.invalid" ? #"""
                    {"filter_options":{"credential_options":[
                    {"value":"sha256:1","label":"renamed-upstream · key"},
                    {"value":"sha256:2","label":"example-upstream · key"}]}}
                    """# : #"""
                    {"filter_options":{"credential_options":[
                    {"value":"sha256:1","label":"example-upstream · key"},
                    {"value":"sha256:1","label":"example-upstream · alias"},
                    {"value":"sha256:2","label":"example-upstream · other"},
                    {"value":"sha256:bad","label":"example-upstream · broken"}]}}
                    """#
            case "sha256:1":
                body = #"{"entries":[{"at":"2026-11-20T06:00:00Z","failed":false,"cost":{"total":2}}],"total":1}"#
            case "sha256:2":
                body = #"{"entries":[{"at":"2026-11-20T06:00:00Z","failed":false,"cost":{"total":4}}],"total":1}"#
            default:
                body = #"{"entries":[],"total":1}"#
            }
        default:
            #expect(url.path == "/v0/management/plugins/cpa-key-billing/events")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer cpa-test-key")
            #expect(value("from") == "2026-11-20T00:00:00Z")
            if value("credential") == nil {
                body = host == "no-match.invalid" ? #"{"filter_options":{"credential_options":[]}}"# : #"""
                {"filter_options":{"credential_options":[{"value":"wrong","label":"example-upstream-extra · key"},
                {"value":"id-1","label":"example-upstream · key"}]}}
                """#
            } else {
                #expect(value("credential") == "id-1")
                #expect(value("limit") == "1000" || value("limit") == "2000")
                switch host {
                case "zero.invalid": body = #"""
                    {"entries":[{"at":"2026-11-20T06:00:00Z","failed":false,"cost":{"total":0}}],"total":1}
                    """#
                case "truncated.invalid": body = #"""
                    {"entries":[{"at":"2026-11-20T06:00:00Z","failed":false,"cost":{"total":1.25}}],"total":2}
                    """#
                case "paged.invalid" where value("cursor") == "page-2": body = #"""
                    {"entries":[{"at":"2026-11-20T09:00:00Z","failed":false,"cost":{"total":2.5}}],"total":2}
                    """#
                case "paged.invalid": body = #"""
                    {"entries":[{"at":"2026-11-20T00:00:00Z","failed":false,"cost":{"total":1.25}}],
                    "total":2,"next_cursor":"page-2"}
                    """#
                default:
                    if value("limit") == "2000" {
                        body = #"""
                        {"entries":[{"at":"2026-11-20T00:00:00Z","failed":false,"cost":{"total":1.25}},
                        {"at":"2026-11-20T06:00:00Z","failed":true,"cost":{"total":20}},
                        {"at":"2026-11-19T23:59:59Z","failed":false,"cost":{"total":20}},
                        {"at":"2026-11-20T09:00:00Z","failed":false,"cost":{"total":2.5}},
                        {"at":"2026-11-20T11:00:00Z","failed":false,"cost":{"total":20}}],"total":5}
                        """#
                    } else {
                        body = #"""
                        {"entries":[{"at":"2026-11-20T00:00:00Z","failed":false,"cost":{"total":1.25}}],"total":5}
                        """#
                    }
                }
            }
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

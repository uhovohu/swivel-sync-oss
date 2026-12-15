import Foundation
import Testing
@testable import SwivelCore

private extension CPAQuotaClient {
    static func parseDeepRelay(subscriptionData: Data, balanceData: Data? = nil) throws -> APIBalance {
        let subscription = try JSONSerialization.jsonObject(with: subscriptionData) as? [String: Any]
        let balance = balanceData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        return try parseDeepRelay(subscription: subscription ?? [:], balance: balance)
    }
}

private let deepRelaySubscriptionJSON = """
{"subscribed":true,"status":"active","cancel_at_period_end":false,
 "current_period_start":"2026-12-04T03:34:35Z","current_period_end":"2027-01-04T03:34:35Z",
 "plan":{"key":"flat","name":"Base","price":{"amount_cents":99,"currency":"usd","interval":"month","interval_count":1}},
 "quota":{"input_tokens_monthly":500000000,"output_tokens_monthly":50000000,"weekly_input_tokens":125000000,"weekly_output_tokens":12500000,"max_usage_micro_cents":10000000000,"payg_discount_bp":0,"searches_monthly":100},
 "usage":{"period_start":"2026-12-04T03:34:35Z","period_end":"2027-01-04T03:34:35Z",
  "weighted_input_tokens":1783582,"weighted_output_tokens":192394,
  "weekly_weighted_input_tokens":1783582,"weekly_weighted_output_tokens":192394,
  "week_start":"2026-12-04T03:34:36Z","week_resets_at":"2026-12-11T03:34:36Z",
  "cost_micro_cents":12928191,"by_model":[],"weekly_by_model":[]},
 "plans":[]}
"""

private let deepRelayBalanceJSON = """
{"balance_cents":0,"balance_dollars":0,"auto_pay_enabled":false,"auto_pay_threshold_cents":0,"auto_pay_amount_cents":0,"burn_cents_per_hour":0,"billing_mode":"prepaid"}
"""

@Suite("DeepRelay quota")
struct DeepRelayQuotaTests {
    @Test func parsesPlanWindowsResetsAndBalance() throws {
        let result = try CPAQuotaClient.parseDeepRelay(
            subscriptionData: Data(deepRelaySubscriptionJSON.utf8),
            balanceData: Data(deepRelayBalanceJSON.utf8))
        let formatter = ISO8601DateFormatter()
        let weeklyReset = try #require(formatter.date(from: "2026-12-11T03:34:36Z"))
        let monthlyReset = try #require(formatter.date(from: "2027-01-04T03:34:35Z"))
        let weekly = try #require(result.subscriptionWindows.first)
        let monthly = try #require(result.subscriptionWindows.last)
        let weeklyUsed = 1 - (weekly.remainingFraction ?? 0)
        let monthlyUsed = 1 - (monthly.remainingFraction ?? 0)
        let expectedWeeklyUsed = Double(192394) / 12500000
        let expectedMonthlyUsed = Double(192394) / 50000000

        #expect(result.error == nil)
        #expect(result.plan == "Base")
        #expect(result.balance == 0)
        #expect(result.subscriptionWindows.count == 2)
        #expect(weekly.window == "weekly")
        #expect(monthly.window == "monthly")
        // Both windows are output-bound; the stored fraction is remaining, not used.
        #expect(abs(weeklyUsed - expectedWeeklyUsed) < 0.000000001)
        #expect(abs(monthlyUsed - expectedMonthlyUsed) < 0.000000001)
        #expect(weekly.resetTime == weeklyReset)
        #expect(monthly.resetTime == monthlyReset)
    }

    @Test func parsesFractionalSecondsAndFallsBackToCents() throws {
        let subscription = deepRelaySubscriptionJSON
            .replacingOccurrences(of: "2026-12-11T03:34:36Z", with: "2026-12-11T03:34:36.123Z")
            .replacingOccurrences(of: "\"period_end\":\"2027-01-04T03:34:35Z\"", with: "\"period_end\":null")
        let result = try CPAQuotaClient.parseDeepRelay(
            subscriptionData: Data(subscription.utf8), balanceData: Data(#"{"balance_cents":123}"#.utf8))
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        #expect(result.balance == 1.23)
        #expect(result.subscriptionWindows[0].resetTime == formatter.date(from: "2026-12-11T03:34:36.123Z"))
        #expect(result.subscriptionWindows[1].resetTime == ISO8601DateFormatter().date(from: "2027-01-04T03:34:35Z"))
    }

    @Test(arguments: [
        #"{"subscribed":false}"#,
        #"{"subscribed":true,"usage":{}}"#,
        #"{"subscribed":true,"quota":{}}"#
    ])
    func rejectsMissingSubscription(_ json: String) {
        do {
            _ = try CPAQuotaClient.parseDeepRelay(subscriptionData: Data(json.utf8))
            Issue.record("未订阅响应应该报错")
        } catch {
            #expect(error.localizedDescription == "没有 deeprelay 订阅")
        }
    }

    @Test func ignoresBalanceFailure() async throws {
        let result = await fetch(secret: "valid")
        #expect(result.error == nil)
        #expect(result.plan == "Base")
        #expect(result.balance == nil)
        #expect(result.subscriptionWindows.count == 2)
    }

    @Test func mapsInvalidKey() async {
        let result = await fetch(secret: "invalid")
        #expect(result.error == "密钥无效")
        #expect(result.balance == nil)
        #expect(result.subscriptionWindows.isEmpty)
    }

    private func fetch(secret: String) async -> APIBalance {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DeepRelayURLProtocol.self]
        let client = CPAQuotaClient(session: URLSession(configuration: configuration))
        let source = APISource(id: "relay", kind: .deeprelay, name: "DeepRelay")
        return await client.fetchAPI(source: source, secret: secret, cpaSources: [], now: Date())
    }
}

private final class DeepRelayURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        #expect(request.httpMethod == "GET")
        let authorization = request.value(forHTTPHeaderField: "Authorization")
        #expect(authorization == "Bearer valid" || authorization == "Bearer invalid")
        let status: Int
        let body: String
        switch url.absoluteString {
        case "https://api.deeprelay.ai/v1/billing/subscription":
            status = authorization == "Bearer invalid" ? 401 : 200
            body = status == 401 ? "{}" : deepRelaySubscriptionJSON
        case "https://api.deeprelay.ai/v1/billing/balance":
            status = 503
            body = "{}"
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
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

import Foundation
import Testing
@testable import SwivelCore

@Suite("CPACooldown")
struct CPACooldownTests {
    private func parse(_ text: String) throws -> [CPAAuthFile] {
        let json = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        return try CPAQuotaClient().parseAuthFiles(json)
    }

    @Test func parsesISOAndSecondTimestamps() throws {
        let files = try parse(#"""
        {"files":[{"name":"alpha.json","type":"codex","cooldowns":[
          {"model_key":"fractional","retry_at":"2026-11-16T08:30:00.125Z"},
          {"model_key":"plain","retry_at":"2026-11-16T16:30:00+08:00"},
          {"model_key":"number","retry_at":1794817800},
          {"model_key":"numeric-string","retry_at":"1794817800.5"}
        ]}]}
        """#)

        let cooldowns = try #require(files.first?.cooldowns)
        #expect(cooldowns.map(\.model) == ["fractional", "plain", "number", "numeric-string"])
        let plain = try #require(ISO8601DateFormatter().date(from: "2026-11-16T08:30:00Z"))
        #expect(abs(cooldowns[0].until.timeIntervalSince(plain) - 0.125) < 0.001)
        #expect(cooldowns[1].until == plain)
        #expect(cooldowns[2].until == Date(timeIntervalSince1970: 1794817800))
        #expect(cooldowns[3].until == Date(timeIntervalSince1970: 1794817800.5))
    }

    @Test func invalidItemsAreDiscardedIndividually() throws {
        let files = try parse(#"""
        {"files":[{"name":"alpha.json","cooldowns":[
          {"model_key":"valid","retry_at":1794817800},
          {"model_key":"bad-date","retry_at":"not a date"},
          {"model_key":"bool-true","retry_at":true},
          {"model_key":"bool-false","retry_at":false},
          {"model_key":"null-date","retry_at":null},
          {"model_key":"missing-date"},
          {"retry_at":1794817800},
          {"model_key":"","retry_at":1794817800},
          {"model_key":"  ","retry_at":1794817800},
          {"model_key":42,"retry_at":1794817800},
          null,
          "bad-item",
          {"model_key":"also-valid","retry_at":"2026-11-16T08:30:00Z"}
        ]}]}
        """#)

        #expect(files.first?.cooldowns.map(\.model) == ["valid", "also-valid"])
    }

    @Test func missingOrMalformedCooldownsDefaultToEmpty() throws {
        let files = try parse(#"""
        {"files":[
          {"name":"missing.json"},
          {"name":"null.json","cooldowns":null},
          {"name":"object.json","cooldowns":{}},
          {"name":"nested.json","metadata":{"cooldowns":[
            {"model_key":"nested","retry_at":1794817800}
          ]}}
        ]}
        """#)

        #expect(files.count == 4)
        #expect(files.allSatisfy { $0.cooldowns.isEmpty })
        #expect(CPAAuthFile(id: "legacy", kind: "codex", email: "", authIndex: "").cooldowns.isEmpty)
    }

    @Test func parsingPreservesProviderOrderAndDisabledFiltering() throws {
        let files = try parse(#"""
        {"files":[
          {"name":"xai.json","type":"xai"},
          {"name":"claude.json","type":"claude"},
          {"name":"disabled.json","type":"codex","disabled":true},
          {"name":"codex.json","type":"Codex","auth_index":"account-index",
           "metadata":{"plan_type":"PLUS"},"cooldowns":[
             {"model_key":"gpt","retry_at":1794817800}
           ]},
          {"name":"antigravity.json","type":"antigravity"}
        ]}
        """#)

        #expect(files.map(\.id) == ["codex.json", "antigravity.json", "claude.json", "xai.json"])
        #expect(files.first?.planType == "plus")
        #expect(files.first?.authIndex == "account-index")
        #expect(files.first?.cooldowns.count == 1)
    }

    @Test func rejectsMissingAccountList() {
        #expect(throws: (any Error).self) {
            try CPAQuotaClient().parseAuthFiles([:])
        }
    }

    @Test func cooldownCodableRoundTrip() throws {
        let cooldown = CPACooldown(model: "gpt", until: Date(timeIntervalSince1970: 1794817800))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let decoded = try decoder.decode(CPACooldown.self, from: encoder.encode(cooldown))

        #expect(decoded == cooldown)
    }
}

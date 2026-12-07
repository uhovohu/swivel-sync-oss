import Foundation
import Testing
@testable import SwivelCore

@Suite("KeyImport")
struct KeyImportTests {
    @Test func parsesAPIWithGrant() throws {
        let target = try KeyImport.parse(["api", "claude", "example", "--day", "11", "--amount", "40",
                                          "--cpa-upstream", "example-upstream"])
        #expect(target == .api(kind: .claudeGrant, name: "example", day: 11, amount: 40,
                               cpaUpstream: "example-upstream"))
    }

    @Test func parsesPlainAPIAndCPA() throws {
        #expect(try KeyImport.parse(["api", "OLLAMA", "Ollama"]) == .api(kind: .ollama, name: "Ollama", day: nil, amount: nil))
        #expect(try KeyImport.parse(["api", "opencode", "OpenCode Go"]) == .api(kind: .opencode, name: "OpenCode Go", day: nil, amount: nil))
        #expect(try KeyImport.parse(["api", "deeprelay", "DeepRelay"]) == .api(kind: .deeprelay, name: "DeepRelay", day: nil, amount: nil))
        #expect(try KeyImport.parse(["cpa", "TCS", "https://tcs.example"]) == .cpa(name: "TCS", url: "https://tcs.example"))
        #expect(try KeyImport.parse(["cpa", "TCS"]) == .cpa(name: "TCS", url: nil))
    }

    @Test func parsesGeminiWithAndWithoutBalance() throws {
        let target = try KeyImport.parse(["api", "Gemini", "AI Studio", "--balance", "73.84",
                                          "--expires", "2027-01-31", "--cpa-upstream", "gemini-paid"])
        let expiry = try #require(ISO8601DateFormatter().date(from: "2027-01-30T16:00:00Z"))
        #expect(target == .api(kind: .gemini, name: "AI Studio", day: nil, amount: nil,
                               cpaUpstream: "gemini-paid", balance: 73.84, expiresAt: expiry))
        #expect(!target.requiresSecret)
        #expect(try KeyImport.parse(["api", "gemini", "AI Studio", "--balance", "0"])
                == .api(kind: .gemini, name: "AI Studio", day: nil, amount: nil, balance: 0))
        #expect(try KeyImport.parse(["api", "gemini", "AI Studio", "--cpa-upstream", "custom"])
                == .api(kind: .gemini, name: "AI Studio", day: nil, amount: nil, cpaUpstream: "custom"))
    }

    @Test func parsesExaAndParallel() throws {
        let expiry = try #require(APISource.parseExpiryDate("2027-01-31"))
        let exa = try KeyImport.parse(["api", "exa", "Exa", "--balance", "12.5", "--amount", "10"])
        #expect(exa == .api(kind: .exa, name: "Exa", day: nil, amount: 10, balance: 12.5, expiresAt: nil))
        #expect(!exa.requiresSecret)

        let parallel = try KeyImport.parse(["api", "parallel", "Parallel", "--expires", "2027-01-31"])
        #expect(parallel == .api(kind: .parallel, name: "Parallel", day: nil, amount: nil, expiresAt: expiry))
        #expect(!parallel.requiresSecret)
        #expect(try KeyImport.parse(["api", "parallel", "Parallel"])
                == .api(kind: .parallel, name: "Parallel", day: nil, amount: nil))
    }

    @Test(arguments: [["gemini", "--balance", "nan"], ["gemini", "--expires", "2027-02-29"],
                      ["gemini", "--day", "11"], ["claude", "--balance", "73.84"]])
    func rejectsInvalidGeminiOptions(_ args: [String]) {
        #expect(throws: KeyImport.UsageError.self) {
            try KeyImport.parse(["api", args[0], "AI Studio"] + args.dropFirst())
        }
    }

    @Test(arguments: [["exa", "--cpa-upstream", "x"], ["exa", "--expires", "2027-01-31"],
                      ["exa", "--day", "11"], ["exa", "--amount", "0"],
                      ["parallel", "--balance", "1"], ["parallel", "--day", "11"]])
    func rejectsInvalidExaAndParallelOptions(_ args: [String]) {
        #expect(throws: KeyImport.UsageError.self) {
            try KeyImport.parse(["api", args[0], "Test"] + args.dropFirst())
        }
    }

    @Test func rejectsBadInput() {
        #expect(throws: KeyImport.UsageError.self) { try KeyImport.parse([]) }
        #expect(throws: KeyImport.UsageError.self) { try KeyImport.parse(["api", "unknown", "x"]) }
        #expect(throws: KeyImport.UsageError.self) { try KeyImport.parse(["api", "claude", "x", "--day"]) }
        #expect(throws: KeyImport.UsageError.self) { try KeyImport.parse(["api", "claude", "x", "--day", "ten"]) }
        #expect(throws: KeyImport.UsageError.self) { try KeyImport.parse(["cpa", "TCS", "--day", "1"]) }
    }
}

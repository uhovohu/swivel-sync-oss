import Foundation
import Testing
@testable import SwivelCore

@Suite("CPAAccountList")
struct CPAAccountListTests {
    private func entry(_ name: String) -> CPAAccountList.Entry {
        CPAAccountList.Entry(id: "\(name).json", kind: "claude", email: "\(name)@fake.invalid")
    }

    @Test func legacyRecordFilePreservesRecordsWithoutLocalPreferences() throws {
        let data = Data(#"""
        {
          "version": 1,
          "records": {
            "cpa/source-a/alpha.json": {
              "attemptedAt": "2026-11-01T12:00:00Z",
              "fetchedAt": "2026-11-01T12:00:00Z",
              "plan": "pro",
              "resetCredits": 3
            },
            "api/source-b": { "balance": 12.5, "allowance": 100 }
          },
          "cpaLists": {
            "source-a": {
              "attemptedAt": "2026-11-01T12:00:00Z",
              "accounts": [
                { "id": "alpha.json", "kind": "claude", "email": "alpha@fake.invalid" }
              ]
            }
          }
        }
        """#.utf8)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let file = try decoder.decode(QuotaRecordFile.self, from: data)

        var quota = QuotaRecord()
        quota.attemptedAt = ISO8601DateFormatter().date(from: "2026-11-01T12:00:00Z")
        quota.fetchedAt = quota.attemptedAt
        quota.plan = "pro"
        quota.resetCredits = 3
        var balance = QuotaRecord()
        balance.balance = 12.5
        balance.allowance = 100
        #expect(file.version == 1)
        #expect(file.records == ["cpa/source-a/alpha.json": quota, "api/source-b": balance])
        let list = try #require(file.cpaLists["source-a"])
        #expect(list.attemptedAt == quota.attemptedAt)
        #expect(list.accounts == [entry("alpha")])
        #expect(list.accountOrder == nil)
        #expect(list.usageDisabled == nil)
        #expect(list.orderedAccounts == [entry("alpha")])
    }

    @Test func localPreferencesRoundTripWithRecordFile() throws {
        var quota = QuotaRecord()
        quota.plan = "pro"
        let list = CPAAccountList(
            accounts: [entry("alpha"), entry("beta")],
            accountOrder: ["beta.json", "alpha.json"],
            usageDisabled: ["beta.json"]
        )
        let file = QuotaRecordFile(
            records: ["cpa/source-a/alpha.json": quota],
            cpaLists: ["source-a": list]
        )

        let encoded = try JSONEncoder().encode(file)
        let decoded = try JSONDecoder().decode(QuotaRecordFile.self, from: encoded)

        #expect(decoded == file)
        #expect(decoded.cpaLists["source-a"]?.accountOrder == ["beta.json", "alpha.json"])
        #expect(decoded.cpaLists["source-a"]?.usageDisabled == ["beta.json"])
        #expect(decoded.cpaLists["source-a"]?.orderedAccounts == [entry("beta"), entry("alpha")])
    }

    @Test func serverReorderingKeepsLocalOrderAndRefreshesEntryDetails() {
        var list = CPAAccountList(
            accounts: [entry("alpha"), entry("beta"), entry("gamma")],
            accountOrder: ["beta.json", "alpha.json", "gamma.json"],
            usageDisabled: ["beta.json"]
        )
        var updatedBeta = entry("beta")
        updatedBeta.email = "updated-beta@fake.invalid"
        updatedBeta.kind = "codex"

        list.acceptAccounts([entry("gamma"), updatedBeta, entry("alpha")])

        #expect(list.accountOrder == ["beta.json", "alpha.json", "gamma.json"])
        #expect(list.orderedAccounts == [updatedBeta, entry("alpha"), entry("gamma")])
        #expect(list.usageDisabled == ["beta.json"])
    }

    @Test func newAccountsAppendInServerOrderAfterExistingAccounts() {
        var list = CPAAccountList(
            accounts: [entry("alpha"), entry("beta")],
            accountOrder: ["beta.json", "alpha.json"]
        )

        list.acceptAccounts([entry("delta"), entry("alpha"), entry("gamma"), entry("beta")])

        #expect(list.accountOrder == ["beta.json", "alpha.json", "delta.json", "gamma.json"])
        #expect(list.orderedAccounts == [entry("beta"), entry("alpha"), entry("delta"), entry("gamma")])
    }

    @Test func hiddenAccountsKeepTheirSlotAndLosePreferencesOnRemoval() throws {
        var list = CPAAccountList(accounts: [entry("alpha"), entry("beta"), entry("gamma")])
        list.toggleHidden("beta.json")
        list.moveAccount("alpha.json", delta: 1)
        #expect(list.accountOrder == ["gamma.json", "beta.json", "alpha.json"])
        let saved = try JSONEncoder().encode(list)
        list = try JSONDecoder().decode(CPAAccountList.self, from: saved)
        #expect(list.hidden == ["beta.json"] && list.isUsageEnabled("beta.json"))
        list.acceptAccounts([entry("alpha"), entry("gamma")])
        #expect(list.hidden == [])
    }

    @Test func removedAccountsLoseOrderAndDisabledPreferences() {
        var list = CPAAccountList(
            accounts: [entry("alpha"), entry("beta"), entry("gamma")],
            accountOrder: ["gamma.json", "beta.json", "alpha.json"],
            usageDisabled: ["beta.json", "alpha.json"]
        )

        list.acceptAccounts([entry("alpha"), entry("gamma")])

        #expect(list.accountOrder == ["gamma.json", "alpha.json"])
        #expect(list.usageDisabled == ["alpha.json"])
        #expect(list.orderedAccounts == [entry("gamma"), entry("alpha")])

        // Reappearing filenames are new accounts and must not inherit old flags.
        list.acceptAccounts([entry("beta"), entry("alpha"), entry("gamma")])
        #expect(list.accountOrder == ["gamma.json", "alpha.json", "beta.json"])
        #expect(list.usageDisabled == ["alpha.json"])
    }

    @Test func firstRefreshInheritsLegacyListOrder() {
        var list = CPAAccountList(accounts: [entry("beta"), entry("alpha")])

        #expect(list.orderedAccounts == [entry("beta"), entry("alpha")])
        list.acceptAccounts([entry("gamma"), entry("alpha"), entry("beta")])

        #expect(list.accountOrder == ["beta.json", "alpha.json", "gamma.json"])
        #expect(list.orderedAccounts == [entry("beta"), entry("alpha"), entry("gamma")])
        #expect(list.usageDisabled == nil)
    }

    @Test func emptyRefreshClearsPreferencesAndAccounts() {
        var list = CPAAccountList(
            accounts: [entry("alpha")],
            accountOrder: ["alpha.json"],
            usageDisabled: ["alpha.json"]
        )

        list.acceptAccounts([])

        #expect(list.accounts == [])
        #expect(list.accountOrder == [])
        #expect(list.usageDisabled == [])
        #expect(list.orderedAccounts.isEmpty)
    }
}

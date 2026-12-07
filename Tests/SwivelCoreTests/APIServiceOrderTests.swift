import Foundation
import Testing
@testable import SwivelCore

@Suite("APIServiceOrder")
struct APIServiceOrderTests {
    private let sources = [
        APISource(id: "open-a", kind: .openAI, name: "Open A"),
        APISource(id: "deep-a", kind: .deepseek, name: "Deep A"),
        APISource(id: "open-b", kind: .openAI, name: "Open B"),
        APISource(id: "ollama-a", kind: .ollama, name: "Ollama A")
    ]

    @Test func legacyFileUsesFirstConfiguredAppearance() throws {
        let data = Data(#"{"version":1,"records":{},"cpaLists":{}}"#.utf8)
        var file = try JSONDecoder().decode(QuotaRecordFile.self, from: data)
        file.reconcileAPIServiceOrder(in: sources)

        #expect(file.apiServiceOrder == nil)
        #expect(file.orderedAPIServiceKinds(in: sources) == [.openAI, .deepseek, .ollama])
    }

    @Test func movingWholeServicePersistsWithoutChangingAccounts() throws {
        var file = QuotaRecordFile()
        file.moveAPIService(.deepseek, delta: -1, in: sources)
        let data = try JSONEncoder().encode(file)
        let restored = try JSONDecoder().decode(QuotaRecordFile.self, from: data)
        let ordered = restored.orderedAPIServiceKinds(in: sources)
        let grouped = ordered.flatMap { kind in sources.filter { $0.kind == kind } }

        #expect(restored.apiServiceOrder == ["deepseek", "openAI", "ollama"])
        #expect(grouped.map(\.id) == ["deep-a", "open-a", "open-b", "ollama-a"])

        file.moveAPIService(.deepseek, delta: 1, in: sources)
        #expect(file.orderedAPIServiceKinds(in: sources) == [.openAI, .deepseek, .ollama])
    }

    @Test func boundariesMissingServicesAndInvalidMovesDoNothing() {
        var file = QuotaRecordFile()
        file.moveAPIService(.openAI, delta: -1, in: sources)
        file.moveAPIService(.ollama, delta: 1, in: sources)
        file.moveAPIService(.deepseek, delta: 2, in: sources)
        file.moveAPIService(.ollama, delta: -1, in: [])
        #expect(file.apiServiceOrder == nil)

        file.moveAPIService(.deepseek, delta: -1, in: sources)
        let saved = file
        file.moveAPIService(.deepseek, delta: -1, in: sources)
        file.moveAPIService(.ollama, delta: 1, in: sources)
        #expect(file == saved)
    }

    @Test func newKindsAppendAndRemovedKindsAreForgotten() {
        var file = QuotaRecordFile(apiServiceOrder: ["deepseek", "deepseek", "openAI", "unknown"])
        file.reconcileAPIServiceOrder(in: sources)
        #expect(file.apiServiceOrder == ["deepseek", "openAI", "ollama"])

        file.reconcileAPIServiceOrder(in: sources.filter { $0.kind != .deepseek })
        #expect(file.apiServiceOrder == ["openAI", "ollama"])
        file.reconcileAPIServiceOrder(in: sources)
        #expect(file.apiServiceOrder == ["openAI", "ollama", "deepseek"])

        file.reconcileAPIServiceOrder(in: [])
        #expect(file.apiServiceOrder == [])
        #expect(file.orderedAPIServiceKinds(in: []).isEmpty)
    }

    @Test func subscriptionsDoNotParticipateInBalanceServiceOrdering() {
        let mixed = [APISource(id: "go", kind: .opencode, name: "Go"),
                     APISource(id: "relay", kind: .deeprelay, name: "Relay")] + sources
        var file = QuotaRecordFile(apiServiceOrder: ["openAI", "opencode", "deeprelay", "deepseek", "ollama"])

        #expect(file.orderedAPIServiceKinds(in: mixed) == [.openAI, .deepseek, .ollama])
        file.moveAPIService(.opencode, delta: -1, in: mixed)
        file.moveAPIService(.deeprelay, delta: -1, in: mixed)
        #expect(file.apiServiceOrder == ["openAI", "opencode", "deeprelay", "deepseek", "ollama"])
        file.moveAPIService(.deepseek, delta: -1, in: mixed)
        #expect(file.apiServiceOrder == ["deepseek", "openAI", "ollama"])
    }
}

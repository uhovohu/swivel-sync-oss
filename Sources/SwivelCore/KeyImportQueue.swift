import Foundation

/// Contains configuration only. Keys stay in SecretStore, never in this queue.
struct KeyImportRequest: Codable, Equatable {
    enum Configuration: Codable, Equatable {
        case cpa(CPASource)
        case api(APISource)
        case quick(QuickSource)
    }
    var configuration: Configuration
    var keyChanged: Bool
    var preserveKey: Bool? = nil
    var preserveCPABilling: Bool? = nil
    var sourceID: String {
        switch configuration {
        case .cpa(let source): return source.id
        case .api(let source): return source.id
        case .quick(let source): return source.id
        }
    }
    var name: String {
        switch configuration {
        case .cpa(let source): return source.name
        case .api(let source): return source.name
        case .quick(let source): return source.name
        }
    }
}

/// The CLI never constructs ProfileManager/CPAStore or saves state/quota files.
/// A lock covers key storage plus queue publication; the app consumes under the
/// same lock. With the app closed, requests wait for its next launch.
struct KeyImportQueue {
    let root: URL
    private var url: URL { root.appendingPathComponent("key-import-requests.json") }
    private var lockURL: URL { root.appendingPathComponent("key-import.lock") }

    private struct Configuration: Decodable {
        var cpaSources: [CPASource]?
        var apiSources: [APISource]?
        var quickSources: [QuickSource]?
    }

    func submit(_ target: KeyImport.Target, secret: String,
                readSecret: (String) throws -> String,
                writeSecret: (String, String) throws -> Void, now: Date = Date()) throws -> KeyImportRequest {
        try ConfigurationFileLock.withLock(at: lockURL) {
            let state = try configuration()
            let cpas = state.cpaSources ?? []
            let previous = try pending(cpaIDs: cpas.map(\.id))
            let queuedCPAs = previous.reversed().compactMap { request -> CPASource? in
                if case let .cpa(source) = request.configuration { return source }
                return nil
            }
            let key = secret.trimmingCharacters(in: .whitespacesAndNewlines)
            let configuration: KeyImportRequest.Configuration
            var preserveCPABilling: Bool?
            switch target {
            case let .cpa(rawName, address):
                let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { throw KeyImport.UsageError("请填写名称。") }
                let existing = (queuedCPAs + cpas).first { $0.name == name }
                guard existing != nil || !key.isEmpty else { throw KeyImport.UsageError("请填写密钥。") }
                guard let address = address ?? existing?.baseURL else {
                    throw KeyImport.UsageError("新加的 CPA 要给出 https:// 地址。")
                }
                let normalized = CPAAddress.normalized(address)
                guard CPAAddress.isValid(normalized) else { throw KeyImport.UsageError("地址须为有效的 https:// 地址。") }
                configuration = .cpa(CPASource(id: existing?.id ?? UUID().uuidString, name: name, baseURL: normalized))
            case let .quick(rawName, rawURL):
                let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                let url = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { throw KeyImport.UsageError("请填写名称。") }
                guard CPAAddress.url(url, allowsQuery: true) != nil else {
                    throw KeyImport.UsageError("查询地址须为有效的 https:// 地址。")
                }
                let queued = previous.reversed().compactMap { request -> QuickSource? in
                    if case let .quick(source) = request.configuration { return source }
                    return nil
                }
                let existing = (queued + (state.quickSources ?? [])).first { $0.name == name }
                guard existing != nil || !key.isEmpty else { throw KeyImport.UsageError("请填写密钥。") }
                configuration = .quick(QuickSource(id: existing?.id ?? UUID().uuidString, name: name, url: url))
            case let .api(kind, rawName, day, amount, cpaUpstream, balance, expiresAt):
                let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { throw KeyImport.UsageError("请填写名称。") }
                let queuedAPIs = previous.reversed().compactMap { request -> APISource? in
                    if case let .api(source) = request.configuration { return source }
                    return nil
                }
                let existing = (queuedAPIs + (state.apiSources ?? [])).first { $0.kind == kind && $0.name == name }
                let refs = cpaUpstream.map { CPABillingRef.upstream($0, on: (cpas + queuedCPAs).map(\.id)) }
                if kind.supportsCPABilling { preserveCPABilling = refs == nil }
                if kind.usesEnteredBalance {
                    if kind == .exa {
                        guard existing != nil || (balance != nil && amount != nil) else {
                            throw KeyImport.UsageError("新建 Exa 要同时提供 --balance 和 --amount。")
                        }
                    } else if existing == nil && balance == nil {
                        throw KeyImport.UsageError("请提供 --balance。")
                    }
                    configuration = .api(APISource(id: existing?.id ?? UUID().uuidString, kind: kind, name: name,
                                                   grantAmount: kind == .exa ? (amount ?? existing?.grantAmount) : nil,
                                                   cpaBilling: refs ?? [], balance: balance,
                                                   balanceSetAt: balance.map { _ in now }, expiresAt: expiresAt))
                    break
                }
                if kind == .parallel {
                    configuration = .api(APISource(id: existing?.id ?? UUID().uuidString, kind: kind, name: name,
                                                   expiresAt: expiresAt))
                    break
                }
                guard existing != nil || !key.isEmpty else { throw KeyImport.UsageError("请填写密钥。") }
                var api = existing ?? APISource(id: UUID().uuidString, kind: kind, name: name)
                if let day { api.grantDay = day }
                if let amount { api.grantAmount = amount }
                if kind == .openAI || kind == .claudeGrant {
                    guard let day = api.grantDay, (1...28).contains(day),
                          let amount = api.grantAmount, amount.isFinite, amount > 0 else {
                        throw KeyImport.UsageError("发放日须为 1–28，每期金额须大于 0。")
                    }
                    api.cpaBilling = refs ?? []
                } else { api.grantDay = nil; api.grantAmount = nil }
                configuration = .api(api)
            }
            var request = KeyImportRequest(configuration: configuration, keyChanged: false,
                                           preserveCPABilling: preserveCPABilling)
            if !target.requiresSecret || key.isEmpty {
                request.preserveKey = true
            } else {
                request.keyChanged = try readSecret(request.sourceID) != key
                // Store supplied keys before publishing the request.
                try writeSecret(request.sourceID, key)
            }
            try write(previous + [request])
            return request
        }
    }

    func drain(cpaIDs: [String] = [], _ apply: (KeyImportRequest) throws -> Void) throws {
        try ConfigurationFileLock.withLock(at: lockURL) {
            var requests = try pending(cpaIDs: cpaIDs)
            while let request = requests.first {
                do {
                    try apply(request)
                } catch is CPAStore.ConfigurationError {
                    // Deterministically bad request (e.g. a stale CPA reference) —
                    // it will never succeed, so drop it and keep draining the rest.
                    NSLog("KeyImportQueue: dropping unprocessable request for \(request.sourceID)")
                }
                requests.removeFirst()
                try write(requests)
            }
        }
    }

    func pending(cpaIDs: [String] = []) throws -> [KeyImportRequest] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try APISource.configurationDecoder(cpaIDs: cpaIDs)
            .decode([KeyImportRequest].self, from: Data(contentsOf: url))
    }

    private func configuration() throws -> Configuration {
        let stateURL = root.appendingPathComponent("state.json")
        guard FileManager.default.fileExists(atPath: stateURL.path) else { return Configuration() }
        return try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: stateURL))
    }

    private func write(_ requests: [KeyImportRequest]) throws {
        let data = try JSONEncoder().encode(requests)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

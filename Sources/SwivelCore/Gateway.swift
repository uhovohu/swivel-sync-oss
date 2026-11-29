import Foundation

/// A third-party inference gateway Claude Desktop can use in place of the
/// official service. Stored in state.json ("gateways"); the key lives in the
/// Swivel Keychain item under the gateway's id.
struct Gateway: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var name: String
    var baseURL: String
    /// "x-api-key" or "bearer": whichever the connection test accepted.
    var authScheme: String
    var colorHex: String?
}

/// What a switch is aimed at.
enum SwitchTarget: Equatable, Sendable {
    case profile(String)
    case gateway(Gateway, apiKey: String)

    var name: String {
        switch self {
        case .profile(let name): return name
        case .gateway(let gateway, _): return gateway.name
        }
    }
}

/// One line of gateway-history.json: from `at` on, Claude used this gateway
/// (nil = the official service).
struct GatewayPeriod: Codable, Equatable, Sendable {
    var at: Date
    var gateway: String?
}

/// Claude Desktop's third-party ("3p") gateway files under Application Support.
/// Only the deployment mode key, Swivel's own configLibrary entry and its own
/// config file are ever changed; everything else is written back as read.
enum DesktopGatewayConfig {
    /// Swivel's fixed configLibrary id.
    static let swivelConfigID = "5a1c3e2b-7f4d-4c8e-9b61-2d0f8a7e5c13"
    static let entryName = "Swivel"

    static func desktopConfigs(_ support: URL) -> [URL] {
        ["Claude", "Claude-3p"].map { support.appendingPathComponent("\($0)/claude_desktop_config.json") }
    }
    static func library(_ support: URL) -> URL {
        support.appendingPathComponent("Claude-3p/configLibrary")
    }
    static func swivelConfigFile(_ support: URL) -> URL {
        library(support).appendingPathComponent("\(swivelConfigID).json")
    }
    static func metaFile(_ support: URL) -> URL {
        library(support).appendingPathComponent("_meta.json")
    }

    /// Point Claude Desktop at `gateway`: Swivel's config file, its applied
    /// library entry, and "3p" in both desktop configs.
    static func apply(_ gateway: Gateway, apiKey: String, support: URL) throws {
        try writeSwivelConfig(gateway, apiKey: apiKey, support: support)
        try updateJSON(metaFile(support)) { meta in
            var entries = meta["entries"] as? [[String: Any]] ?? []
            if let i = entries.firstIndex(where: { $0["id"] as? String == swivelConfigID }) {
                entries[i]["name"] = entryName
            } else {
                entries.append(["id": swivelConfigID, "name": entryName])
            }
            meta["entries"] = entries
            meta["appliedId"] = swivelConfigID
        }
        try setDeploymentMode("3p", support: support)
    }

    /// Back to the official service: "1p", Swivel's entry gone, and its file
    /// (which holds the key) deleted.
    static func restoreOfficial(support: URL) throws {
        try setDeploymentMode("1p", support: support)
        let meta = metaFile(support)
        if FileManager.default.fileExists(atPath: meta.path) {
            try updateJSON(meta) { meta in
                if let entries = meta["entries"] as? [[String: Any]] {
                    meta["entries"] = entries.filter { $0["id"] as? String != swivelConfigID }
                }
                if meta["appliedId"] as? String == swivelConfigID { meta.removeValue(forKey: "appliedId") }
            }
        }
        let file = swivelConfigFile(support)
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
    }

    /// Swivel's own gateway file, readable only by the user.
    static func writeSwivelConfig(_ gateway: Gateway, apiKey: String, support: URL) throws {
        let config: [String: Any] = [
            "inferenceProvider": "gateway",
            "inferenceGatewayBaseUrl": gateway.baseURL,
            "inferenceGatewayApiKey": apiKey,
            "inferenceGatewayAuthScheme": gateway.authScheme,
            "inferenceCredentialKind": "static",
            "coworkEgressAllowedHosts": ["*"],
            "disableDeploymentModeChooser": true,
        ]
        let file = swivelConfigFile(support)
        try FileManager.default.createDirectory(at: library(support), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys])
            .write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    /// True when Claude-3p is in gateway mode on Swivel's entry pointing at
    /// `baseURL` — i.e. nobody changed things behind Swivel's back.
    static func isLive(baseURL: String, support: URL) -> Bool {
        let config = readJSON(support.appendingPathComponent("Claude-3p/claude_desktop_config.json"))
        let meta = readJSON(metaFile(support))
        let file = readJSON(swivelConfigFile(support))
        return config["deploymentMode"] as? String == "3p"
            && meta["appliedId"] as? String == swivelConfigID
            && file["inferenceGatewayBaseUrl"] as? String == baseURL
    }

    private static func setDeploymentMode(_ mode: String, support: URL) throws {
        for url in desktopConfigs(support) {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try updateJSON(url) { $0["deploymentMode"] = mode }
        }
    }

    private static func readJSON(_ url: URL) -> [String: Any] {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }

    /// Read (missing file = empty object), change, write back. A file that
    /// exists but isn't a JSON object is an error, never silently replaced.
    private static func updateJSON(_ url: URL, _ change: (inout [String: Any]) -> Void) throws {
        var object: [String: Any] = [:]
        if FileManager.default.fileExists(atPath: url.path) {
            let data = try Data(contentsOf: url)
            guard let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw ProfileError.ioFailure("\(url.lastPathComponent) 不是 JSON 对象，没有改动它。")
            }
            object = parsed
        }
        change(&object)
        try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted])
            .write(to: url, options: .atomic)
    }
}

struct GatewayError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Gateway connection test: `GET <base>/v1/models`, x-api-key first, then Bearer.
enum GatewayClient {
    static func test(baseURL: String, apiKey: String) async -> Result<String, Error> {
        guard let url = URL(string: CPAAddress.normalized(baseURL) + "/v1/models") else {
            return .failure(GatewayError("地址无效。"))
        }
        var lastStatus = 0
        for scheme in ["x-api-key", "bearer"] {
            var request = URLRequest(url: url, timeoutInterval: 15)
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            if scheme == "x-api-key" {
                request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            } else {
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            }
            do {
                let (_, response) = try await URLSession.shared.data(for: request)
                lastStatus = (response as? HTTPURLResponse)?.statusCode ?? 0
            } catch {
                return .failure(error)
            }
            if (200..<300).contains(lastStatus) { return .success(scheme) }
            if lastStatus != 401 && lastStatus != 403 { break }
        }
        return .failure(GatewayError(lastStatus == 0 ? "连接失败" : "连接失败（HTTP \(lastStatus)）"))
    }
}

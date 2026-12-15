#if DEBUG
import SwiftUI

private struct PreviewKeychain: SecretKeychain {
    func copy(service: String, account: String) -> (status: OSStatus, data: Data?) {
        (errSecItemNotFound, nil)
    }

    func delete(service: String, account: String) -> OSStatus { errSecItemNotFound }
}

@MainActor
final class PreviewData {
    static let sample: PreviewData = {
        do { return try PreviewData() }
        catch { fatalError("预览数据初始化失败：\(error)") }
    }()

    let model: SwivelViewModel
    let local: LocalQuotaStore
    let emptyLocal: LocalQuotaStore
    let emptyGateways: GatewaySettingsModel
    let store: CPAStore
    let sync: SyncSettingsModel
    let longSync: SyncSettingsModel
    let gateways: GatewaySettingsModel
    let cpa: CPASettingsModel
    let api: CPASettingsModel

    private init() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("SwivelPreview-\(UUID())")
        let manager = ProfileManager(home: home, cleanStaging: false, keychainReader: { "" })
        let records = QuotaRecordStore(url: home.appendingPathComponent("records.json"))
        let secrets = SecretStore(keychain: PreviewKeychain(), secretsURL: home.appendingPathComponent("secrets.json"),
                                  lockURL: home.appendingPathComponent("secrets.lock"))
        let profiles = ["alex@example.com", "casey@example.com", "sam@example.com"]
        let emptyManager = ProfileManager(home: home.appendingPathComponent("empty"), cleanStaging: false, keychainReader: { "" })
        emptyLocal = LocalQuotaStore(manager: emptyManager, records: records, logins: [])
        emptyGateways = GatewaySettingsModel(manager: emptyManager, secretStore: secrets, onChange: {})
        for name in profiles {
            let directory = manager.support.appendingPathComponent("Swivel/profiles/\(name)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try manager.setStateValue("activeProfile", profiles[0])
        try manager.setStateValue("syncDirOverrides", [profiles[0]: home.path, profiles[1]: home.path])
        try manager.saveGateways([Gateway(id: "demo", name: "工作 Gateway", baseURL: "https://example.com",
                                          authScheme: "bearer", colorHex: nil)])
        try manager.setStateValue("quickSources", [
            ["id": "quick", "name": "工作", "url": "https://quick.example.com"]
        ])
        try manager.setStateValue("cpaSources", [
            ["id": "team", "name": "Team", "baseURL": "https://team.example.com"],
            ["id": "lab", "name": "Lab", "baseURL": "https://lab.example.com"]
        ])
        try manager.setStateValue("apiSources", [
            ["id": "go", "name": "开发", "kind": APIKind.opencode.rawValue],
            ["id": "demo-api", "name": "个人", "kind": APIKind.deepseek.rawValue]
        ])
        let logins = ["work", "home"].map { name in
            LocalLogin(id: "agy:\(name)", name: name, kind: "antigravity", isPresent: { true },
                       read: { throw CocoaError(.fileReadNoPermission) })
        }
        try manager.saveLocalLogins(logins.map {
            LocalLoginSelection(id: $0.id, name: "\($0.name)@example.com", kind: $0.kind)
        })
        try manager.saveLocalLoginDetails(["agy:work": .init(displayName: "工作", plan: "Ultra"),
                                           "agy:home": .init(displayName: "个人", plan: "Pro")])
        let now = Date()
        let windows = [CPAQuotaBucket(window: "five_hour", remainingFraction: 0.68, resetTime: now.addingTimeInterval(7200)),
                       CPAQuotaBucket(window: "seven_day", remainingFraction: 0.32, resetTime: now.addingTimeInterval(172800))]
        records.mutate { file in
            let entries = [CPAAccountList.Entry(id: "one", kind: "codex", email: profiles[0]),
                           CPAAccountList.Entry(id: "two", kind: "claude", email: profiles[1])]
            _ = file.acceptAccounts(entries, kind: .cpa, id: "team")
            func quota(_ plan: String?, _ name: String) -> QuotaRecord {
                QuotaRecord(fetchedAt: now, plan: plan, groups: [.init(name: name, buckets: windows)])
            }
            for name in profiles {
                file.records[QuotaRecordStore.claudeKey(name)] = quota(nil, "Claude")
            }
            for login in logins {
                file.records[QuotaRecordStore.localKey(login.id)] = quota(login.name == "work" ? "Ultra" : "Pro", "Gemini")
            }
            file.records[QuotaRecordStore.cpaKey("team", "one")] = quota("Plus", "Codex")
            file.records[QuotaRecordStore.cpaKey("team", "two")] = quota("Pro", "Claude")
            let subscription = zip(["5h", "7d"], windows).map { label, bucket in
                CPAQuotaBucket(window: label, remainingFraction: bucket.remainingFraction, resetTime: bucket.resetTime)
            }
            file.records[QuotaRecordStore.apiKey("go")] = QuotaRecord(fetchedAt: now, plan: "Go", subscriptionWindows: subscription)
            file.records[QuotaRecordStore.apiKey("demo-api")] = QuotaRecord(fetchedAt: now, balance: 23.45)
        }
        local = LocalQuotaStore(manager: manager, records: records, logins: logins)
        local.previewDetectedLogins()
        store = CPAStore(manager: manager, secrets: secrets, records: records)
        cpa = CPASettingsModel(store: store, section: .cpa, importRoot: home)
        api = CPASettingsModel(store: store, section: .api, importRoot: home)
        sync = SyncSettingsModel(manager: manager, onSyncNow: {}, onRestore: {})
        longSync = SyncSettingsModel(manager: manager, onSyncNow: {}, onRestore: {})
        sync.loadPreview()
        longSync.loadPreview()
        longSync.rows += (1...14).map { index in
            .init(name: "long-account-name-\(index)@example.com", isActive: false, dir: nil, note: "", userDisabled: true)
        }
        gateways = GatewaySettingsModel(manager: manager, secretStore: secrets, onChange: {})
        gateways.reload()
        model = SwivelViewModel(manager: manager, statusChecker: ClaudeStatusChecker(), records: records,
                                usageExportURL: home.appendingPathComponent("usage.json"))
        model.refresh()
    }
}

extension View {
    func previewCanvas() -> some View {
        fixedSize().background(Color(nsColor: .windowBackgroundColor)).allowsHitTesting(false)
    }
}
#endif

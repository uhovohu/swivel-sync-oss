import AppKit
import SwiftUI

/// The gateway list and its keys. Shared by the settings window and the
/// popover's row menu; the secrets file is read only when the window opens or a
/// key is needed.
@MainActor
final class GatewaySettingsModel: ObservableObject {
    @Published private(set) var gateways: [Gateway] = []
    @Published private(set) var secrets: [String: String] = [:]
    @Published private(set) var checks: [String: ConnectionCheck] = [:]
    @Published private(set) var secretError: String?
    @Published var draft: GatewayDraft?

    let manager: ProfileManager
    private let secretStore: SecretStore
    /// Tell the popover the list changed.
    private let onChange: () -> Void

    init(manager: ProfileManager, secretStore: SecretStore, onChange: @escaping () -> Void) {
        self.manager = manager
        self.secretStore = secretStore
        self.onChange = onChange
    }

    func reload() {
        gateways = manager.gateways()
        secretError = nil
        secretStore.invalidate()
        do {
            var read: [String: String] = [:]
            for gateway in gateways { read[gateway.id] = try secretStore.secret(for: gateway.id) }
            secrets = read
        } catch {
            secrets = [:]
            secretError = "无法读取密钥文件：\(error.localizedDescription)"
        }
    }

    func secret(for id: String) throws -> String {
        try secretStore.secret(for: id)
    }

    func test(_ gateway: Gateway) {
        let id = gateway.id
        if case .testing = checks[id] { return }
        guard let secret = secrets[id], !secret.isEmpty else {
            checks[id] = .failed(secretError ?? "未读取密钥")
            return
        }
        let pending = ConnectionCheck.testing(UUID())
        checks[id] = pending
        Task {
            let result = await GatewayClient.test(baseURL: gateway.baseURL, apiKey: secret, authScheme: gateway.authScheme)
            guard checks[id] == pending else { return }
            recordCheck(id, result)
        }
    }

    func recordCheck(_ id: String, _ result: Result<String, Error>) {
        switch result {
        case .success(let scheme): checks[id] = .connected("连接成功 · 认证方式 \(scheme)")
        case .failure(let error): checks[id] = .failed(error.localizedDescription)
        }
    }

    /// Save the list as changed by `change`.
    func update(_ change: (inout [Gateway]) -> Void) throws {
        var list = manager.gateways()
        change(&list)
        try manager.saveGateways(list)
        gateways = list
        onChange()
    }

    func reorder(_ ids: [String]) throws {
        try update { list in
            guard let reordered = SettingsOrdering.reorder(list, ids: ids) else { return }
            list = reordered
        }
    }

    /// Used by the main popover's existing per-item ordering commands.
    func move(_ id: String, by offset: Int) throws {
        try update { list in
            guard let i = list.firstIndex(where: { $0.id == id }), list.indices.contains(i + offset) else { return }
            list.swapAt(i, i + offset)
        }
    }

    func remove(_ id: String) throws {
        guard manager.activeGateway() != id else { throw GatewayError("这个 Gateway 正在使用，先切到别处再删除。") }
        try update { $0.removeAll { $0.id == id } }
        try secretStore.set(nil, for: id)
        secrets[id] = nil
        checks[id] = nil
    }

    /// Save a gateway and its key. Editing the one in use rewrites Swivel's
    /// Claude config file too; returns true when that happened.
    func save(_ gateway: Gateway, secret: String) throws -> Bool {
        let previous = manager.gateways().first { $0.id == gateway.id }
        let previousSecret = secrets[gateway.id] ?? (try? secretStore.secret(for: gateway.id))
        try secretStore.set(secret, for: gateway.id)
        try update { list in
            if let i = list.firstIndex(where: { $0.id == gateway.id }) { list[i] = gateway } else { list.append(gateway) }
        }
        secrets[gateway.id] = secret
        guard manager.activeGateway() == gateway.id,
              previous?.baseURL != gateway.baseURL || previous?.authScheme != gateway.authScheme
                || previousSecret != secret else { return false }
        try DesktopGatewayConfig.writeSwivelConfig(gateway, apiKey: secret, support: manager.support)
        return true
    }
}

struct GatewayDraft: Identifiable {
    var id: String
    var name: String
    var baseURL: String
    var secret: String
    var authScheme: String?

    init(gateway: Gateway? = nil, secret: String = "") {
        id = gateway?.id ?? UUID().uuidString
        name = gateway?.name ?? ""
        baseURL = gateway?.baseURL ?? "https://"
        self.secret = secret
        authScheme = gateway?.authScheme
    }
}

@MainActor
struct GatewaySettingsView: View {
    @ObservedObject var model: GatewaySettingsModel

    var body: some View {
        SettingsList(
            title: "Gateway",
            notice: model.secretError,
            items: model.gateways,
            empty: "无 Gateway",
            add: { model.draft = GatewayDraft() },
            remove: remove,
            onReorder: { ids in Dialogs.savingAlert { try model.reorder(ids) } },
            onAction: model.test,
            row: row,
            onEdit: { gateway in
                model.draft = GatewayDraft(gateway: gateway, secret: model.secrets[gateway.id] ?? "")
            }
        ) {
            SettingsPageHelpButton()
        }
        .sheet(item: $model.draft) { draft in
            GatewayForm(model: model, draft: draft)
        }
    }

    private func remove(_ gateway: Gateway) {
        if model.manager.activeGateway() == gateway.id {
            Dialogs.alert("不能删除正在使用的 Gateway", style: .informational, detail: "先切到别的 Gateway 或 Claude 账号，再删除。")
            return
        }
        guard Dialogs.confirm(title: "删除 Gateway？", message: "「\(gateway.name)」的配置和密钥将被移除。",
                              confirmTitle: "删除") else { return }
        Dialogs.savingAlert { try model.remove(gateway.id) }
    }

    private func row(_ gateway: Gateway) -> SettingsListRow {
        model.checks[gateway.id]?.row(title: gateway.name, errorWidth: 160)
            ?? SettingsListRow(title: gateway.name, status: "未测试")
    }
}

@MainActor
struct GatewayForm: View {
    @ObservedObject var model: GatewaySettingsModel
    @State var draft: GatewayDraft
    @Environment(\.dismiss) private var dismiss
    @State private var isTesting = false
    @State private var message: String?
    private var url: String { CPAAddress.normalized(draft.baseURL) }
    private var secret: String { draft.secret.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        ConnectionEditorSheet(name: $draft.name, address: $draft.baseURL, secret: $draft.secret,
                              message: message, isTesting: isTesting, validAddress: CPAAddress.isValid(url),
                              emptyAddress: url.isEmpty, save: { Task { await save() } })
            .onChange(of: draft.baseURL) { _ in message = nil }
            .onChange(of: draft.secret) { _ in message = nil }
    }

    private func save() async {
        guard !isTesting else { return }
        isTesting = true
        defer { isTesting = false }
        message = nil
        let result = await GatewayClient.test(baseURL: url, apiKey: secret)
        if case .failure(let error) = result {
            guard Dialogs.confirm(title: "连接测试没通过，仍然保存？", message: error.localizedDescription, confirmTitle: "仍然保存") else { return }
        }
        let scheme = try? result.get()
        let previous = model.gateways.first { $0.id == draft.id }
        let gateway = Gateway(id: draft.id, name: draft.name.trimmingCharacters(in: .whitespacesAndNewlines),
                              baseURL: url, authScheme: scheme ?? draft.authScheme ?? "x-api-key",
                              colorHex: previous?.colorHex)
        do {
            let rewrote = try model.save(gateway, secret: secret)
            model.recordCheck(gateway.id, result)
            dismiss()
            if rewrote {
                Dialogs.alert("已保存", style: .informational, detail: "改动在下次切换或重开 Claude 后生效。")
            }
        } catch {
            message = error.localizedDescription
        }
    }
}

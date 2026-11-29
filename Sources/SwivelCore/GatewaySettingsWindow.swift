import AppKit
import SwiftUI

/// The gateway list and its keys. Shared by the settings window and the
/// popover's row menu; the Keychain is read only when the window opens or a
/// key is needed.
@MainActor
final class GatewaySettingsModel: ObservableObject {
    @Published private(set) var gateways: [Gateway] = []
    @Published private(set) var secrets: [String: String] = [:]
    /// This session's connection results: message, succeeded.
    @Published private(set) var checks: [String: (String, Bool)] = [:]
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
            secretError = "无法读取钥匙串：\(error.localizedDescription)"
        }
    }

    func secret(for id: String) throws -> String {
        try secretStore.secret(for: id)
    }

    func recordCheck(_ id: String, _ message: String, ok: Bool) { checks[id] = (message, ok) }

    /// Save the list as changed by `change`.
    func update(_ change: (inout [Gateway]) -> Void) throws {
        var list = manager.gateways()
        change(&list)
        try manager.saveGateways(list)
        gateways = list
        onChange()
    }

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
    @discardableResult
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
    var isNew: Bool

    init(gateway: Gateway? = nil, secret: String = "") {
        id = gateway?.id ?? UUID().uuidString
        name = gateway?.name ?? ""
        baseURL = gateway?.baseURL ?? "https://"
        self.secret = secret
        authScheme = gateway?.authScheme
        isNew = gateway == nil
    }
}

@MainActor
private struct GatewaySettingsView: View {
    @ObservedObject var model: GatewaySettingsModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let error = model.secretError {
                    Text(error).font(.system(size: 12)).foregroundStyle(Color(.systemOrange))
                }
                Text("Gateway（第三方推理）").font(.system(size: 12)).foregroundStyle(.secondary)
                VStack(spacing: 0) {
                    if model.gateways.isEmpty {
                        HStack { Text("还没有添加 Gateway").foregroundStyle(.secondary); Spacer() }
                            .font(.system(size: 12)).padding(10)
                    }
                    ForEach(Array(model.gateways.enumerated()), id: \.element.id) { index, gateway in
                        if index > 0 { Divider() }
                        row(gateway, index: index)
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8).stroke(Color(.separatorColor)))
                Button("添加 Gateway…") { model.draft = GatewayDraft() }
            }
            .padding(18)
        }
        .frame(width: 560, height: min(420, 100 + CGFloat(max(1, model.gateways.count)) * 58
                                       + (model.secretError == nil ? 0 : 40)))
        .sheet(item: $model.draft) { draft in
            GatewayForm(model: model, draft: draft)
        }
    }

    private func row(_ gateway: Gateway, index: Int) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(gateway.name).font(.system(size: 13))
                let secret = model.secrets[gateway.id] ?? ""
                Text(gateway.baseURL + (secret.isEmpty ? " · 未读取密钥" : " · 密钥尾号 \(secret.suffix(4))"))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(gateway.baseURL)
            }
            Spacer(minLength: 4)
            status(gateway.id)
            HStack(spacing: 5) {
                Button { perform { try model.move(gateway.id, by: -1) } } label: { Image(systemName: "chevron.up") }
                    .disabled(index == 0).help("上移").accessibilityLabel("上移")
                Button { perform { try model.move(gateway.id, by: 1) } } label: { Image(systemName: "chevron.down") }
                    .disabled(index == model.gateways.count - 1).help("下移").accessibilityLabel("下移")
                Button("编辑…") {
                    model.draft = GatewayDraft(gateway: gateway, secret: model.secrets[gateway.id] ?? "")
                }
                Button {
                    if model.manager.activeGateway() == gateway.id {
                        Dialogs.alert("不能删除正在使用的 Gateway", style: .informational, detail: "先切到别的 Gateway 或 Claude 账号，再删除。")
                        return
                    }
                    guard Dialogs.confirm(title: "删除 Gateway「\(gateway.name)」？", message: "会移除它的配置和密钥。",
                                          confirmTitle: "删除") else { return }
                    perform { try model.remove(gateway.id) }
                } label: { Image(systemName: "trash") }
                    .help("删除").accessibilityLabel("删除")
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 10).padding(.vertical, 9)
    }

    @ViewBuilder
    private func status(_ id: String) -> some View {
        if let check = model.checks[id] {
            Text(check.1 ? "已连接" : check.0)
                .foregroundStyle(check.1 ? Color(.systemGreen) : Color(.systemOrange))
                .font(.system(size: 11)).lineLimit(1).frame(maxWidth: 105).help(check.0)
        } else {
            Text("尚未测试").foregroundStyle(Color.secondary).font(.system(size: 11))
        }
    }

    private func perform(_ operation: () throws -> Void) {
        do { try operation() }
        catch { Dialogs.alert("无法保存设置", style: .warning, detail: error.localizedDescription) }
    }
}

@MainActor
private struct GatewayForm: View {
    @ObservedObject var model: GatewaySettingsModel
    @State var draft: GatewayDraft
    @Environment(\.dismiss) private var dismiss
    @State private var isTesting = false
    @State private var message: String?
    /// The current address and key have been tested; `scheme` is what worked.
    @State private var tested = false
    @State private var scheme: String?

    private var url: String { CPAAddress.normalized(draft.baseURL) }
    private var secret: String { draft.secret.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var validationError: String? {
        if draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "请填写名称。" }
        guard CPAAddress.isValid(url) else { return "地址须为有效的 https:// 地址。" }
        if secret.isEmpty { return "请填写密钥。" }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(draft.isNew ? "添加 Gateway" : "编辑 Gateway").font(.headline)
            Form {
                TextField("名称", text: $draft.name)
                TextField("地址", text: $draft.baseURL)
                SecureField("密钥", text: $draft.secret)
            }
            .textFieldStyle(.roundedBorder)
            .disabled(isTesting)
            Text(message ?? validationError ?? "密钥保存在 Mac 钥匙串中。")
                .font(.system(size: 12))
                .foregroundStyle(message == nil ? Color.secondary
                                 : (scheme != nil ? Color(.systemGreen) : Color(.systemOrange)))
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("测试连接") { Task { await test() } }.disabled(validationError != nil || isTesting)
                if isTesting { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") { Task { await save() } }.keyboardShortcut(.defaultAction)
                    .disabled(validationError != nil || isTesting)
            }
        }
        .padding(18).frame(width: 460)
        .onChange(of: draft.baseURL) { _ in clearTest() }
        .onChange(of: draft.secret) { _ in clearTest() }
    }

    private func clearTest() { message = nil; tested = false; scheme = nil }

    private func test() async {
        isTesting = true
        message = nil
        switch await GatewayClient.test(baseURL: url, apiKey: secret) {
        case .success(let worked):
            scheme = worked
            message = "连接成功 · 认证方式 \(worked)"
        case .failure(let error):
            scheme = nil
            message = error.localizedDescription
        }
        tested = true
        isTesting = false
    }

    private func save() async {
        if !tested { await test() }
        if scheme == nil {
            guard Dialogs.confirm(title: "连接测试没通过，仍然保存？", message: message ?? "", confirmTitle: "仍然保存") else { return }
        }
        let previous = model.gateways.first { $0.id == draft.id }
        let gateway = Gateway(id: draft.id, name: draft.name.trimmingCharacters(in: .whitespacesAndNewlines),
                              baseURL: url, authScheme: scheme ?? draft.authScheme ?? "x-api-key",
                              colorHex: previous?.colorHex)
        do {
            let rewrote = try model.save(gateway, secret: secret)
            if let scheme { model.recordCheck(gateway.id, "连接成功 · 认证方式 \(scheme)", ok: true) }
            else { model.recordCheck(gateway.id, message ?? "连接失败", ok: false) }
            dismiss()
            if rewrote {
                Dialogs.alert("已保存", style: .informational, detail: "改动在下次切换或重开 Claude 后生效。")
            }
        } catch {
            message = error.localizedDescription
        }
    }
}

/// Keeps a single native Gateway settings window alive.
@MainActor
final class GatewaySettingsWindow {
    private let managed = ManagedWindow()

    func show(model: GatewaySettingsModel, addNew: Bool = false) {
        model.reload()
        if addNew { model.draft = GatewayDraft() }
        managed.show(title: "Gateway 设置") { GatewaySettingsView(model: model) }
    }
}

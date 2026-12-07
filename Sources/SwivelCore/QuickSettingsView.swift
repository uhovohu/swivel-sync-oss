import SwiftUI

private struct QuickSettingsDraft: Identifiable, Equatable {
    var id: String
    var name: String
    var url: String
    var secret: String
    var isNew: Bool

    init(source: QuickSource? = nil, secret: String = "") {
        id = source?.id ?? UUID().uuidString
        name = source?.name ?? ""
        url = source?.url ?? "https://"
        self.secret = secret
        isNew = source == nil
    }
}

@MainActor
struct QuickSettingsView: View {
    @ObservedObject var model: CPASettingsModel
    @ObservedObject var store: CPAStore
    @State private var draft: QuickSettingsDraft?
    @State private var reorder = SettingsReorderState()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSectionTitle("AWS Quick")
                .padding(.top, 20)
                .padding(.bottom, 6)
            SettingsGroup {
                let sources = SettingsOrdering.reorder(
                    store.quickSources, ids: reorder.orderedIDs ?? store.quickSources.map(\.id)
                ) ?? store.quickSources
                ForEach(Array(sources.enumerated()), id: \.element.id) { index, source in
                    if index > 0 { Divider() }
                    row(source)
                }
                if !store.quickSources.isEmpty { Divider() }
                SettingsAddRow(title: "添加 AWS Quick…") { draft = QuickSettingsDraft() }
            }
        }
        .padding(.horizontal, 26)
        .padding(.bottom, 22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(item: $draft) { draft in
            QuickSettingsForm(model: model, draft: draft)
        }
    }

    private func row(_ source: QuickSource) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(source.name).font(.system(size: 13))
                    status(source)
                }
                Text(detail(source)).font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(source.url)
            }
            Spacer(minLength: 4)
            HStack(spacing: 12) {
                SettingsIconButton("square.and.pencil", help: "编辑") {
                    draft = QuickSettingsDraft(source: source, secret: model.secrets[source.id] ?? "")
                }
                SettingsIconButton("trash", help: "删除") {
                    guard Dialogs.confirm(title: "删除 AWS Quick「\(source.name)」？",
                                          message: "会移除这条 AWS Quick 的配置和密钥。",
                                          confirmTitle: "删除") else { return }
                    perform { try store.removeQuick(id: source.id) }
                }
            }
        }
        .settingsRow()
        .settingsReorderable(id: source.id, ids: store.quickSources.map(\.id), state: $reorder) { ids in
            perform { try store.reorderQuick(ids) }
        }
    }

    private func detail(_ source: QuickSource) -> String {
        if let count = store.quickResult(source.id)?.accounts.count {
            return "\(source.url) · \(count) 账号"
        }
        if let count = model.connectionChecks[source.id]?.accountCount {
            return "\(source.url) · \(count) 账号"
        }
        let secret = model.secrets[source.id] ?? ""
        return source.url + (secret.isEmpty ? " · 未读取密钥" : " · 密钥尾号 \(secret.suffix(4))")
    }

    @ViewBuilder
    private func status(_ source: QuickSource) -> some View {
        if let error = store.quickResult(source.id)?.error {
            Text(error).foregroundStyle(.secondary)
                .font(.system(size: 11)).lineLimit(1).frame(maxWidth: 140).help(error)
        } else if store.quickResult(source.id)?.fetchedAt != nil || model.connectionChecks[source.id] != nil {
            Text("已连接").foregroundStyle(.secondary).font(.system(size: 11))
        } else {
            Text("尚未查询").foregroundStyle(Color.secondary).font(.system(size: 11))
        }
    }

    private func perform(_ operation: () throws -> Void) {
        do { try operation() }
        catch { Dialogs.alert("无法保存设置", style: .warning, detail: error.localizedDescription) }
    }
}

@MainActor
private struct QuickSettingsForm: View {
    @ObservedObject var model: CPASettingsModel
    @State var draft: QuickSettingsDraft
    @Environment(\.dismiss) private var dismiss
    @State private var isTesting = false
    @State private var message: String?
    @State private var succeeded = false
    @State private var testedAccountCount: Int?

    private var url: String { draft.url.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var secret: String { draft.secret.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var validationError: String? {
        if draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "请填写名称。" }
        guard CPAAddress.url(url, allowsQuery: true) != nil else { return "地址须为有效的 https:// 地址。" }
        if secret.isEmpty { return "请填写密钥。" }
        return nil
    }

    private var source: QuickSource {
        QuickSource(id: draft.id, name: draft.name.trimmingCharacters(in: .whitespacesAndNewlines), url: url)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(draft.isNew ? "添加 AWS Quick" : "编辑 AWS Quick").font(.headline)
            Form {
                TextField("名称", text: $draft.name)
                TextField("地址", text: $draft.url)
                SecureField("密钥", text: $draft.secret)
            }
            .textFieldStyle(.roundedBorder)
            .disabled(isTesting)
            Text(message ?? validationError ?? "密钥保存在 ~/.swivel/secrets.json 中。")
                .font(.system(size: 12))
                .foregroundStyle(message == nil ? Color.secondary
                                 : (succeeded ? Color(.systemGreen) : Color(.systemOrange)))
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("测试连接") { testConnection() }.disabled(validationError != nil || isTesting)
                if isTesting { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") { save() }.keyboardShortcut(.defaultAction)
                    .disabled(validationError != nil || isTesting)
            }
        }
        .padding(18).frame(width: 460)
        .onChange(of: draft) { _ in clearFeedback() }
    }

    private func clearFeedback() { message = nil; succeeded = false; testedAccountCount = nil }

    private func testConnection() {
        isTesting = true
        message = nil
        let testedSource = source
        let testedSecret = secret
        Task {
            do {
                let count = try await CPAQuotaClient().fetchQuick(source: testedSource, secret: testedSecret).accounts.count
                succeeded = true
                testedAccountCount = count
                message = "已连接 · \(count) 账号"
            } catch {
                succeeded = false
                message = error.localizedDescription
            }
            isTesting = false
        }
    }

    private func save() {
        do {
            try model.save(quick: source, secret: secret)
            if succeeded, let message {
                model.recordCheck(id: source.id, message: message, accountCount: testedAccountCount)
            }
            dismiss()
        } catch {
            succeeded = false
            message = error.localizedDescription
        }
    }
}

import AppKit
import SwiftUI

/// Swivel Sync: the "同步设置" window — which accounts take part in the
/// sidebar list sync, and how the sync behaves.
final class SyncSettingsModel: ObservableObject {
    struct Row: Identifiable {
        let name: String
        let isActive: Bool
        let dir: URL?
        let note: String
        var userDisabled: Bool
        // A missing official folder still participates until explicitly unticked.
        var enabled: Bool { !userDisabled && (dir != nil || !isThirdParty) }
        var id: String { name }
        var isThirdParty: Bool { name == SyncEngine.thirdPartyName }
    }

    private let manager: ProfileManager
    let onSyncNow: () -> Void
    let onRestore: () -> Void
    var backupRoot: URL { SyncEngine.backupRoot(for: manager) }

    @Published var rows: [Row] = []
    @Published var onSwitch = true
    @Published var failAbort = true
    @Published var deletes = true
    @Published var notify = false
    @Published var keep = 10

    static let keepChoices = [5, 10, 20, 50]

    init(manager: ProfileManager, onSyncNow: @escaping () -> Void, onRestore: @escaping () -> Void) {
        self.manager = manager
        self.onSyncNow = onSyncNow
        self.onRestore = onRestore
        reload()
    }

    func reload() {
        let disabled = manager.syncDisabledSides()
        // In gateway mode Claude-3p is the side in use, not activeProfile
        // (the official account parked while the gateway is active).
        let active = manager.activeGateway() != nil ? SyncEngine.thirdPartyName : manager.activeProfile()
        rows = SyncEngine.discoverSides(manager: manager).map { side in
            Row(name: side.name, isActive: side.name == active, dir: side.dir,
                note: side.note, userDisabled: disabled.contains(side.name))
        }
        onSwitch = manager.syncOnSwitch
        failAbort = manager.syncFailAbort
        deletes = manager.syncDeletes
        notify = manager.syncNotify
        keep = manager.syncBackupKeep() ?? 10
    }

    func setEnabled(_ name: String, _ on: Bool) {
        guard let i = rows.firstIndex(where: { $0.name == name }) else { return }
        if on {
            if rows[i].isThirdParty {
                let ok = Dialogs.confirm(
                    title: "勾选 Claude-3p 参与同步？",
                    message: "需要打开并使用过 3p 模式才能勾选同步。3p 的侧边栏在另一个数据目录里，没用过 3p 模式时那里没有对话卡片。",
                    confirmTitle: "勾选"
                )
                if !ok { return }
            }
            if rows[i].dir == nil {
                Dialogs.alert("还不能勾选 \(rows[i].name)", style: .warning, detail: rows[i].note)
                return
            }
        }
        // Only an explicit click reaches here; a missing folder alone never
        // writes syncDisabled.
        guard rows[i].enabled != on else { return }
        rows[i].userDisabled = !on

        var disabled = manager.syncDisabledSides()
        disabled.removeAll { $0 == name }
        if !on {
            disabled.append(name)
        }
        try? manager.setStateValue("syncDisabled", disabled)
    }

    func chooseFolder(for name: String) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = "选择 \(name) 的侧边栏文件夹（里面有 local_*.json）"
        panel.directoryURL = manager.home
            .appendingPathComponent("Library/Application Support/Claude/claude-code-sessions")
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var o = manager.syncDirOverrides()
        o[name] = url.path
        try? manager.setStateValue("syncDirOverrides", o)
        reload()
    }

    func set<Value: Equatable>(_ property: ReferenceWritableKeyPath<SyncSettingsModel, Value>,
                               _ key: String, _ value: Value) {
        guard self[keyPath: property] != value else { return }
        self[keyPath: property] = value
        try? manager.setStateValue(key, value)
    }
}

struct SyncSettingsView: View {
    @ObservedObject var model: SyncSettingsModel
    @State private var showThirdPartyInfo = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("参与同步的账号")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)

            VStack(spacing: 0) {
                ForEach(model.rows) { row in
                    if row.id != model.rows.first?.id { Divider() }
                    accountRow(row)
                }
            }
            .background(RoundedRectangle(cornerRadius: 8).stroke(Color(.separatorColor)))

            Text("选项")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 8) {
                Toggle("切换账号时自动同步", isOn: Binding(get: { model.onSwitch }, set: { model.set(\.onSwitch, "syncOnSwitch", $0) }))
                HStack {
                    Text("同步失败时")
                    Picker("", selection: Binding(get: { model.failAbort }, set: { model.set(\.failAbort, "syncFailAbort", $0) })) {
                        Text("取消切换，回到原账号").tag(true)
                        Text("照常切换，只提示").tag(false)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                Toggle("同步删除（一边删了，其他边也删）", isOn: Binding(get: { model.deletes }, set: { model.set(\.deletes, "syncDeletes", $0) }))
                Toggle("完成后显示通知", isOn: Binding(get: { model.notify }, set: { model.set(\.notify, "syncNotify", $0) }))
                HStack {
                    Text("备份保留最近")
                    Picker("", selection: Binding(get: { model.keep }, set: { model.set(\.keep, "backupKeep", $0) })) {
                        ForEach(SyncSettingsModel.keepChoices, id: \.self) { Text("\($0)").tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    Text("次")
                }
            }
            .font(.system(size: 13))

            HStack {
                Spacer()
                Button("恢复备份…") { model.onRestore() }
                Button("打开备份文件夹") {
                    try? FileManager.default.createDirectory(at: model.backupRoot, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(model.backupRoot)
                }
                Button("立即同步") { model.onSyncNow() }
            }
        }
        .padding(18)
        .frame(width: 440)
    }

    private func accountRow(_ row: SyncSettingsModel.Row) -> some View {
        HStack(spacing: 8) {
            Toggle("", isOn: Binding(get: { row.enabled }, set: { model.setEnabled(row.name, $0) }))
                .labelsHidden()
                .toggleStyle(.checkbox)
            Text(row.name)
                .font(.system(size: 13, weight: row.isActive ? .semibold : .regular))
            if row.isActive {
                Text("当前").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            if row.isThirdParty {
                Button { showThirdPartyInfo.toggle() } label: {
                    Image(systemName: "info.circle").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showThirdPartyInfo, arrowEdge: .bottom) {
                    Text("Claude-3p 是第三方模式，它的侧边栏存在另一个数据目录里。\n需要打开并使用过 3p 模式，才能勾选同步。")
                        .font(.system(size: 12))
                        .padding(12)
                        .frame(width: 260)
                }
            }
            Spacer()
            if let dir = row.dir {
                Text("已找到")
                    .font(.system(size: 11))
                    .foregroundStyle(Color(.systemGreen))
                    .help(dir.path)
            } else {
                Text(row.userDisabled ? "未找到，已取消勾选" : "未找到")
                    .font(.system(size: 11))
                    .foregroundStyle(row.userDisabled ? Color.secondary : Color(.systemOrange))
                    .help(row.note)
                Button("选择…") { model.chooseFolder(for: row.name) }
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }
}

/// Owns the single settings window; re-showing it reloads the account list.
final class SyncSettingsWindow {
    private let managed = ManagedWindow()
    private var model: SyncSettingsModel?

    func show(manager: ProfileManager, onSyncNow: @escaping () -> Void, onRestore: @escaping () -> Void) {
        model?.reload()
        managed.show(title: "同步设置") {
            let model = SyncSettingsModel(manager: manager, onSyncNow: onSyncNow, onRestore: onRestore)
            self.model = model
            return SyncSettingsView(model: model)
        }
    }

    func close() { managed.close() }
}

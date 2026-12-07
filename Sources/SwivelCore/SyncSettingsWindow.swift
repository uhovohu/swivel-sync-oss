import AppKit
import SwiftUI

/// Which accounts take part in sidebar list sync, and how sync behaves.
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
    @State private var showAccounts = false
    @State private var showThirdPartyInfo = false
    @State private var showDeleteInfo = false
    @State private var showFailureInfo = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSectionTitle("侧边栏同步")
                .padding(.bottom, 6)
            SettingsGroup {
                HStack {
                    Text("切换账号时自动同步")
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { model.onSwitch },
                        set: { model.set(\.onSwitch, "syncOnSwitch", $0) }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                }
                .settingsRow()
                Divider()
                HStack {
                    Text("同步账号")
                    Spacer()
                    Button { showAccounts.toggle() } label: {
                        HStack(spacing: 4) {
                            Text("已选 \(model.rows.filter(\.enabled).count) 个")
                            Image(systemName: "chevron.down").font(.system(size: 10))
                        }
                    }
                    .controlSize(.small)
                    .popover(isPresented: $showAccounts, arrowEdge: .bottom) {
                        accountPicker
                    }
                }
                .settingsRow()
                Divider()
                HStack(spacing: 6) {
                    Text("同步删除")
                    SettingsIconButton("info.circle", help: "说明") { showDeleteInfo.toggle() }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { model.deletes },
                        set: { model.set(\.deletes, "syncDeletes", $0) }
                    ))
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                }
                .settingsRow()
                if showDeleteInfo {
                    inlineNote("一个账号的侧边栏里删掉的对话，同步时其他账号里也一起删掉。")
                }
                Divider()
                HStack(spacing: 6) {
                    Text("同步失败时")
                    SettingsIconButton("info.circle", help: "说明") { showFailureInfo.toggle() }
                    Spacer()
                    Picker("", selection: Binding(
                        get: { model.failAbort },
                        set: { model.set(\.failAbort, "syncFailAbort", $0) }
                    )) {
                        Text("继续切换").tag(false)
                        Text("留在原账号").tag(true)
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                }
                .settingsRow()
                if showFailureInfo {
                    inlineNote("继续切换：照样切到新账号，只弹一条提示。\n留在原账号：取消这次切换。")
                }
                Divider()
                HStack {
                    Text("备份保留")
                    Spacer()
                    Picker("", selection: Binding(
                        get: { model.keep },
                        set: { model.set(\.keep, "backupKeep", $0) }
                    )) {
                        ForEach(SyncSettingsModel.keepChoices, id: \.self) {
                            Text("\($0) 份").tag($0)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                }
                .settingsRow()
                Divider()
                HStack {
                    Text("完成后显示通知")
                    Spacer()
                    Toggle("", isOn: Binding(get: { model.notify }, set: { model.set(\.notify, "syncNotify", $0) }))
                        .toggleStyle(.switch)
                        .labelsHidden()
                }
                .settingsRow()
                Divider()
                HStack(spacing: 8) {
                    Button("立即同步") { model.onSyncNow() }
                    Button("恢复备份…") { model.onRestore() }
                    Button("打开备份文件夹") {
                        try? FileManager.default.createDirectory(at: model.backupRoot, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(model.backupRoot)
                    }
                }
                .controlSize(.small)
                .settingsRow()
            }
        }
        .font(.system(size: 13))
        .settingsPageContent(bottom: 0)
    }

    private var accountPicker: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(model.rows) { row in
                    if row.id != model.rows.first?.id { Divider() }
                    accountRow(row)
                    if row.isThirdParty && showThirdPartyInfo {
                        inlineNote("Claude-3p 是第三方模式，它的侧边栏存在另一个数据目录里。\n需要打开并使用过 3p 模式，才能勾选同步。")
                    }
                }
            }
        }
        .frame(width: 430)
        .frame(maxHeight: 380)
    }

    private func inlineNote(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 36)
            .padding(.trailing, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.035))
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
                SettingsIconButton("info.circle", help: "说明") { showThirdPartyInfo.toggle() }
            }
            Spacer()
            if let dir = row.dir {
                Text("已找到")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .help(dir.path)
            } else {
                Text(row.userDisabled ? "未找到，已取消勾选" : "未找到")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .help(row.note)
                Button("选择…") { model.chooseFolder(for: row.name) }
                    .controlSize(.small)
            }
        }
        .settingsRow()
    }
}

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
    private let discovery = DispatchQueue(label: "Swivel.sidebarDiscovery", qos: .userInitiated)
    private var generation = 0
    private var disabled = Set<String>()
    let onSyncNow: () -> Void
    let onRestore: () -> Void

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
    }

    @MainActor @discardableResult
    func reload() -> Task<Void, Never> {
        generation += 1
        let request = generation
        let state = manager.syncState()
        applyOptions(state)
        return Task { [weak self, discovery, manager] in
            let sides = await withCheckedContinuation { continuation in
                discovery.async {
                    continuation.resume(returning: SyncEngine.discoverSides(manager: manager, state: state))
                }
            }
            guard let self, self.generation == request else { return }
            self.applySides(sides, state: state)
        }
    }

    private func applyOptions(_ state: ProfileManager.SyncState) {
        disabled = state.disabled
        onSwitch = state.onSwitch
        failAbort = state.failAbort
        deletes = state.deletes
        notify = state.notify
        keep = state.keep ?? 10
    }

    private func applySides(_ sides: [SyncEngine.Side], state: ProfileManager.SyncState) {
        let active = state.gatewayActive ? SyncEngine.thirdPartyName : state.active
        rows = sides.map { side in
            Row(name: side.name, isActive: side.name == active, dir: side.dir,
                note: side.note, userDisabled: disabled.contains(side.name))
        }
    }

    #if DEBUG
    func loadPreview() {
        let state = manager.syncState()
        applyOptions(state)
        applySides(SyncEngine.discoverSides(manager: manager, state: state), state: state)
    }
    #endif

    func setEnabled(_ name: String, _ on: Bool) {
        guard let i = rows.firstIndex(where: { $0.name == name }) else { return }
        if on {
            if rows[i].isThirdParty {
                let ok = Dialogs.confirm(
                    title: "勾选 Gateway 参与同步？",
                    message: "Gateway 的侧边栏保存在独立的数据目录里。需要先打开并使用 Gateway 模式，生成对话卡片后才能勾选同步。",
                    confirmTitle: "勾选"
                )
                if !ok { return }
            }
            if rows[i].dir == nil {
                Dialogs.alert("还不能勾选 \(SyncEngine.displayName(name))", style: .warning, detail: rows[i].note)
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
        self.disabled = Set(disabled)
    }

    @MainActor func chooseFolder(for name: String) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = "选择 \(SyncEngine.displayName(name)) 的侧边栏文件夹（里面有 local_*.json）"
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
    let accountsModel: SwivelViewModel
    @State private var showAccounts = false

    var body: some View {
        SettingsCenteredForm {
            settingsFormRow("显示与查询：") {
                ClaudeAccountsControl(model: accountsModel)
            }
            Color.clear
                .frame(height: 0)
                .gridCellUnsizedAxes(.horizontal)
            settingsCheckboxRow(
                "侧边栏同步：",
                title: "切换账号时自动同步",
                isOn: Binding(
                    get: { model.onSwitch },
                    set: { model.set(\.onSwitch, "syncOnSwitch", $0) }
                )
            )
            settingsCheckboxRow(
                nil,
                title: "同步删除",
                isOn: Binding(
                    get: { model.deletes },
                    set: { model.set(\.deletes, "syncDeletes", $0) }
                ),
                caption: "其他账号同步移除已删除的对话。"
            )
            settingsCheckboxRow(
                nil,
                title: "完成通知",
                isOn: Binding(
                    get: { model.notify },
                    set: { model.set(\.notify, "syncNotify", $0) }
                )
            )
            settingsFormRow("同步账号：") {
                HStack(spacing: 10) {
                    Text("已选 \(model.rows.filter(\.enabled).count) 个")
                        .foregroundStyle(.secondary)
                    Button("编辑…") { showAccounts = true }
                }
                .sheet(isPresented: $showAccounts) {
                    SyncAccountsSheet(model: model)
                }
            }
            settingsFormRow("同步失败处理：") {
                Picker("", selection: Binding(
                    get: { model.failAbort },
                    set: { model.set(\.failAbort, "syncFailAbort", $0) }
                )) {
                    Text("继续切换").tag(false)
                    Text("停留当前账号").tag(true)
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
            }
            settingsFormRow("备份数量：") {
                HStack(spacing: 8) {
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
                    Button("恢复备份…") { model.onRestore() }
                }
            }
            settingsFormRow(nil) {
                Button("立即同步") { model.onSyncNow() }
            }
        }
    }
}

struct SyncAccountsSheet: View {
    @ObservedObject var model: SyncSettingsModel

    var body: some View {
        let hasGateway = model.rows.contains(where: \.isThirdParty)
        return SettingsTableSheet(title: "同步账号") {
            VStack(alignment: .leading, spacing: 8) {
                SyncAccountsTable(model: model, rows: model.rows)
                    .settingsBorderedTable()
                if hasGateway {
                    SettingsControlCaption("Gateway 的侧边栏保存在独立的数据目录里，需要先打开并使用 Gateway 模式，才能勾选同步。")
                }
            }
        }
    }
}

private struct SyncAccountsTable: NSViewRepresentable {
    static func columns() -> [SettingsTableColumnSpec] {
        [
            SettingsTableColumnSpec(id: "sync", title: "同步", width: 52, alignment: .center),
            SettingsTableColumnSpec(id: "account", title: "账号", headerIndent: 4),
            SettingsTableColumnSpec(id: "status", title: "状态", width: 202, headerIndent: 6),
        ]
    }

    let model: SyncSettingsModel
    let rows: [SyncSettingsModel.Row]

    func makeCoordinator() -> Coordinator { Coordinator(model: model, rows: rows) }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        SettingsTableBuilder.sheetSize(proposal, scroll: nsView)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let (scroll, table) = SettingsTableBuilder.makeScrollView(
            columns: Self.columns(),
            dataSource: context.coordinator,
            delegate: context.coordinator
        )
        context.coordinator.tableView = table
        table.reloadData()
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.update(model: model, rows: rows)
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var model: SyncSettingsModel
        var rows: [SyncSettingsModel.Row]
        weak var tableView: NSTableView?

        init(model: SyncSettingsModel, rows: [SyncSettingsModel.Row]) {
            self.model = model
            self.rows = rows
        }

        func update(model newModel: SyncSettingsModel, rows newRows: [SyncSettingsModel.Row]) {
            let sameShape = !rows.isEmpty && rows.map(\.id) == newRows.map(\.id)
            model = newModel
            rows = newRows
            guard let table = tableView else { return }
            guard sameShape else {
                table.reloadData()
                return
            }
            for row in 0..<rows.count {
                if let syncCell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? SettingsCheckboxCell {
                    configureSyncCheckbox(syncCell, row: row)
                }
                if let nameCell = table.view(atColumn: 1, row: row, makeIfNecessary: false) as? SyncAccountNameCell {
                    nameCell.configure(rows[row])
                }
                if let statusCell = table.view(atColumn: 2, row: row, makeIfNecessary: false) as? SyncStatusCell {
                    configureStatusCell(statusCell, row: row)
                }
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int {
            max(1, rows.count)
        }

        func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
            rows.isEmpty
        }

        // Return an explicit height so AppKit does not add +1 pt to the empty placeholder row.
        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            SettingsTableMetrics.rowHeight
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            if rows.isEmpty {
                return SettingsTableBuilder.makePlaceholderCell("无账号")
            }
            guard let columnID = tableColumn?.identifier.rawValue else { return nil }
            switch columnID {
            case "sync":
                let cell = tableView.dequeueOrMake(SettingsCheckboxCell(), id: "SyncCheckboxCell")
                configureSyncCheckbox(cell, row: row)
                return cell
            case "account":
                let cell = tableView.dequeueOrMake(SyncAccountNameCell(), id: "SyncAccountNameCell")
                cell.configure(rows[row])
                return cell
            case "status":
                let cell = tableView.dequeueOrMake(SyncStatusCell(), id: "SyncStatusCell")
                configureStatusCell(cell, row: row)
                return cell
            default:
                return nil
            }
        }

        private func configureSyncCheckbox(_ cell: SettingsCheckboxCell, row: Int) {
            let item = rows[row]
            cell.configure(
                checked: item.enabled,
                accessibilityLabel: SyncEngine.displayName(item.name)
            ) { [weak self] button in
                guard let self, self.rows.indices.contains(row) else { return }
                let name = self.rows[row].name
                self.model.setEnabled(name, button.state == .on)
                // Restore checkbox if confirmation was cancelled or the folder is missing.
                if let updated = self.model.rows.first(where: { $0.name == name }) {
                    button.state = updated.enabled ? .on : .off
                }
            }
        }

        private func configureStatusCell(_ cell: SyncStatusCell, row: Int) {
            let item = rows[row]
            cell.configure(
                item,
                onChoose: { [weak self] in
                    guard let self, self.rows.indices.contains(row) else { return }
                    self.model.chooseFolder(for: self.rows[row].name)
                }
            )
        }
    }
}

private final class SyncAccountNameCell: NSView {
    private let nameLabel = SettingsTableBuilder.makeLabel(truncation: .byTruncatingMiddle)
    private let currentLabel = SettingsTableBuilder.makeLabel("当前", color: .secondaryLabelColor)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nameLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        currentLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        currentLabel.setContentHuggingPriority(.required, for: .horizontal)

        let stack = NSStackView(views: [nameLabel, currentLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ row: SyncSettingsModel.Row) {
        let display = SyncEngine.displayName(row.name)
        nameLabel.stringValue = display
        nameLabel.toolTip = display
        currentLabel.isHidden = !row.isActive
    }
}

private final class SyncStatusCell: NSView {
    private let statusLabel = SettingsTableBuilder.makeLabel(color: .secondaryLabelColor)
    private let chooseButton = NSButton(title: "选择…", target: nil, action: nil)
    private var statusTrailingToChoose: NSLayoutConstraint!
    private var statusTrailingToEdge: NSLayoutConstraint!
    private var onChoose: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        chooseButton.controlSize = .small
        chooseButton.bezelStyle = .rounded
        chooseButton.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        chooseButton.target = self
        chooseButton.action = #selector(chooseClicked)
        chooseButton.translatesAutoresizingMaskIntoConstraints = false
        chooseButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        chooseButton.setContentHuggingPriority(.required, for: .horizontal)

        addSubview(statusLabel)
        addSubview(chooseButton)

        statusTrailingToChoose = statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: chooseButton.leadingAnchor, constant: -8)
        statusTrailingToEdge = statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10)

        NSLayoutConstraint.activate([
            statusLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            statusLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            chooseButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            chooseButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            statusTrailingToEdge,
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ row: SyncSettingsModel.Row, onChoose: @escaping () -> Void) {
        self.onChoose = onChoose
        let hasChoose = row.dir == nil
        if let dir = row.dir {
            statusLabel.stringValue = "已找到"
            statusLabel.toolTip = dir.path
        } else {
            statusLabel.stringValue = row.userDisabled ? "未找到，已取消勾选" : "未找到"
            statusLabel.toolTip = row.note
        }
        chooseButton.isHidden = !hasChoose
        statusTrailingToChoose.isActive = hasChoose
        statusTrailingToEdge.isActive = !hasChoose
    }

    @objc private func chooseClicked() {
        onChoose?()
    }
}

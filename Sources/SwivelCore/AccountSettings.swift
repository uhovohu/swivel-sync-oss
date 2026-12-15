import SwiftUI

struct AccountOption: Identifiable {
    let id: String
    let name: String
    var plan: String? = nil
    var current = false
    let visible: Bool
    let query: Bool
    let changeVisibility: (Bool) -> Void
    let changeQuery: (Bool) -> Void
}

struct AccountOptionGroup: Identifiable {
    var id = ""
    var title: String? = nil
    let rows: [AccountOption]
}

/// Native macOS modal sheet for settings editors (matching Mail's rule editor):
/// plain window background, first field directly at top (no title header),
/// natural content height, no footer divider, and trailing action buttons.
struct SettingsSheet<Content: View, Footer: View>: View {
    @ViewBuilder let content: () -> Content
    @ViewBuilder let footer: () -> Footer

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                Spacer()
                footer()
            }
        }
        .padding(SettingsLayout.sheetPadding)
        .frame(width: SettingsLayout.sheetWidth)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

struct ConnectionEditorSheet: View {
    @Binding var name: String
    @Binding var address: String
    @Binding var secret: String
    var secretLabel = "密钥："
    let message: String?
    var isTesting = false
    let validAddress: Bool
    let emptyAddress: Bool
    let save: () -> Void

    private var validationError: String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "" }
        guard validAddress else { return emptyAddress ? "" : "地址须为有效的 https:// 地址。" }
        return secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : nil
    }

    var body: some View {
        SourceEditorSheet(isTesting: isTesting, canSave: validationError == nil, save: save) {
            SettingsSheetForm {
                settingsSheetRow("名称：") {
                    TextField("", text: $name)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                }
                settingsSheetRow("地址：") {
                    TextField("", text: $address)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                }
                settingsSheetRow(secretLabel) {
                    SecureField("", text: $secret)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                }
                if let feedback = message ?? validationError?.nonEmpty {
                    settingsSheetRow(nil) {
                        Text(feedback)
                            .font(.system(size: NSFont.smallSystemFontSize))
                            .foregroundStyle(message == nil ? Color.secondary : Color(.systemOrange))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}

struct SourceEditorSheet<Fields: View>: View {
    @Environment(\.dismiss) private var dismiss
    var isTesting = false
    let canSave: Bool
    let save: () -> Void
    @ViewBuilder let fields: () -> Fields

    var body: some View {
        SettingsSheet {
            fields().disabled(isTesting)
        } footer: {
            Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
            if isTesting { ProgressView().controlSize(.small) }
            Button("保存", action: save)
                .buttonStyle(.borderedProminent)
                .tint(.blue)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave || isTesting)
        }
    }
}

/// Right-column control ("显示 X · 查询 Y [编辑…]") shared by both the Claude page's
/// combined form grid and the standalone centered `AccountPickerSection`.
struct AccountPickerControl: View {
    let groups: [AccountOptionGroup]
    var busy = false
    @State private var presented = false

    var body: some View {
        let rows = groups.flatMap(\.rows)
        let summary = "显示 \(rows.filter(\.visible).count) · 查询 \(rows.filter(\.query).count)"
        HStack(spacing: 10) {
            Text(summary).foregroundStyle(.secondary)
            Button("编辑…") { presented = true }
        }
        .sheet(isPresented: $presented) {
            accountEditor
        }
    }

    var accountEditor: some View {
        let entries = AccountPickerTable.entries(from: groups)
        return SettingsTableSheet(title: "显示与查询") {
            AccountPickerTable(entries: entries, busy: busy)
                .settingsBorderedTable()
        }
    }
}

struct AccountPickerSection: View {
    let groups: [AccountOptionGroup]
    var busy = false

    var body: some View {
        SettingsCenteredForm {
            settingsFormRow("显示与查询：") {
                AccountPickerControl(groups: groups, busy: busy)
            }
        }
    }
}

private struct AccountPickerTable: NSViewRepresentable {
    enum Entry {
        case group(id: String, title: String)
        case account(id: String, option: AccountOption)
        case placeholder(id: String, text: String)

        var id: String {
            switch self {
            case .group(let id, _), .account(let id, _), .placeholder(let id, _): return id
            }
        }

        var isFullWidth: Bool {
            switch self {
            case .group, .placeholder: return true
            case .account: return false
            }
        }
    }

    static func entries(from groups: [AccountOptionGroup]) -> [Entry] {
        guard !groups.isEmpty else {
            return [.placeholder(id: "empty", text: "无账号")]
        }
        var result: [Entry] = []
        for group in groups {
            if let title = group.title {
                result.append(.group(id: "group:\(group.id):\(title)", title: title))
            }
            if group.rows.isEmpty {
                result.append(.placeholder(id: "empty:\(group.id)", text: group.title == nil ? "无账号" : "尚未查询"))
            } else {
                for option in group.rows {
                    result.append(.account(id: "\(group.id)::\(option.id)", option: option))
                }
            }
        }
        return result
    }

    static let visibleColumnWidth: CGFloat = 48
    static let queryColumnWidth: CGFloat = 48

    static func columns() -> [SettingsTableColumnSpec] {
        [
            SettingsTableColumnSpec(id: "account", title: "账号", headerIndent: 8),
            SettingsTableColumnSpec(id: "visible", title: "显示", width: visibleColumnWidth, alignment: .center),
            SettingsTableColumnSpec(id: "query", title: "查询", width: queryColumnWidth, alignment: .center),
        ]
    }

    let entries: [Entry]
    let busy: Bool

    func makeCoordinator() -> Coordinator { Coordinator(entries: entries, busy: busy) }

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
        context.coordinator.update(entries: entries, busy: busy)
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var entries: [Entry]
        var busy: Bool
        weak var tableView: NSTableView?

        init(entries: [Entry], busy: Bool) {
            self.entries = entries
            self.busy = busy
        }

        func update(entries newEntries: [Entry], busy newBusy: Bool) {
            let sameShape = entries.map(\.id) == newEntries.map(\.id)
            entries = newEntries
            busy = newBusy
            guard let table = tableView else { return }
            guard sameShape else {
                table.reloadData()
                return
            }
            for row in 0..<entries.count {
                guard case .account(_, let option) = entries[row] else { continue }
                if let nameCell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? AccountNameCell {
                    nameCell.configure(option)
                }
                if let visibleCell = table.view(atColumn: 1, row: row, makeIfNecessary: false) as? SettingsCheckboxCell {
                    configureCheckbox(visibleCell, row: row, isVisibility: true)
                }
                if let queryCell = table.view(atColumn: 2, row: row, makeIfNecessary: false) as? SettingsCheckboxCell {
                    configureCheckbox(queryCell, row: row, isVisibility: false)
                }
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

        func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
            entries[row].isFullWidth
        }

        // Return an explicit height for every row so AppKit does not add +1 pt
        // to group/placeholder rows and push the last row past the table frame.
        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            SettingsTableMetrics.rowHeight
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            switch entries[row] {
            case .group(_, let title):
                return SettingsTableBuilder.makeGroupCell(title)
            case .placeholder(_, let text):
                return SettingsTableBuilder.makePlaceholderCell(text)
            case .account(_, let option):
                guard let columnID = tableColumn?.identifier.rawValue else { return nil }
                switch columnID {
                case "account":
                    let cell = tableView.dequeueOrMake(AccountNameCell(), id: "AccountNameCell")
                    cell.configure(option)
                    return cell
                case "visible":
                    return makeCheckboxCell(in: tableView, id: "VisibleCell", row: row, isVisibility: true)
                case "query":
                    return makeCheckboxCell(in: tableView, id: "QueryCell", row: row, isVisibility: false)
                default:
                    return nil
                }
            }
        }

        private func makeCheckboxCell(in tableView: NSTableView, id: String, row: Int, isVisibility: Bool) -> SettingsCheckboxCell {
            let cell = tableView.dequeueOrMake(SettingsCheckboxCell(), id: id)
            configureCheckbox(cell, row: row, isVisibility: isVisibility)
            return cell
        }

        private func configureCheckbox(_ cell: SettingsCheckboxCell, row: Int, isVisibility: Bool) {
            guard case .account(_, let option) = entries[row] else { return }
            let checked = isVisibility ? option.visible : option.query
            let label = isVisibility ? "显示 \(option.name)" : "查询 \(option.name)"
            cell.configure(checked: checked, enabled: !busy, accessibilityLabel: label) { [weak self] button in
                guard let self, self.entries.indices.contains(row),
                      case .account(_, let latest) = self.entries[row] else { return }
                let on = button.state == .on
                if isVisibility {
                    latest.changeVisibility(on)
                } else {
                    latest.changeQuery(on)
                }
            }
        }
    }
}

private final class AccountNameCell: NSView {
    private let nameLabel = SettingsTableBuilder.makeLabel(truncation: .byTruncatingMiddle)
    private let planLabel = SettingsTableBuilder.makeLabel(color: .secondaryLabelColor)
    private let currentLabel = SettingsTableBuilder.makeLabel("当前", color: .secondaryLabelColor)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nameLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        planLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        planLabel.setContentHuggingPriority(.required, for: .horizontal)
        currentLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        currentLabel.setContentHuggingPriority(.required, for: .horizontal)

        let stack = NSStackView(views: [nameLabel, planLabel, currentLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            planLabel.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.4),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ option: AccountOption) {
        nameLabel.stringValue = option.name
        nameLabel.toolTip = option.name
        if let plan = option.plan, !plan.isEmpty {
            planLabel.stringValue = plan
            planLabel.toolTip = plan
            planLabel.isHidden = false
        } else {
            planLabel.isHidden = true
        }
        currentLabel.isHidden = !option.current
    }
}

struct ClaudeAccountsControl: View {
    @ObservedObject var model: SwivelViewModel

    var body: some View {
        AccountPickerControl(groups: [AccountOptionGroup(rows: model.accounts.map { account in
            AccountOption(id: account.id, name: account.name, plan: nil, current: account.isActive,
                          visible: !account.hidden, query: !account.usageOff,
                          changeVisibility: { _ in model.togglePreference(account.name, visibility: true) },
                          changeQuery: { _ in model.togglePreference(account.name, visibility: false) })
        })])
    }
}

struct SourceAccountsSection: View {
    @ObservedObject var store: CPAStore
    let isCPA: Bool

    var body: some View {
        AccountPickerSection(groups: isCPA ? sourceGroups : [apiGroup])
    }

    private var apiGroup: AccountOptionGroup {
        let results = store.apiResults
        return AccountOptionGroup(rows: store.apiSources.map { source in
            let plan = results[source.id]?.plan ?? (source.kind == .opencode ? "Go" : nil)
            let name = source.name.isEmpty ? source.kind.title : source.name
            return AccountOption(id: source.id, name: name, plan: source.kind.isSubscription ? plan : nil,
                                 visible: store.isAPIVisible(source.id), query: store.isAPIUsageEnabled(source.id),
                                 changeVisibility: { _ in store.toggleAPIHidden(source.id) },
                                 changeQuery: { _ in store.toggleAPIUsage(source.id) })
        })
    }

    var sourceGroups: [AccountOptionGroup] {
        let results = store.cpaResults
        return store.sources.map { group($0.id, $0.name.uppercased(), .cpa, results[$0.id]) }
            + store.quickSources.map { group($0.id, $0.name, .quick, store.quickResult($0.id)) }
    }

    private func group(_ id: String, _ name: String, _ kind: CPAAccountSourceKind, _ result: CPAResult?) -> AccountOptionGroup {
        AccountOptionGroup(id: kind.prefix(id), title: name, rows: (result?.accounts ?? []).map { account in
            AccountOption(id: account.id, name: account.email.isEmpty ? account.id : account.email, plan: account.plan,
                          visible: store.isVisible(sourceID: id, accountID: account.id, kind: kind),
                          query: store.isUsageEnabled(sourceID: id, accountID: account.id, kind: kind),
                          changeVisibility: { _ in store.toggleHidden(sourceID: id, accountID: account.id, kind: kind) },
                          changeQuery: { _ in store.toggleUsage(sourceID: id, accountID: account.id, kind: kind) })
        })
    }
}

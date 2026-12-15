import AppKit
import SwiftUI

extension NSTableView {
    func dequeueOrMake<Cell: NSView>(_ make: @autoclosure () -> Cell, id: String) -> Cell {
        let identifier = NSUserInterfaceItemIdentifier(id)
        if let cell = makeView(withIdentifier: identifier, owner: nil) as? Cell { return cell }
        let cell = make()
        cell.identifier = identifier
        return cell
    }
}

enum SettingsTableMetrics {
    static let rowHeight: CGFloat = 26
    static let listEmptyHeight: CGFloat = 32
    /// Longer lists scroll, with the scroller always visible.
    static let listMaxVisibleRows = 12
    static let maxVisibleRows = 13
}

struct SettingsTableSheet<Content: View>: View {
    @Environment(\.dismiss) private var dismiss
    var title: String? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 12) {
                if let title { Text(title).font(.headline) }
                content()
            }
            HStack {
                Spacer()
                Button("完成") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .tint(.blue)
            }
        }
        .padding(SettingsLayout.sheetPadding)
        .frame(width: title == nil ? SettingsLayout.sheetWidth : SettingsLayout.windowWidth)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

struct SettingsTableColumnSpec {
    let id: String
    let title: String
    /// Fixed column width, or `nil` for the flexible column that absorbs remaining width.
    let width: CGFloat?
    let alignment: NSTextAlignment
    let headerIndent: CGFloat

    init(id: String, title: String, width: CGFloat? = nil,
         alignment: NSTextAlignment = .left, headerIndent: CGFloat = 0) {
        self.id = id
        self.title = title
        self.width = width
        self.alignment = alignment
        self.headerIndent = headerIndent
    }
}

enum SettingsTableBuilder {
    @MainActor
    static func makeScrollView(
        columns: [SettingsTableColumnSpec],
        showsHeader: Bool = true,
        allowsSelection: Bool = false,
        dataSource: NSTableViewDataSource,
        delegate: NSTableViewDelegate
    ) -> (NSScrollView, NSTableView) {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false

        let table = NSTableView()
        table.style = .plain
        table.autoresizingMask = [.width]
        table.backgroundColor = .textBackgroundColor
        table.usesAlternatingRowBackgroundColors = showsHeader
        table.rowHeight = SettingsTableMetrics.rowHeight
        table.intercellSpacing = .zero
        table.allowsMultipleSelection = false
        table.allowsEmptySelection = true
        table.allowsColumnReordering = false
        table.allowsColumnResizing = false
        table.floatsGroupRows = false
        table.selectionHighlightStyle = allowsSelection ? .regular : .none
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle

        if !showsHeader { table.headerView = nil }
        for spec in columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(spec.id))
            column.title = spec.title
            column.headerCell.alignment = spec.alignment
            if spec.headerIndent > 0 {
                let style = NSMutableParagraphStyle()
                style.firstLineHeadIndent = spec.headerIndent
                column.headerCell.attributedStringValue = NSAttributedString(string: spec.title, attributes: [.paragraphStyle: style])
            }
            if let width = spec.width {
                column.width = width
                column.minWidth = width
                column.maxWidth = width
                column.resizingMask = []
            } else {
                column.minWidth = 80
                column.resizingMask = .autoresizingMask
            }
            table.addTableColumn(column)
        }

        table.dataSource = dataSource
        table.delegate = delegate
        scroll.documentView = table
        return (scroll, table)
    }

    @MainActor
    static func sheetSize(_ proposal: ProposedViewSize, scroll: NSScrollView) -> CGSize? {
        guard let table = scroll.documentView as? NSTableView, let width = proposal.width, width.isFinite else { return nil }
        let last = min(table.numberOfRows, SettingsTableMetrics.maxVisibleRows) - 1
        let height = last >= 0 ? table.rect(ofRow: last).maxY : table.rowHeight
        return CGSize(width: width, height: height + (table.headerView?.frame.height ?? 0))
    }

    @MainActor
    static func makeLabel(
        _ text: String = "",
        size: CGFloat = 13,
        weight: NSFont.Weight = .regular,
        color: NSColor = .labelColor,
        truncation: NSLineBreakMode = .byTruncatingTail
    ) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = NSFont.systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.lineBreakMode = truncation
        field.maximumNumberOfLines = 1
        field.cell?.usesSingleLineMode = true
        field.translatesAutoresizingMaskIntoConstraints = false
        return field
    }

    @MainActor
    static func makeGroupCell(_ title: String) -> NSView {
        let container = NSView()
        let label = makeLabel(title, size: 11, weight: .semibold, color: .secondaryLabelColor)
        label.toolTip = title
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -10),
            label.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        return container
    }

    @MainActor
    static func makePlaceholderCell(_ message: String, fontSize: CGFloat = 13, weight: NSFont.Weight = .regular) -> NSView {
        let container = NSView()
        let label = makeLabel(message, size: fontSize, weight: weight, color: .secondaryLabelColor)
        label.alignment = .center
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -10),
        ])
        return container
    }
}

final class SettingsCheckboxCell: NSView {
    let checkbox: NSButton
    private var onToggle: ((NSButton) -> Void)?

    override init(frame frameRect: NSRect) {
        checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        checkbox.translatesAutoresizingMaskIntoConstraints = false
        super.init(frame: frameRect)
        checkbox.target = self
        checkbox.action = #selector(toggled(_:))
        addSubview(checkbox)
        NSLayoutConstraint.activate([
            checkbox.centerXAnchor.constraint(equalTo: centerXAnchor),
            checkbox.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(checked: Bool, enabled: Bool = true, accessibilityLabel: String, onToggle: @escaping (NSButton) -> Void) {
        self.onToggle = onToggle
        checkbox.state = checked ? .on : .off
        checkbox.isEnabled = enabled
        checkbox.setAccessibilityLabel(accessibilityLabel)
    }

    @objc private func toggled(_ sender: NSButton) {
        onToggle?(sender)
    }
}

/// Content model for one row in a main-page bordered settings list.
struct SettingsListRow: Equatable {
    let title: String
    var titleTruncation: NSLineBreakMode = .byTruncatingTail
    var subtitle: String? = nil
    var status: String? = nil
    var statusTooltip: String? = nil
    var statusMaxWidth: CGFloat? = nil
    var actionTitle = "测试连接"
    var actionEnabled = true
}

enum ConnectionCheck: Equatable {
    case testing(UUID)
    case connected(String? = nil)
    case failed(String)

    func row(title: String, subtitle: String? = nil, errorWidth: CGFloat = 140) -> SettingsListRow {
        switch self {
        case .testing:
            return SettingsListRow(title: title, subtitle: subtitle, status: "测试中…", actionEnabled: false)
        case .connected(let message):
            return SettingsListRow(title: title, subtitle: subtitle, status: "已连接", statusTooltip: message)
        case .failed(let reason):
            return SettingsListRow(title: title, subtitle: subtitle, status: reason, statusTooltip: reason, statusMaxWidth: errorWidth)
        }
    }
}

private final class SettingsListCell: NSView {
    private let titleLabel = SettingsTableBuilder.makeLabel(size: 12, weight: .regular)
    private let subtitleLabel = SettingsTableBuilder.makeLabel(size: 12, color: .secondaryLabelColor)
    private let statusLabel = SettingsTableBuilder.makeLabel(size: 12, color: .secondaryLabelColor)
    let button = NSButton(title: "测试连接", target: nil, action: nil)
    private let leading: NSStackView
    private var statusMaxWidthConstraint: NSLayoutConstraint?

    override init(frame frameRect: NSRect) {
        leading = NSStackView(views: [titleLabel, subtitleLabel])
        super.init(frame: frameRect)

        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        subtitleLabel.setContentHuggingPriority(.required, for: .horizontal)
        statusLabel.setContentHuggingPriority(.required, for: .horizontal)
        statusLabel.alignment = .right
        button.controlSize = .small
        button.bezelStyle = .rounded
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.setContentHuggingPriority(.required, for: .horizontal)
        leading.alignment = .firstBaseline
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let stack = NSStackView(views: [leading, spacer, button, statusLabel])
        stack.spacing = SettingsLayout.columnSpacing
        stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 7.5),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7.5),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ row: SettingsListRow, selected: Bool) {
        leading.spacing = row.status == nil ? 12 : SettingsLayout.columnSpacing
        button.title = row.actionTitle
        button.isEnabled = row.actionEnabled
        button.isHidden = !selected
        titleLabel.stringValue = row.title
        titleLabel.toolTip = row.title
        titleLabel.lineBreakMode = row.titleTruncation
        titleLabel.setContentCompressionResistancePriority(
            row.titleTruncation == .byTruncatingMiddle ? .defaultLow : .defaultHigh,
            for: .horizontal
        )

        if let subtitle = row.subtitle, !subtitle.isEmpty {
            subtitleLabel.stringValue = subtitle
            subtitleLabel.toolTip = subtitle
            subtitleLabel.isHidden = false
            subtitleLabel.setContentCompressionResistancePriority(
                row.titleTruncation == .byTruncatingMiddle ? .defaultHigh : .defaultLow,
                for: .horizontal
            )
        } else {
            subtitleLabel.isHidden = true
        }

        if let status = row.status, !status.isEmpty {
            statusLabel.stringValue = status
            statusLabel.toolTip = row.statusTooltip
            statusLabel.isHidden = false
            statusLabel.setContentCompressionResistancePriority(
                row.statusMaxWidth == nil ? .required : .init(NSLayoutConstraint.Priority.defaultHigh.rawValue + 1),
                for: .horizontal
            )
            if let maxWidth = row.statusMaxWidth {
                if let existing = statusMaxWidthConstraint {
                    existing.constant = maxWidth
                    existing.isActive = true
                } else {
                    let constraint = statusLabel.widthAnchor.constraint(lessThanOrEqualToConstant: maxWidth)
                    constraint.isActive = true
                    statusMaxWidthConstraint = constraint
                }
            } else {
                statusMaxWidthConstraint?.isActive = false
            }
        } else {
            statusLabel.isHidden = true
            statusLabel.toolTip = nil
            statusMaxWidthConstraint?.isActive = false
        }
    }
}

struct SettingsListTable<Item: Identifiable>: NSViewRepresentable where Item.ID == String {
    let items: [Item]
    let rows: [SettingsListRow]
    let empty: String
    @Binding var selection: String?
    let canEdit: (Item) -> Bool
    let onAction: (Item) -> Void
    let onEdit: (Item) -> Void
    let onReorder: (([String]) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    private static var initialWidth: CGFloat {
        SettingsLayout.windowWidth - SettingsLayout.pageHorizontalPadding * 2
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? Self.initialWidth
        return CGSize(width: width, height: context.coordinator.height)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let columns = [SettingsTableColumnSpec(id: "item", title: "")]
        let (scroll, table) = SettingsTableBuilder.makeScrollView(
            columns: columns,
            showsHeader: false,
            allowsSelection: true,
            dataSource: context.coordinator,
            delegate: context.coordinator
        )
        table.rowHeight = context.coordinator.rowHeight
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.rowDoubleClicked(_:))
        if onReorder != nil {
            table.registerForDraggedTypes([Self.dragType])
            table.setDraggingSourceOperationMask(.move, forLocal: true)
        }
        context.coordinator.tableView = table
        scroll.autohidesScrollers = rows.count <= SettingsTableMetrics.listMaxVisibleRows
        table.reloadData()
        context.coordinator.syncSelectionToTable()
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.update(self)
    }

    private static var dragType: NSPasteboard.PasteboardType {
        NSPasteboard.PasteboardType("com.swivel.settings-table-row")
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private var parent: SettingsListTable
        private var items: [Item] { parent.items }
        private var selection: Binding<String?> { parent.$selection }
        private var onReorder: (([String]) -> Void)? { parent.onReorder }
        weak var tableView: NSTableView?
        private var isSyncingSelection = false
        private lazy var actionHeight = SettingsListCell().fittingSize.height
        var rowHeight: CGFloat { items.isEmpty ? SettingsTableMetrics.listEmptyHeight : actionHeight }
        var height: CGFloat {
            guard let table = tableView else { return 0 }
            let last = min(table.numberOfRows, SettingsTableMetrics.listMaxVisibleRows) - 1
            return table.rect(ofRow: last).maxY + table.rect(ofRow: 0).minY
        }

        init(_ parent: SettingsListTable) {
            self.parent = parent
        }

        func update(_ newValue: SettingsListTable) {
            let changed = parent.rows != newValue.rows
                || parent.empty != newValue.empty
            parent = newValue
            tableView?.enclosingScrollView?.autohidesScrollers =
                parent.rows.count <= SettingsTableMetrics.listMaxVisibleRows
            if changed {
                isSyncingSelection = true
                tableView?.rowHeight = rowHeight
                tableView?.reloadData()
            }
            syncSelectionToTable()
        }

        private func updateButtons(_ table: NSTableView) {
            table.enumerateAvailableRowViews { view, index in
                (view.view(atColumn: 0) as? SettingsListCell)?.button.isHidden = index != table.selectedRow
            }
        }

        @objc func performAction(_ sender: NSButton) {
            guard let table = tableView else { return }
            let index = table.row(for: sender)
            guard items.indices.contains(index), table.selectedRow == index, parent.rows[index].actionEnabled else { return }
            parent.onAction(items[index])
        }

        func syncSelectionToTable() {
            guard let table = tableView else { return }
            isSyncingSelection = true
            defer { isSyncingSelection = false; updateButtons(table) }
            if let id = selection.wrappedValue, let index = items.firstIndex(where: { $0.id == id }) {
                if table.selectedRow != index {
                    table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
                }
            } else if table.selectedRow != -1 {
                table.deselectAll(nil)
            }
        }

        @objc func rowDoubleClicked(_ sender: NSTableView) {
            let row = sender.clickedRow
            guard items.indices.contains(row), parent.canEdit(items[row]) else { return }
            parent.onEdit(items[row])
        }

        func numberOfRows(in tableView: NSTableView) -> Int {
            max(1, items.count)
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            !items.isEmpty
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isSyncingSelection, let table = tableView else { return }
            updateButtons(table)
            let newID: String? = (table.selectedRow >= 0 && items.indices.contains(table.selectedRow))
                ? items[table.selectedRow].id : nil
            if selection.wrappedValue != newID {
                selection.wrappedValue = newID
            }
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            if items.isEmpty {
                let cell = SettingsTableBuilder.makePlaceholderCell(parent.empty, fontSize: 13, weight: .medium)
                let height = SettingsTableMetrics.listEmptyHeight
                cell.heightAnchor.constraint(equalToConstant: height).isActive = true
                return cell
            }
            let cell = tableView.dequeueOrMake(SettingsListCell(), id: "SettingsListCell")
            cell.configure(parent.rows[row], selected: tableView.selectedRow == row)
            cell.button.target = self
            cell.button.action = #selector(performAction(_:))
            return cell
        }

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            guard onReorder != nil, items.count > 1, items.indices.contains(row) else { return nil }
            let pasteboardItem = NSPasteboardItem()
            pasteboardItem.setString(items[row].id, forType: SettingsListTable.dragType)
            return pasteboardItem
        }

        func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo,
                       proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
            guard onReorder != nil, (info.draggingSource as? NSTableView) === tableView, items.count > 1 else {
                return []
            }
            if dropOperation == .on {
                tableView.setDropRow(row, dropOperation: .above)
            }
            return .move
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo,
                       row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
            guard let onReorder, (info.draggingSource as? NSTableView) === tableView,
                  let draggedID = info.draggingPasteboard.string(forType: SettingsListTable.dragType),
                  let from = items.firstIndex(where: { $0.id == draggedID }) else { return false }
            var ids = items.map(\.id)
            let destination = row > from ? row - 1 : row
            guard destination != from, ids.indices.contains(destination) else { return false }
            let moved = ids.remove(at: from)
            ids.insert(moved, at: destination)
            onReorder(ids)
            return true
        }
    }
}

extension View {
    func settingsBorderedTable() -> some View {
        self
            .background(Color(nsColor: .textBackgroundColor))
            .overlay {
                Rectangle()
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
            }
    }
}

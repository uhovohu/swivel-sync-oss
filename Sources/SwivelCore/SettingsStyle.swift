import AppKit
import SwiftUI

enum SettingsLayout {
    static let windowWidth: CGFloat = 560
    static let pageHorizontalPadding: CGFloat = 20
    static let pageTopPadding: CGFloat = 20
    static let pageBottomPadding: CGFloat = 20
    static let columnSpacing: CGFloat = 8
    static let rowSpacing: CGFloat = 10
    /// Indent aligning caption text beneath a checkbox with the checkbox's title text.
    static let checkboxTextIndent: CGFloat = 20
    static let sheetWidth: CGFloat = 480
    static let sheetPadding: CGFloat = 20
}

private struct SettingsHelpDestinationKey: EnvironmentKey {
    static let defaultValue: URL? = nil
}

extension EnvironmentValues {
    var settingsHelpDestination: URL? {
        get { self[SettingsHelpDestinationKey.self] }
        set { self[SettingsHelpDestinationKey.self] = newValue }
    }
}

struct SettingsHelpButton: NSViewRepresentable {
    let destination: URL

    final class HelpButton: NSButton {
        var destination: URL?

        @objc func openHelp() {
            if let destination { NSWorkspace.shared.open(destination) }
        }
    }

    func makeNSView(context: Context) -> HelpButton {
        let button = HelpButton()
        button.bezelStyle = .helpButton
        button.title = ""
        button.target = button
        button.action = #selector(HelpButton.openHelp)
        button.setAccessibilityLabel("帮助")
        return button
    }

    func updateNSView(_ button: HelpButton, context: Context) {
        button.destination = destination
    }
}

/// Renders the page's `?` help button when a destination is present in the environment.
struct SettingsPageHelpButton: View {
    @Environment(\.settingsHelpDestination) private var destination

    var body: some View {
        if let destination {
            SettingsHelpButton(destination: destination)
                .fixedSize()
        }
    }
}

/// Two-column native macOS settings form centered as a block within the page
/// (matching Mail General and Safari Advanced): column 0 sizes to the longest
/// label on the page with trailing-aligned colons, column 1 holds natural-width
/// controls, and the combined block is horizontally centered.
struct SettingsCenteredForm<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        SettingsGrid(alignment: .center, content: content)
    }
}

typealias SettingsSheetForm = SettingsGrid

struct SettingsGrid<Content: View>: View {
    var alignment: Alignment = .leading
    @ViewBuilder let content: () -> Content

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: SettingsLayout.columnSpacing,
             verticalSpacing: SettingsLayout.rowSpacing, content: content)
            .frame(maxWidth: .infinity, alignment: alignment)
    }
}

/// One row in a `SettingsCenteredForm` grid: trailing-aligned label on the left,
/// natural-width left-aligned control on the right.
@ViewBuilder
func settingsFormRow<Content: View>(
    _ label: String? = nil,
    alignment: VerticalAlignment = .firstTextBaseline,
    @ViewBuilder content: () -> Content
) -> some View {
    GridRow(alignment: alignment) {
        if let label {
            Text(label)
                .foregroundStyle(.primary)
                .gridColumnAlignment(.trailing)
        } else {
            Color.clear
                .frame(width: 0, height: 0)
        }
        content()
            .gridColumnAlignment(.leading)
    }
}

/// One row in a `SettingsSheetForm` grid: trailing-aligned label on the left,
/// full-width left-aligned control on the right.
@ViewBuilder
func settingsSheetRow<Content: View>(
    _ label: String? = nil,
    alignment: VerticalAlignment = .firstTextBaseline,
    @ViewBuilder content: () -> Content
) -> some View {
    settingsFormRow(label, alignment: alignment) {
        content().frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Checkbox row in a two-column settings form with optional explanatory caption
/// aligned to the checkbox's title text (not the checkbox box).
@ViewBuilder
func settingsCheckboxRow(
    _ label: String? = nil,
    title: String,
    isOn: Binding<Bool>,
    caption: String? = nil
) -> some View {
    settingsFormRow(label, alignment: .firstTextBaseline) {
        VStack(alignment: .leading, spacing: 3) {
            Toggle(title, isOn: isOn)
                .toggleStyle(.checkbox)
            if let caption {
                SettingsControlCaption(caption)
                    .padding(.leading, SettingsLayout.checkboxTextIndent)
            }
        }
    }
}

/// Secondary small explanatory sentence placed directly beneath a control.
struct SettingsControlCaption: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.system(size: NSFont.smallSystemFontSize))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Detached native `+ | −` segmented pill control matching Mail's Accounts and Signatures lists.
struct SettingsAddRemoveControl: NSViewRepresentable {
    let canRemove: Bool
    let onAdd: () -> Void
    let onRemove: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onAdd: onAdd, onRemove: onRemove)
    }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        let plus = NSImage(systemSymbolName: "plus", accessibilityDescription: "添加")?
            .withSymbolConfiguration(config) ?? NSImage()
        let minus = NSImage(systemSymbolName: "minus", accessibilityDescription: "删除")?
            .withSymbolConfiguration(config) ?? NSImage()
        let control = NSSegmentedControl(
            images: [plus, minus],
            trackingMode: .momentary,
            target: context.coordinator,
            action: #selector(Coordinator.clicked(_:))
        )
        control.segmentStyle = .automatic
        control.setWidth(28, forSegment: 0)
        control.setWidth(28, forSegment: 1)
        control.setToolTip("添加", forSegment: 0)
        control.setToolTip("删除", forSegment: 1)
        control.setEnabled(canRemove, forSegment: 1)
        control.setContentHuggingPriority(.required, for: .horizontal)
        control.setContentHuggingPriority(.required, for: .vertical)
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.onAdd = onAdd
        context.coordinator.onRemove = onRemove
        control.setEnabled(canRemove, forSegment: 1)
    }

    @MainActor
    final class Coordinator: NSObject {
        var onAdd: () -> Void
        var onRemove: () -> Void

        init(onAdd: @escaping () -> Void, onRemove: @escaping () -> Void) {
            self.onAdd = onAdd
            self.onRemove = onRemove
        }

        @objc func clicked(_ sender: NSSegmentedControl) {
            switch sender.selectedSegment {
            case 0: onAdd()
            case 1: onRemove()
            default: break
            }
        }
    }
}

/// Full-width bordered AppKit list matching native macOS app settings:
/// optional notice, bordered table, then add/remove, edit and trailing actions.
struct SettingsList<Item: Identifiable, Trailing: View>: View where Item.ID == String {
    var title: String? = nil
    var notice: String? = nil
    let items: [Item]
    let empty: String
    var canRemove: (Item) -> Bool = { _ in true }
    var canEdit: (Item) -> Bool = { _ in true }
    let add: () -> Void
    let remove: (Item) -> Void
    var onReorder: (([String]) -> Void)? = nil
    @State var selection: String? = nil
    let onAction: (Item) -> Void
    let row: (Item) -> SettingsListRow
    let onEdit: (Item) -> Void
    @ViewBuilder let trailing: () -> Trailing

    init(
        title: String? = nil,
        notice: String? = nil,
        items: [Item],
        empty: String,
        canRemove: @escaping (Item) -> Bool = { _ in true },
        canEdit: @escaping (Item) -> Bool = { _ in true },
        add: @escaping () -> Void,
        remove: @escaping (Item) -> Void,
        onReorder: (([String]) -> Void)? = nil,
        selection: String? = nil,
        onAction: @escaping (Item) -> Void,
        row: @escaping (Item) -> SettingsListRow,
        onEdit: @escaping (Item) -> Void,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.title = title
        self.notice = notice
        self.items = items
        self.empty = empty
        self.canRemove = canRemove
        self.canEdit = canEdit
        self.add = add
        self.remove = remove
        self.onReorder = onReorder
        self._selection = State(initialValue: selection)
        self.onAction = onAction
        self.row = row
        self.onEdit = onEdit
        self.trailing = trailing
    }

    var body: some View {
        let selected = items.first { $0.id == selection }
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
            }
            if let notice {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color(.systemOrange))
                        .font(.system(size: 12))
                    Text(notice)
                        .font(.system(size: 12))
                        .foregroundStyle(Color(.systemOrange))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            SettingsListTable(
                items: items,
                rows: items.map(row),
                empty: empty,
                selection: $selection,
                canEdit: canEdit,
                onAction: onAction,
                onEdit: onEdit,
                onReorder: onReorder
            )
            .fixedSize(horizontal: false, vertical: true)
            .settingsBorderedTable()
            HStack(spacing: 8) {
                SettingsAddRemoveControl(
                    canRemove: selected.map(canRemove) == true,
                    onAdd: add,
                    onRemove: {
                        if let selected { remove(selected) }
                    }
                )
                .fixedSize()
                Button("编辑…") {
                    if let selected, canEdit(selected) { onEdit(selected) }
                }
                .disabled(selected.map(canEdit) != true)
                Spacer()
                trailing()
            }
        }
        .onChange(of: items.map(\.id)) { ids in
            if let selection, !ids.contains(selection) { self.selection = nil }
        }
    }
}

/// Pure ordering rules shared by all Settings lists and popover ordering actions.
enum SettingsOrdering {
    static func moveVisible<Value: Equatable>(_ value: Value, by delta: Int, in order: inout [Value],
                                              visible: (Value) -> Bool) {
        let indices = order.indices.filter { visible(order[$0]) }
        guard delta == -1 || delta == 1, let from = indices.firstIndex(where: { order[$0] == value }),
              indices.indices.contains(from + delta) else { return }
        order.swapAt(indices[from], indices[from + delta])
    }

    static func reorder<T: Identifiable>(_ values: [T], ids: [String]) -> [T]? where T.ID == String {
        let valueIDs = values.map(\.id)
        guard ids.count == values.count, Set(ids).count == ids.count,
              Set(valueIDs).count == valueIDs.count, Set(ids) == Set(valueIDs) else { return nil }
        let byID = Dictionary(uniqueKeysWithValues: values.map { ($0.id, $0) })
        return ids.compactMap { byID[$0] }
    }
}

extension String {
    /// `nil` for an empty string, so a missing required field disables
    /// Save without showing a message.
    var nonEmpty: String? { isEmpty ? nil : self }
}

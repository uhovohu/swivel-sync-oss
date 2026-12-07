import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Shared visual language for the single Settings window.
enum SettingsStyle {
    static let rowHorizontalPadding: CGFloat = 12
    static let rowVerticalPadding: CGFloat = 9
    static let cornerRadius: CGFloat = 9
    static let reorderAnimation = Animation.easeInOut(duration: 0.18)

    static var groupBackground: Color {
        let base = NSColor.windowBackgroundColor
        return Color(nsColor: base.blended(withFraction: 0.045, of: .white) ?? base)
    }
}

struct SettingsSectionTitle: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
    }
}

struct SettingsGroup<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .background(SettingsStyle.groupBackground)
            .clipShape(RoundedRectangle(cornerRadius: SettingsStyle.cornerRadius))
            .overlay {
                RoundedRectangle(cornerRadius: SettingsStyle.cornerRadius)
                    .stroke(Color(.separatorColor), lineWidth: 1)
            }
    }
}

struct SettingsIconButton: View {
    let systemName: String
    let help: String
    let action: () -> Void

    init(_ systemName: String, help: String, action: @escaping () -> Void) {
        self.systemName = systemName
        self.help = help
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13))
                .foregroundStyle(.primary)
                .frame(width: 16, height: 16)
        }
        .buttonStyle(.borderless)
        .help(help)
        .accessibilityLabel(help)
    }
}

struct SettingsAddRow: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .medium))
                Text(title)
                    .font(.system(size: 13))
                Spacer()
            }
            .foregroundStyle(Color.accentColor)
            .settingsRow()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
    }
}

extension View {
    func settingsRow() -> some View {
        padding(.horizontal, SettingsStyle.rowHorizontalPadding)
            .padding(.vertical, SettingsStyle.rowVerticalPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    func settingsPageContent(bottom: CGFloat = 22) -> some View {
        padding(.horizontal, 26)
            .padding(.top, 16)
            .padding(.bottom, bottom)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Pure ordering rules shared by all draggable Settings lists. Dropping an
/// item on a later row places it after that row; dropping on an earlier row
/// places it before that row.
enum SettingsOrdering {
    static func moving(_ ids: [String], draggedID: String, targetID: String) -> [String] {
        guard let from = ids.firstIndex(of: draggedID),
              let target = ids.firstIndex(of: targetID), from != target else { return ids }
        var result = ids
        let value = result.remove(at: from)
        result.insert(value, at: target)
        return result
    }

    static func reorder<T: Identifiable>(_ values: [T], ids: [String]) -> [T]? where T.ID == String {
        let valueIDs = values.map(\.id)
        guard ids.count == values.count, Set(ids).count == ids.count,
              Set(valueIDs).count == valueIDs.count, Set(ids) == Set(valueIDs) else { return nil }
        let byID = Dictionary(uniqueKeysWithValues: values.map { ($0.id, $0) })
        return ids.compactMap { byID[$0] }
    }
}

/// View-only ordering for a drag in progress. The session ID prevents an old
/// item provider's deinit from cancelling a newer drag of the same row.
struct SettingsReorderState {
    var draggedID: String?
    var orderedIDs: [String]?
    fileprivate var sessionID: UUID?
}

private final class SettingsReorderItemProvider: NSItemProvider {
    private let onDeinit: () -> Void

    init(id: String, onDeinit: @escaping () -> Void) {
        self.onDeinit = onDeinit
        // super.init(object:) re-enters the plain init(), which a Swift
        // subclass with a custom init does not inherit, and traps. Use the
        // designated init() and register the payload separately.
        super.init()
        registerObject(id as NSString, visibility: .all)
    }

    deinit {
        onDeinit()
    }
}

private struct SettingsLiveReorderDropDelegate: DropDelegate {
    let targetID: String
    let ids: [String]
    @Binding var state: SettingsReorderState
    let onReorder: ([String]) -> Void

    func validateDrop(info: DropInfo) -> Bool {
        guard let draggedID = state.draggedID else { return false }
        return ids.contains(draggedID)
    }

    func dropEntered(info: DropInfo) {
        guard validateDrop(info: info), let draggedID = state.draggedID else { return }
        let currentIDs = state.orderedIDs ?? ids
        let reordered = SettingsOrdering.moving(currentIDs, draggedID: draggedID, targetID: targetID)
        guard reordered != currentIDs else { return }
        withAnimation(SettingsStyle.reorderAnimation) {
            state.orderedIDs = reordered
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: validateDrop(info: info) ? .move : .cancel)
    }

    func performDrop(info: DropInfo) -> Bool {
        guard validateDrop(info: info), let draggedID = state.draggedID else {
            finish()
            return false
        }
        let reordered = state.orderedIDs ?? SettingsOrdering.moving(ids, draggedID: draggedID, targetID: targetID)
        let changed = reordered != ids
        if changed { onReorder(reordered) }
        finish()
        return changed
    }

    private func finish() {
        withAnimation(SettingsStyle.reorderAnimation) {
            state = SettingsReorderState()
        }
    }
}

extension View {
    func settingsReorderable(id: String, ids: [String], state: Binding<SettingsReorderState>,
                             onReorder: @escaping ([String]) -> Void) -> some View {
        background(SettingsStyle.groupBackground)
        .contentShape(Rectangle())
        .opacity(state.wrappedValue.draggedID == id ? 0.3 : 1)
        .onDrag {
            let sessionID = UUID()
            withAnimation(SettingsStyle.reorderAnimation) {
                state.wrappedValue = SettingsReorderState(
                    draggedID: id, orderedIDs: ids, sessionID: sessionID
                )
            }
            return SettingsReorderItemProvider(id: id) {
                // SwiftUI has no drag-cancel callback. The provider is released
                // for both drops and cancellation; a completed drop has already
                // cleared its session, so this is a no-op in that case.
                DispatchQueue.main.async {
                    guard state.wrappedValue.sessionID == sessionID else { return }
                    withAnimation(SettingsStyle.reorderAnimation) {
                        state.wrappedValue = SettingsReorderState()
                    }
                }
            }
        }
        .onDrop(of: [UTType.plainText], delegate: SettingsLiveReorderDropDelegate(
            targetID: id, ids: ids, state: state, onReorder: onReorder
        ))
        .accessibilityHint("拖动以调整顺序")
    }
}

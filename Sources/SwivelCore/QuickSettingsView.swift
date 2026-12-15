import SwiftUI

struct QuickSettingsDraft: Identifiable, Equatable {
    var id: String
    var name: String
    var url: String
    var secret: String

    init(source: QuickSource? = nil, secret: String = "") {
        id = source?.id ?? UUID().uuidString
        name = source?.name ?? ""
        url = source?.url ?? "https://"
        self.secret = secret
    }
}

@MainActor
struct QuickSettingsView: View {
    @ObservedObject var model: CPASettingsModel
    @ObservedObject var store: CPAStore
    @State private var draft: QuickSettingsDraft?

    var body: some View {
        SettingsList(
            title: "AWS Quick",
            items: store.quickSources,
            empty: "无 AWS Quick",
            add: { draft = QuickSettingsDraft() },
            remove: remove,
            onReorder: { ids in Dialogs.savingAlert { try store.reorderQuick(ids) } },
            onAction: { source in
                model.test(id: source.id) { secret in
                    _ = try await CPAQuotaClient().fetchQuick(source: source, secret: secret)
                    return nil
                }
            },
            row: row,
            onEdit: { source in
                draft = QuickSettingsDraft(source: source, secret: model.secrets[source.id] ?? "")
            }
        ) {
            SettingsPageHelpButton()
        }
        .sheet(item: $draft) { draft in
            QuickSettingsForm(model: model, draft: draft)
        }
    }

    private func remove(_ source: QuickSource) {
        guard Dialogs.confirm(title: "删除 AWS Quick？",
                              message: "「\(source.name)」的配置和密钥将被移除。",
                              confirmTitle: "删除") else { return }
        Dialogs.savingAlert { try store.removeQuick(id: source.id) }
    }

    private func row(_ source: QuickSource) -> SettingsListRow {
        let result = store.quickResult(source.id)
        return model.row(id: source.id, title: source.name, error: result?.error, hasResult: result?.fetchedAt != nil)
    }
}

@MainActor
struct QuickSettingsForm: View {
    @ObservedObject var model: CPASettingsModel
    @State var draft: QuickSettingsDraft
    @Environment(\.dismiss) private var dismiss
    @State private var message: String?

    private var url: String { draft.url.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var secret: String { draft.secret.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var source: QuickSource {
        QuickSource(id: draft.id, name: draft.name.trimmingCharacters(in: .whitespacesAndNewlines), url: url)
    }

    var body: some View {
        ConnectionEditorSheet(name: $draft.name, address: $draft.url, secret: $draft.secret, message: message,
                              validAddress: CPAAddress.url(url, allowsQuery: true) != nil, emptyAddress: url.isEmpty, save: save)
            .onChange(of: draft) { _ in message = nil }
    }

    private func save() {
        do {
            try model.save(quick: source, secret: secret)
            dismiss()
        } catch {
            message = error.localizedDescription
        }
    }
}

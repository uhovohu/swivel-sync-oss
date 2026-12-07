import AppKit
import SwiftUI

enum SettingsPage: String, CaseIterable, Identifiable {
    case general
    case claude
    case cli
    case cpa
    case api

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "通用"
        case .claude: return "Claude"
        case .cli: return "CLI"
        case .cpa: return "CPA"
        case .api: return "API"
        }
    }
}

@MainActor
final class SettingsSelection: ObservableObject {
    private static let defaultsKey = "settingsSelectedPage"
    private let defaults: UserDefaults

    @Published var page: SettingsPage {
        didSet { defaults.set(page.rawValue, forKey: Self.defaultsKey) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        page = defaults.string(forKey: Self.defaultsKey)
            .flatMap(SettingsPage.init(rawValue:)) ?? .general
    }
}

/// Owns the app's single settings window and refreshes a page when it appears.
@MainActor
final class SettingsWindowController {
    private let managed = ManagedWindow()
    private let selection = SettingsSelection()
    private let generalModel: GeneralSettingsModel
    private let syncModel: SyncSettingsModel
    private let localStore: LocalQuotaStore
    private let cpaStore: CPAStore
    private let gatewayModel: GatewaySettingsModel
    private var cpaModel: CPASettingsModel?
    private var apiModel: CPASettingsModel?

    init(manager: ProfileManager, localStore: LocalQuotaStore, cpaStore: CPAStore,
         gatewayModel: GatewaySettingsModel, onSyncNow: @escaping () -> Void,
         onRestore: @escaping () -> Void, onIconChange: @escaping () -> Void) {
        self.localStore = localStore
        self.cpaStore = cpaStore
        self.gatewayModel = gatewayModel
        generalModel = GeneralSettingsModel(onIconChange: onIconChange)
        syncModel = SyncSettingsModel(manager: manager, onSyncNow: onSyncNow, onRestore: onRestore)
    }

    func show(page requestedPage: SettingsPage? = nil, addGateway: Bool = false) {
        if let requestedPage {
            reload(requestedPage)
            selection.page = requestedPage
        } else {
            reload(selection.page)
        }
        if addGateway { gatewayModel.draft = GatewayDraft() }

        let root = SettingsRootView(
            selection: selection,
            generalModel: generalModel,
            syncModel: syncModel,
            localStore: localStore,
            cpaStore: cpaStore,
            gatewayModel: gatewayModel,
            cpaModel: { [weak self] in self?.cpaModel },
            apiModel: { [weak self] in self?.apiModel },
            openCPASettings: { [weak self] in self?.show(page: .cpa) },
            onPageVisible: { [weak self] in self?.reload($0) }
        )
        managed.show(title: "设置",
                     contentSize: NSSize(width: 760, height: 600),
                     minContentSize: NSSize(width: 680, height: 480)) { root }
    }

    /// Key imports retain the old behavior: no credentials are read while closed.
    func reloadIfOpen() {
        guard managed.isOpen else { return }
        cpaModel?.reload()
        apiModel?.reload()
    }

    func close() { managed.close() }

    private func reload(_ page: SettingsPage) {
        switch page {
        case .general:
            generalModel.reload()
        case .claude:
            syncModel.reload()
            gatewayModel.reload()
        case .cli:
            localStore.discover()
        case .cpa:
            reloadModel(for: .cpa)
        case .api:
            reloadModel(for: .api)
        }
    }

    private func reloadModel(for section: SettingsSection) {
        switch section {
        case .cpa:
            if let cpaModel { cpaModel.reload() }
            else { cpaModel = CPASettingsModel(store: cpaStore, section: section) }
        case .api:
            if let apiModel { apiModel.reload() }
            else { apiModel = CPASettingsModel(store: cpaStore, section: section) }
        }
    }
}

struct SettingsRootView: View {
    @ObservedObject var selection: SettingsSelection
    @ObservedObject var generalModel: GeneralSettingsModel
    @ObservedObject var syncModel: SyncSettingsModel
    @ObservedObject var localStore: LocalQuotaStore
    @ObservedObject var cpaStore: CPAStore
    @ObservedObject var gatewayModel: GatewaySettingsModel
    let cpaModel: () -> CPASettingsModel?
    let apiModel: () -> CPASettingsModel?
    let openCPASettings: () -> Void
    let onPageVisible: (SettingsPage) -> Void

    var body: some View {
        HStack(spacing: 0) {
            List(selection: Binding<SettingsPage?>(
                get: { selection.page },
                set: {
                    if let page = $0 {
                        onPageVisible(page)
                        selection.page = page
                    }
                }
            )) {
                ForEach(SettingsPage.allCases) { page in
                    Text(page.title)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .tag(page)
                }
            }
            .listStyle(.sidebar)
            .frame(width: 170)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text(selection.page.title)
                            .font(.system(size: 17, weight: .semibold))
                        Spacer()
                        if selection.page == .cli {
                            SettingsIconButton("arrow.clockwise", help: "重新检测 CLI 登录") {
                                localStore.discover()
                            }
                            .disabled(localStore.isAuthorizing)
                        }
                    }
                    .padding(.horizontal, 26)
                    .padding(.top, 22)
                    pageContent
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var pageContent: some View {
        switch selection.page {
        case .general:
            GeneralSettingsView(model: generalModel)
        case .claude:
            VStack(alignment: .leading, spacing: 0) {
                SyncSettingsView(model: syncModel)
                GatewaySettingsView(model: gatewayModel)
            }
        case .cli:
            LocalSettingsView(store: localStore)
        case .cpa:
            if let model = cpaModel() {
                VStack(alignment: .leading, spacing: 0) {
                    CPASettingsView(model: model, store: cpaStore, openCPASettings: {})
                    QuickSettingsView(model: model, store: cpaStore)
                }
            }
        case .api:
            if let model = apiModel() {
                CPASettingsView(model: model, store: cpaStore, openCPASettings: openCPASettings)
            }
        }
    }
}

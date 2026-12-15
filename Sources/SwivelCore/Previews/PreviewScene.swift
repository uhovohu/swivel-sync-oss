#if DEBUG
import SwiftUI

enum PreviewScene: String, CaseIterable {
    case settingsGeneral = "settings-general"
    case settingsClaude = "settings-claude"
    case settingsCLI = "settings-cli"
    case settingsCLIEmpty = "settings-cli-empty"
    case settingsGatewayEmpty = "settings-gateway-empty"
    case settingsCLISelected = "settings-cli-selected"
    case settingsCPASelected = "settings-cpa-selected"
    case settingsAPISelected = "settings-api-selected"
    case settingsCPA = "settings-cpa"
    case settingsAPI = "settings-api"
    case settingsAll = "settings-all"
    case toolbarIcons = "toolbar-icons"
    case gatewayAdd = "gateway-add"
    case gatewayEdit = "gateway-edit"
    case cpaAdd = "cpa-add"
    case cpaEdit = "cpa-edit"
    case quickAdd = "quick-add"
    case quickEdit = "quick-edit"
    case apiAdd = "api-add"
    case apiEdit = "api-edit"
    case apiGrant = "api-grant"
    case apiGrantAdd = "api-grant-add"
    case apiBilling = "api-billing"
    case apiBillingEnd = "api-billing-end"
    case apiParallel = "api-parallel"
    case apiExa = "api-exa"
    case accountsLong = "accounts-long"
    case syncLong = "sync-long"
    case deleteCLI = "delete-cli"
    case deleteGateway = "delete-gateway"
    case deleteCPA = "delete-cpa"
    case deleteAPI = "delete-api"
    case deleteBalance = "delete-balance"
    case deleteQuick = "delete-quick"
    case gatewaySave = "gateway-save"
    case syncEnable = "sync-enable"
    case syncNow = "sync-now"
    case restore = "restore"
    case notice, failure
    case gatewayActive = "gateway-active"
    case noBackup = "no-backup"
    case loginFailure = "login-failure"
    case syncUnavailable = "sync-unavailable"
    case syncFailure = "sync-failure"
    case restoreFailure = "restore-failure"
    case accounts = "accounts"
    case syncAccounts = "sync-accounts"
    case cliEdit = "cli-edit"
    case cliAdd = "cli-add"
    case cliAddLogin = "cli-add-login"
    case popoverClaude = "popover-claude"
    case popoverCLI = "popover-cli"
    case popoverCPA = "popover-cpa"
    case popoverAPI = "popover-api"

    @MainActor @ViewBuilder
    private var content: some View {
        switch self {
        case .settingsGeneral: settingsPreview(.general)
        case .settingsClaude: settingsPreview(.claude)
        case .settingsCLI: settingsPreview(.cli)
        case .settingsCLIEmpty: settingsPreview(.cli, empty: true)
        case .settingsGatewayEmpty: settingsPreview(.claude, empty: true)
        case .settingsCLISelected: settingsPreview(.cli, selection: "agy:work")
        case .settingsCPASelected: settingsPreview(.cpa, selection: PreviewData.sample.store.sources.first?.id)
        case .settingsAPISelected: settingsPreview(.api, selection: PreviewData.sample.store.apiSources.first?.id)
        case .settingsCPA: settingsPreview(.cpa)
        case .settingsAPI: settingsPreview(.api)
        case .settingsAll: settingsOverview().previewCanvas()
        case .toolbarIcons: toolbarIconsPreview()
        case .gatewayAdd, .gatewayEdit, .cpaAdd, .cpaEdit, .quickAdd, .quickEdit:
            connectionPreview.previewCanvas()
        case .apiAdd, .apiEdit, .apiGrant, .apiGrantAdd, .apiBilling, .apiBillingEnd, .apiParallel, .apiExa:
            apiPreview.previewCanvas()
        case .accountsLong: longAccountPreview().previewCanvas()
        case .syncLong: longSyncPreview().previewCanvas()
        case .accounts: accountPreview()
        case .syncAccounts: SyncAccountsSheet(model: PreviewData.sample.sync).previewCanvas()
        case .cliEdit: cliEditorPreview()
        case .cliAdd: cliAddPreview(expanded: false)
        case .cliAddLogin: cliAddPreview(expanded: true)
        case .popoverClaude: popoverPreview("Claude")
        case .popoverCLI: popoverPreview("CLI")
        case .popoverCPA: popoverPreview("CPA")
        case .popoverAPI: popoverPreview("API")
        case .deleteCLI, .deleteGateway, .deleteCPA, .deleteAPI, .deleteBalance, .deleteQuick,
             .gatewaySave, .syncEnable, .syncNow, .restore, .notice, .failure,
             .gatewayActive, .noBackup, .loginFailure, .syncUnavailable, .syncFailure, .restoreFailure:
            EmptyView()
        }
    }

    @MainActor
    func view(_ scheme: ColorScheme) -> some View {
        content
            .environment(\.colorScheme, scheme)
            .environment(\.controlActiveState, .key)
            .preferredColorScheme(scheme)
    }
}
#endif

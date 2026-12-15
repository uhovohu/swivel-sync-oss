#if DEBUG
import SwiftUI

@MainActor
extension PreviewScene {
    @ViewBuilder var connectionPreview: some View {
        let data = PreviewData.sample
        let address = "https://long-service-address.example.com/organization/development/project/api/v1"
        let name = "开发环境 · 共享服务 · 长名称示例"
        let secret = "preview-only"
        switch self {
        case .gatewayAdd, .gatewayEdit:
            let gateway = Gateway(id: "demo", name: name, baseURL: address, authScheme: "bearer", colorHex: nil)
            GatewayForm(model: data.gateways, draft: self == .gatewayAdd ? .init() : .init(gateway: gateway, secret: secret))
        case .cpaAdd, .cpaEdit:
            let source = CPASource(id: "team", name: name, baseURL: address)
            CPASettingsCPAForm(model: data.cpa, draft: self == .cpaAdd ? .init() : .init(source: source, secret: secret))
        default:
            let source = QuickSource(id: "quick", name: name, url: address)
            QuickSettingsForm(model: data.cpa, draft: self == .quickAdd ? .init() : .init(source: source, secret: secret))
        }
    }

    var apiPreview: some View {
        let data = PreviewData.sample
        let kind: APIKind
        switch self {
        case .apiGrant: kind = .openAI
        case .apiGrantAdd: kind = .claudeGrant
        case .apiBilling, .apiBillingEnd: kind = .gemini
        case .apiParallel: kind = .parallel
        case .apiExa: kind = .exa
        default: kind = .deepseek
        }
        let source = APISource(id: "demo-api", kind: kind, name: "开发 · 共享额度", grantDay: 15, grantAmount: 20,
                               cpaBilling: [.init(cpa: "team", match: "demo-1")], balance: 12.5,
                               expiresAt: self == .apiBillingEnd ? APISource.parseExpiryDate("2027-01-29") : nil)
        var draft = self == .apiAdd ? CPASettingsAPIDraft() : .init(source: source, secret: "preview-only")
        if self == .apiGrantAdd {
            draft.isNew = true
            draft.cpaBilling = []
        }
        let options = (1...(self == .apiGrant || self == .apiGrantAdd ? 15 : 2)).map { index in
            CPABillingCredential(value: "demo-\(index)", label: "开发环境 \(index) · demo…0001")
        }
        return CPASettingsAPIForm(model: data.api, store: data.store, draft: draft,
                                  previewGroups: ["team": .success(options), "lab": .success([])])
    }

    func longAccountPreview() -> some View {
        let rows = (1...16).map { index in
            AccountOption(id: "\(index)", name: "long-account-name-\(index)@example.com", plan: "Pro", visible: true,
                          query: index.isMultiple(of: 2), changeVisibility: { _ in }, changeQuery: { _ in })
        }
        return AccountPickerControl(groups: [.init(rows: rows)]).accountEditor
    }

    func longSyncPreview() -> some View {
        SyncAccountsSheet(model: PreviewData.sample.longSync)
    }

    var alert: NSAlert? {
        switch self {
        case .deleteCLI: return Dialogs.confirmation("删除 Antigravity 账号？", "work@example.com 的登录信息和对话记录将被移至废纸篓。", "删除")
        case .deleteGateway: return Dialogs.confirmation("删除 Gateway？", "「工作 Gateway」的配置和密钥将被移除。", "删除")
        case .deleteCPA: return Dialogs.confirmation("删除 CPA？", "「Team」的配置和管理密钥将被移除。", "删除")
        case .deleteAPI: return Dialogs.confirmation("删除 API？", "「开发」的配置和密钥将被移除。", "删除")
        case .deleteBalance: return Dialogs.confirmation("删除 API？", "「个人」的配置将被移除。", "删除")
        case .deleteQuick: return Dialogs.confirmation("删除 AWS Quick？", "「工作」的配置和密钥将被移除。", "删除")
        case .gatewaySave: return Dialogs.confirmation("连接测试没通过，仍然保存？", "连接超时。", "仍然保存")
        case .syncEnable: return Dialogs.confirmation("勾选 Gateway 参与同步？", "Gateway 的侧边栏保存在独立的数据目录里。需要先打开并使用 Gateway 模式，生成对话卡片后才能勾选同步。", "勾选")
        case .syncNow: return Dialogs.confirmation("关闭 Claude 并立即同步？", "Claude 会退出，然后同步侧边栏列表。同步完不会重新打开 Claude。对话框里没发出去的内容会丢失。", "同步")
        case .restore:
            let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
            popup.addItem(withTitle: "2026-12-14 15:30:00")
            return Dialogs.restore(popup)
        case .notice: return Dialogs.notice("已保存", style: .informational, detail: "改动在下次切换或重开 Claude 后生效。")
        case .failure: return Dialogs.notice("无法保存设置", style: .warning, detail: "没有写入权限。")
        case .gatewayActive: return Dialogs.notice("不能删除正在使用的 Gateway", style: .informational, detail: "先切到别的 Gateway 或 Claude 账号，再删除。")
        case .noBackup: return Dialogs.notice("没有可用的备份", style: .informational, detail: "同步一次后才会有备份。")
        case .loginFailure: return Dialogs.notice("登录时启动设置失败", style: .warning, detail: "没有权限。\n\n如果 Swivel Sync 不是从「应用程序」文件夹运行的，会设置失败。")
        case .syncUnavailable: return Dialogs.notice("还不能勾选 Gateway", style: .warning, detail: "未找到侧边栏文件夹。")
        case .syncFailure: return Dialogs.notice("同步失败", style: .warning, detail: ProfileError.busy.localizedDescription)
        case .restoreFailure: return Dialogs.notice("恢复失败", style: .critical, detail: "无法读取所选备份。")
        default: return nil
        }
    }
}
#endif

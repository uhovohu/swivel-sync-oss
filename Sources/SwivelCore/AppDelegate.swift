import AppKit
import notify
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let manager = ProfileManager()
    private let statusChecker = ClaudeStatusChecker()
    private lazy var switcher = SwitchCoordinator(manager: manager)

    // UI layer: one observable model feeding the SwiftUI popover, and
    // the AppKit controller that hosts it. Constructed in
    // applicationDidFinishLaunching once the status item exists.
    private lazy var viewModel = SwivelViewModel(manager: manager, statusChecker: statusChecker)
    private var statusItemController: StatusItemController?
    private var refreshNotifyToken: Int32 = 0
    private var refreshLocalNotifyToken: Int32 = 0
    private var refreshCPANotifyToken: Int32 = 0
    private var refreshAPINotifyToken: Int32 = 0
    private var reloadConfigNotifyToken: Int32 = 0
    private let syncSettingsWindow = SyncSettingsWindow()
    @MainActor private lazy var localStore = LocalQuotaStore(manager: manager)
    @MainActor private lazy var localSettingsWindow = LocalSettingsWindow()
    @MainActor private lazy var cpaStore = CPAStore(manager: manager)
    @MainActor private lazy var cpaSettingsWindow = SettingsWindow(section: .cpa)
    @MainActor private lazy var apiSettingsWindow = SettingsWindow(section: .api)
    @MainActor private lazy var gatewayModel = GatewaySettingsModel(
        manager: manager, secretStore: SecretStore(), onChange: { [weak self] in self?.refreshUI() })
    @MainActor private lazy var gatewaySettingsWindow = GatewaySettingsWindow()
    @MainActor private lazy var generalSettingsWindow = GeneralSettingsWindow()

    // Tracks whether the user is mid-conversation in Claude, so a switch
    // can warn before discarding a draft.
    private let activityMonitor = ClaudeActivityMonitor()

    /// A menu-bar app has no main menu, so ⌘C / ⌘V / ⌘X / ⌘A / ⌘Z do nothing in
    /// text fields until an Edit menu carries them. It stays hidden with the app's menu bar.
    private func installEditMenu() {
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let item = NSMenuItem()
        item.submenu = edit
        let main = NSMenu()
        main.addItem(NSMenuItem())   // the application menu slot
        main.addItem(item)
        NSApp.mainMenu = main
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        CommandLinks.install()
        installEditMenu()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            // Layer-backed so we can animate the pulse below. Has to
            // be set up front; flipping wantsLayer later invalidates
            // the drawing-heavy icon we've already installed.
            button.wantsLayer = true
            button.imagePosition = .imageLeft
        }

        // Popover + right-click fallback take over the button's click
        // handling (the old NSMenu attached via `statusItem.menu`).
        let actions = makeUIActions()
        let controller = StatusItemController(
            statusItem: statusItem,
            rootView: PopoverRootView(model: viewModel, cpaStore: cpaStore, localStore: localStore, actions: actions),
            fallbackMenu: makeFallbackMenu()
        )
        controller.onWillShow = { [weak self] in
            // Same job menuWillOpen did: nearly-real-time status without
            // busy polling. Throttled inside ClaudeStatusChecker.
            self?.statusChecker.checkNow()
            // Opening the popover never queries usage: it shows the stored
            // records.
            self?.viewModel.refresh()
        }
        statusItemController = controller

        // Swivel Sync: `claude-usage` posts this Darwin notification to ask
        // for a query, subject to the same per-account three-minute rule as
        // the button.
        notify_register_dispatch("com.uhovohu.swivel-sync.refresh", &refreshNotifyToken, DispatchQueue.main) { [weak self] _ in
            self?.viewModel.queryUsage()
        }
        notify_register_dispatch("com.uhovohu.swivel-sync.refresh-local", &refreshLocalNotifyToken, DispatchQueue.main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.localStore.refreshFromNotification()
            }
        }
        notify_register_dispatch("com.uhovohu.swivel-sync.refresh-cpa", &refreshCPANotifyToken, DispatchQueue.main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.cpaStore.refreshFromNotification(.cpa)
            }
        }
        notify_register_dispatch(KeyImport.reloadNotification, &reloadConfigNotifyToken, DispatchQueue.main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.applyPendingKeyImports()
            }
        }
        notify_register_dispatch("com.uhovohu.swivel-sync.refresh-api", &refreshAPINotifyToken, DispatchQueue.main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.cpaStore.refreshFromNotification(.api)
            }
        }

        applyPendingKeyImports()
        refreshUI()

        // Start polling Anthropic's public status page. On each update:
        //   1. redraw the menu bar icon (status ray color changes),
        //   2. refresh the view model (textual status line + usage data),
        //   3. start/stop the attention pulse based on the new level.
        statusChecker.onUpdate = { [weak self] snapshot in
            guard let self = self else { return }
            let displayed = self.viewModel.serviceStatus
            guard displayed?.level != snapshot.level || displayed?.description != snapshot.description else { return }
            self.refreshUI()
            self.updateStatusPulse(for: snapshot.level)
        }
        statusChecker.start()

        activityMonitor.start()

        // Ask once for permission to post "Switched to…" banners. Denial
        // is fine — `notify()` silently no-ops if the system rejects
        // the request. The prompt appears on first launch only.
        UNUserNotificationCenter.current().requestAuthorization(
            options: [.alert, .sound]
        ) { _, _ in }
    }

    @MainActor
    private func applyPendingKeyImports() {
        do { try KeyImport.applyPending(to: cpaStore) }
        catch { NSLog("Swivel key import: %@", error.localizedDescription) }
        cpaSettingsWindow.reloadIfOpen()
        apiSettingsWindow.reloadIfOpen()
    }

    /// Run preflight confirmations on the main thread. SwitchCoordinator
    /// serializes account switches and performs them on a background queue.
    private func performSwitch(to target: SwitchTarget) {
        let name = target.name
        switcher.performSwitch(
            to: target,
            preflight: {
                if self.manager.activeProfile() == nil, self.manager.incompleteSwitchTarget() == nil, self.manager.activeGateway() == nil {
                    let confirm = Dialogs.confirm(
                        title: "还没有设当前账号",
                        message: "当前 Claude 的登录还没保存，现在切换会丢失。请先用「添加账号…」保存。"
                    )
                    if !confirm { return false }
                }
                if self.activityMonitor.likelyInUse() {
                    let confirm = Dialogs.confirm(
                        title: "放弃正在输入的内容？",
                        message: "要切换到 \(name)。Claude 会退出再重新打开，对话框里没发出去的内容会丢失。",
                        confirmTitle: "切换到 \(name)"
                    )
                    if !confirm { return false }
                }
                return true
            },
            onStart: { [weak self] in
                self?.viewModel.accountSwitchStarted()
                // Close any open popover before showing switch progress.
                self?.statusItemController?.closePopover()
                self?.setSwitchingUI(target: name)
            },
            onProgress: { [weak self] status in
                guard let button = self?.statusItem.button else { return }
                MainActor.assumeIsolated {
                    button.toolTip = status
                }
            },
            onSuccess: { [weak self] in
                guard let self = self else { return }
                self.viewModel.accountSwitchFinished()
                self.refreshUI()
                Dialogs.notify(title: "已切换到 \(name)", body: "Claude 正在重新打开。")
                if let r = self.manager.lastSyncResult {
                    if !r.ok {
                        Dialogs.alert("同步失败，已照常切换", style: .warning, detail: r.output)
                    } else if r.changed > 0 && self.manager.syncNotify {
                        Dialogs.notify(title: "已同步 \(r.changed) 处", body: "侧边栏列表已更新。")
                    }
                }
            },
            onFailure: { [weak self] error in
                guard let self = self else { return }
                self.viewModel.accountSwitchFinished()
                self.clearSwitchingUI()
                Dialogs.alert("切换失败", style: .critical, detail: error.localizedDescription)
            }
        )
    }

    /// Dim the menu bar icon to ~45% opacity and update the tooltip
    /// while a switch is in progress, so the user gets visible feedback
    /// that the app is working (the menu is closed so a progress line
    /// inside the menu wouldn't help).
    private func setSwitchingUI(target: String) {
        guard let button = statusItem.button else { return }
        let base = currentStatusIcon()
        let dimmed = NSImage(size: base.size)
        dimmed.lockFocus()
        base.draw(at: .zero, from: .zero, operation: .sourceOver, fraction: 0.4)
        dimmed.unlockFocus()
        dimmed.isTemplate = base.isTemplate
        button.image = dimmed
        button.toolTip = "正在切换到 \(target)…"
    }

    private func clearSwitchingUI() {
        statusItem.button?.image = currentStatusIcon()
        refreshTitle()
    }

    /// Prefer the bundled template icon; the symbol also supports builds
    /// launched without the packaged resources.
    private func currentStatusIcon() -> NSImage {
        StatusIconRenderer.makeTemplate(style: MenuBarIconStyle.current)
            ?? NSImage(systemSymbolName: "arrow.left.arrow.right", accessibilityDescription: "Swivel Sync")
            ?? NSImage()
    }

    // MARK: - Status pulse
    //
    // When Claude's service status is anything other than "operational",
    // slowly pulse the whole menu bar icon's opacity. Motion breaks
    // through any color-on-color camouflage and reads at a glance —
    // useful when the profile color happens to share a hue with the
    // status-ray color (most of the current palette does). The pulse
    // is intentionally slow (~1.3s full cycle) and shallow (only down
    // to 55% opacity) so it reads as "heads up" rather than urgent.

    private static let pulseAnimationKey = "swivel.statusPulse"

    /// Start or stop the pulse based on the latest status snapshot.
    /// No-op if the already-running state matches the desired state.
    private func updateStatusPulse(for level: ClaudeStatusLevel?) {
        let shouldPulse: Bool = {
            switch level {
            case .minor?, .major?, .critical?, .maintenance?: return true
            default: return false
            }
        }()
        if shouldPulse {
            startStatusPulse()
        } else {
            stopStatusPulse()
        }
    }

    private func startStatusPulse() {
        guard let button = statusItem.button else { return }
        button.wantsLayer = true
        if button.layer?.animation(forKey: Self.pulseAnimationKey) != nil {
            return  // already pulsing
        }
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = 1.0
        anim.toValue = 0.55
        anim.duration = 1.3
        anim.autoreverses = true
        anim.repeatCount = .infinity
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        button.layer?.add(anim, forKey: Self.pulseAnimationKey)
    }

    private func stopStatusPulse() {
        statusItem.button?.layer?.removeAnimation(forKey: Self.pulseAnimationKey)
    }

    private static func idleToolTip(for manager: ProfileManager) -> String {
        if let target = manager.incompleteSwitchTarget() {
            return "Swivel Sync — 切换到 \(target) 未完成"
        } else if let id = manager.activeGateway(), let gateway = manager.gateways().first(where: { $0.id == id }) {
            return "Swivel Sync — 当前：\(gateway.name)"
        } else if let name = manager.activeProfile() {
            return "Swivel Sync — 当前：\(name)"
        } else {
            return "Swivel Sync — 未选账号"
        }
    }

    /// Keep the menu bar item compact — just the icon, no text. The profile
    /// color in the icon already identifies which account is active; the
    /// name lives in the tooltip and the menu itself.
    private func refreshTitle() {
        guard let button = statusItem.button else { return }
        let tooltip = Self.idleToolTip(for: manager)
        MainActor.assumeIsolated {
            button.title = ""
            button.toolTip = tooltip
        }
    }

    static func applyIdleStatusBarState(
        to button: NSButton,
        manager: ProfileManager,
        coordinator: SwitchCoordinator,
        icon: @autoclosure () -> NSImage
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !coordinator.isBusy else { return }
        let resolvedIcon = icon()
        let tooltip = idleToolTip(for: manager)
        MainActor.assumeIsolated {
            button.title = ""
            button.toolTip = tooltip
            button.image = resolvedIcon
        }
    }

    /// Refresh everything the user can see: tooltip, menu bar icon (unless an
    /// account/sync operation is currently displaying progress), and the view
    /// model feeding the popover.
    private func refreshUI() {
        if let button = statusItem.button {
            Self.applyIdleStatusBarState(
                to: button,
                manager: manager,
                coordinator: switcher,
                icon: currentStatusIcon()
            )
        }
        viewModel.refresh()
    }

    // MARK: - UI intents

    /// Bundle the SwiftUI popover's intents onto the existing handlers.
    /// Every closure closes the popover first: the handlers present
    /// modal NSAlerts, which would steal key status from the transient
    /// popover and dismiss it mid-interaction anyway — closing up front
    /// makes that deterministic.
    private func makeUIActions() -> UIActions {
        var actions = UIActions()
        let closing: (@escaping () -> Void) -> () -> Void = { [weak self] body in
            return {
                self?.statusItemController?.closePopover()
                body()
            }
        }
        actions.switchTo = { [weak self] name in
            self?.statusItemController?.closePopover()
            self?.performSwitch(to: .profile(name))
        }
        actions.refreshUsage = { [weak self] name in
            self?.viewModel.queryUsage(only: name) ?? false
        }
        actions.addAccount = closing { [weak self] in self?.handleAddAccount() }
        actions.updateCurrent = closing { [weak self] in self?.handleUpdateCurrent() }
        actions.rename = { [weak self] name in
            self?.statusItemController?.closePopover()
            self?.renameProfile(name)
        }
        actions.move = { [weak self] name, offset in
            guard let self = self else { return }
            do {
                try self.manager.moveProfile(name, by: offset)
                self.refreshUI()
            } catch {
                Dialogs.alert("调整顺序失败", style: .warning, detail: error.localizedDescription)
            }
        }
        actions.toggleUsage = { [weak self] name in
            guard let self = self else { return }
            do {
                try self.manager.toggleUsage(for: name)
                self.refreshUI()
            } catch {
                Dialogs.alert("保存设置失败", style: .warning, detail: error.localizedDescription)
            }
        }
        actions.syncNow = closing { [weak self] in self?.handleSyncNow() }
        actions.syncPreview = closing { [weak self] in self?.handleSyncPreview() }
        actions.syncSettings = closing { [weak self] in self?.openSyncSettings() }
        actions.localSettings = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.statusItemController?.closePopover()
                self.localSettingsWindow.show(store: self.localStore)
            }
        }
        actions.cpaSettings = { [weak self] in
            Task { @MainActor in
                guard let self = self else { return }
                self.statusItemController?.closePopover()
                self.cpaSettingsWindow.show(store: self.cpaStore)
            }
        }
        actions.apiSettings = { [weak self] in
            Task { @MainActor in
                guard let self = self else { return }
                self.statusItemController?.closePopover()
                self.apiSettingsWindow.show(store: self.cpaStore) { [weak self] in
                    guard let self else { return }
                    self.cpaSettingsWindow.show(store: self.cpaStore)
                }
            }
        }
        actions.switchToGateway = { [weak self] id in
            Task { @MainActor in
                self?.statusItemController?.closePopover()
                self?.switchToGateway(id)
            }
        }
        actions.addGateway = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.statusItemController?.closePopover()
                self.gatewaySettingsWindow.show(model: self.gatewayModel, addNew: true)
            }
        }
        actions.gatewaySettings = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.statusItemController?.closePopover()
                self.gatewaySettingsWindow.show(model: self.gatewayModel)
            }
        }
        actions.renameGateway = { [weak self] id in
            Task { @MainActor in
                guard let self, let gateway = self.manager.gateways().first(where: { $0.id == id }) else { return }
                self.statusItemController?.closePopover()
                guard let name = Dialogs.prompt(title: "重命名 \(gateway.name)", message: "输入这个 Gateway 的新名字。",
                                                actionTitle: "重命名", initialValue: gateway.name)?
                    .trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return }
                self.gatewayChange("重命名失败") { try self.gatewayModel.update { list in
                    if let i = list.firstIndex(where: { $0.id == id }) { list[i].name = name }
                } }
            }
        }
        actions.moveGateway = { [weak self] id, offset in
            Task { @MainActor in
                guard let self else { return }
                self.gatewayChange("调整顺序失败") { try self.gatewayModel.move(id, by: offset) }
            }
        }
        actions.setGatewayColor = { [weak self] id, hex in
            Task { @MainActor in
                guard let self else { return }
                self.gatewayChange("保存颜色失败") { try self.gatewayModel.update { list in
                    if let i = list.firstIndex(where: { $0.id == id }) { list[i].colorHex = hex }
                } }
            }
        }
        actions.deleteGateway = { [weak self] id in
            Task { @MainActor in
                guard let self, let gateway = self.manager.gateways().first(where: { $0.id == id }) else { return }
                self.statusItemController?.closePopover()
                guard Dialogs.confirm(title: "删除 Gateway「\(gateway.name)」？", message: "会移除它的配置和密钥。",
                                      confirmTitle: "删除") else { return }
                self.gatewayChange("删除失败") { try self.gatewayModel.remove(id) }
            }
        }
        actions.openSyncBackups = closing { [weak self] in
            guard let self = self else { return }
            let root = SyncEngine.backupRoot(for: self.manager)
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            NSWorkspace.shared.open(root)
        }
        actions.delete = { [weak self] name in
            self?.statusItemController?.closePopover()
            self?.deleteProfile(name)
        }
        actions.setColor = { [weak self] profile, hex in
            // No modal involved — keep the popover open so the user
            // sees the swatch change in place.
            self?.setProfileColor(profile: profile, hex: hex)
        }
        actions.generalSettings = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.statusItemController?.closePopover()
                self.generalSettingsWindow.show { [weak self] in self?.refreshUI() }
            }
        }
        actions.openStatusPage = { [weak self] in self?.handleOpenStatusPage() }
        actions.about = closing { [weak self] in self?.handleAbout() }
        actions.help = { [weak self] in self?.handleOpenHelp() }
        actions.quit = { NSApp.terminate(nil) }
        return actions
    }

    /// Minimal right-click menu — discoverability for menu-bar users
    /// and a guaranteed Quit path independent of SwiftUI.
    private func makeFallbackMenu() -> NSMenu {
        let menu = NSMenu()
        let about = NSMenuItem(title: "关于", action: #selector(handleAbout), keyEquivalent: "")
        about.target = self
        menu.addItem(about)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        return menu
    }

    // MARK: - Actions
    //
    // Invoked through the UIActions closure bundle (popover) and, for
    // About, the right-click fallback NSMenu's
    // selectors. Bodies unchanged from the NSMenu era — the dialogs,
    // alerts, and coordinator calls are the stable core the SwiftUI
    // popover delegates to.

    @MainActor private func switchToGateway(_ id: String) {
        guard let gateway = manager.gateways().first(where: { $0.id == id }) else { return }
        let key: String
        do { key = try gatewayModel.secret(for: id) } catch {
            Dialogs.alert("无法读取 Gateway 密钥", style: .warning, detail: error.localizedDescription)
            return
        }
        guard !key.isEmpty else {
            Dialogs.alert("\(gateway.name) 没有密钥", style: .warning, detail: "先在「Gateway 设置…」里填写密钥。")
            return
        }
        performSwitch(to: .gateway(gateway, apiKey: key))
    }

    @MainActor private func gatewayChange(_ failureTitle: String, _ change: () throws -> Void) {
        do { try change() } catch {
            Dialogs.alert(failureTitle, style: .warning, detail: error.localizedDescription)
        }
    }

    func handleAddAccount() {
        guard let name = Dialogs.prompt(
            title: "添加账号",
            message: "给这个账号起个名字（比如「个人」或「工作」）：",
            actionTitle: "添加"
        ) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try manager.validateProfileName(trimmed)
        } catch {
            Dialogs.alert("添加账号失败", style: .critical, detail: error.localizedDescription)
            return
        }
        if let existing = manager.existingProfileName(matching: trimmed) {
            if !Dialogs.confirm(
                title: "覆盖 \(existing)？",
                message: "已经有名为「\(existing)」的账号，覆盖会替换它保存的登录。",
                confirmTitle: "覆盖"
            ) { return }
        }
        do {
            let savedName = try manager.saveCurrent(as: trimmed)
            // Auto-assign the next unused preset color so new accounts show
            // up with a distinct identity immediately, without forcing the
            // user to navigate a submenu.
            if manager.profileColorHex(for: savedName) == nil {
                let used = manager.assignedColorHexes()
                let pick = MenuStyle.colorPresets.first { !used.contains($0.hex.uppercased()) }
                    ?? MenuStyle.colorPresets.first
                if let hex = pick?.hex {
                    try? manager.setProfileColorHex(hex, for: savedName)
                }
            }
            refreshUI()
            Dialogs.notify(title: "已添加 \(savedName)", body: "当前 Claude 登录已保存。")
        } catch {
            Dialogs.alert("添加账号失败", style: .critical, detail: error.localizedDescription)
        }
    }

    func handleUpdateCurrent() {
        if manager.incompleteSwitchTarget() == nil, manager.activeProfile() == nil {
            Dialogs.alert("没有当前账号", style: .informational,
                  detail: "先切换到一个账号，再用 Claude 当前的登录更新它。")
            return
        }
        let activeLabel = manager.activeProfile() ?? ""
        do {
            try manager.updateCurrent()
            refreshUI()
            Dialogs.notify(title: "已更新 \(activeLabel)", body: "快照已重新保存。")
        } catch {
            Dialogs.alert("更新失败", style: .critical, detail: error.localizedDescription)
        }
    }

    func renameProfile(_ oldName: String) {
        guard let newName = Dialogs.prompt(
            title: "重命名 \(oldName)",
            message: "输入这个账号的新名字。",
            actionTitle: "重命名",
            initialValue: oldName
        ) else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != oldName else { return }
        do {
            try manager.rename(profile: oldName, to: trimmed)
            viewModel.moveRecord(from: oldName, to: trimmed)
            AccountRowView.migrateCollapsedName(from: oldName, to: trimmed)
            refreshUI()
            Dialogs.notify(title: "已重命名", body: "\(oldName) → \(trimmed)")
        } catch {
            Dialogs.alert("重命名失败", style: .warning, detail: error.localizedDescription)
        }
    }

    func deleteProfile(_ name: String) {
        let backupCount = manager.listBackups(for: name).count
        let backupClause = backupCount > 0
            ? "这个账号的 \(backupCount) 份备份也会一起删除。"
            : ""
        if !Dialogs.confirm(
            title: "删除 \(name)？",
            message: "会删除保存的登录，不能撤销。\(backupClause)",
            confirmTitle: "删除"
        ) { return }
        do {
            try manager.delete(profile: name)
            viewModel.moveRecord(from: name, to: nil)
            refreshUI()
        } catch {
            Dialogs.alert("删除失败", style: .critical, detail: error.localizedDescription)
        }
    }

    func setProfileColor(profile: String, hex: String?) {
        do {
            try manager.setProfileColorHex(hex, for: profile)
            refreshUI()
        } catch {
            Dialogs.alert("保存颜色失败", style: .warning, detail: error.localizedDescription)
        }
    }

    @objc func handleAbout() {
        let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "dev"
        let build = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "?"

        let a = NSAlert()
        a.messageText = "Swivel Sync \(version) (build \(build))"
        a.informativeText = """
        用于管理 Claude 桌面版多账号与多平台用量的 macOS 菜单栏工具。

        主要功能
          · 账号切换：无需退出登录即可在多个 Claude 账号间切换
          · 对话列表同步：切换时自动同步侧边栏对话列表与文件夹顺序
          · Gateway：在官方服务与第三方推理网关间切换并统计本地用量
          · 用量查看：支持查看 Claude、CLI、CPA 与 API 额度及余额

        数据与隐私
          快照与记录均保存在本机，不收集遥测数据。用量查询仅在
          手动刷新或命令触发时联网。密钥保存在钥匙串中；使用
          Gateway 期间，其密钥另写入 Claude 的配置文件，切回官方
          账号时删除。

        非 Anthropic 官方工具，与相关服务商无隶属关系。
        """
        a.alertStyle = .informational
        a.addButton(withTitle: "好")
        a.addButton(withTitle: "帮助文档")
        a.addButton(withTitle: "GitHub")
        NSApp.activate(ignoringOtherApps: true)
        switch a.runModal() {
        case .alertSecondButtonReturn:
            if let url = URL(string: Self.helpDocURL) {
                NSWorkspace.shared.open(url)
            }
        case .alertThirdButtonReturn:
            if let url = URL(string: Self.helpURL) {
                NSWorkspace.shared.open(url)
            }
        default:
            break
        }
    }

    func handleOpenStatusPage() {
        if let url = URL(string: "https://status.claude.com") {
            NSWorkspace.shared.open(url)
        }
        // Nudge an immediate re-check in case the user noticed an issue and
        // wants the menu state to refresh without waiting for the next poll.
        statusChecker.checkNow()
    }

    func handleOpenHelp() {
        if let url = URL(string: Self.helpDocURL) {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Swivel Sync: sync actions

    func openSyncSettings() {
        syncSettingsWindow.show(
            manager: manager,
            onSyncNow: { [weak self] in self?.handleSyncNow() },
            onRestore: { [weak self] in self?.handleRestoreBackup() }
        )
    }

    func handleSyncNow() {
        switcher.performSync(
            preflight: {
                Dialogs.confirm(
                    title: "关闭 Claude 并立即同步？",
                    message: "Claude 会退出，然后同步侧边栏列表。同步完不会重新打开 Claude。对话框里没发出去的内容会丢失。",
                    confirmTitle: "同步"
                )
            },
            onBusy: {
                Dialogs.alert("同步失败", style: .warning, detail: ProfileError.busy.localizedDescription)
            },
            onStart: { [weak self] in
                self?.statusItemController?.closePopover()
                self?.syncSettingsWindow.close()
                self?.setSwitchingUI(target: "同步")
            },
            onProgress: { [weak self] status in
                guard let button = self?.statusItem.button else { return }
                MainActor.assumeIsolated {
                    button.toolTip = status
                }
            },
            onCompletion: { [weak self] outcome in
                guard let self = self else { return }
                self.clearSwitchingUI()
                switch outcome {
                case .success(let r) where r.ok:
                    Dialogs.notify(title: r.changed > 0 ? "已同步 \(r.changed) 处" : "各边已经一致", body: "Claude 保持关闭。")
                case .success(let r):
                    Dialogs.alert("同步失败", style: .warning,
                                  detail: "Claude 保持关闭。\n\n" + r.output)
                case .failure(let e):
                    Dialogs.alert("同步失败", style: .critical, detail: e.localizedDescription)
                }
            }
        )
    }

    func handleRestoreBackup() {
        let backups = SyncEngine.listBackups(manager: manager)
        guard !backups.isEmpty else {
            Dialogs.alert("没有可用的备份", style: .informational, detail: "同步一次后才会有备份。")
            return
        }

        let width: CGFloat = 240
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: width, height: 24))
        let parse = DateFormatter(); parse.dateFormat = "yyyyMMdd_HHmmss"
        let show = DateFormatter(); show.dateFormat = "yyyy-MM-dd HH:mm:ss"
        popup.addItems(withTitles: backups.map { url in
            let name = url.lastPathComponent
            let stamp = String(name.dropFirst("列表同步_".count).prefix(15))
            return parse.date(from: stamp).map { show.string(from: $0) } ?? name
        })

        let a = NSAlert()
        a.messageText = "恢复备份"
        // NSAlert centres its informative text, so the explanation sits in
        // the accessory view, left-aligned above the backup picker.
        let label = NSTextField(wrappingLabelWithString: "对话列表将恢复到所选时间：\n· 此时间点后删除的对话会恢复\n· 此时间点后新建的对话不受影响")
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.alignment = .left
        label.preferredMaxLayoutWidth = width
        let labelHeight = ceil(label.fittingSize.height)
        let gap: CGFloat = 10
        let box = NSView(frame: NSRect(x: 0, y: 0, width: width, height: labelHeight + gap + 24))
        label.frame = NSRect(x: 0, y: 24 + gap, width: width, height: labelHeight)
        box.addSubview(label)
        box.addSubview(popup)
        a.accessoryView = box
        a.addButton(withTitle: "恢复")
        a.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }
        syncSettingsWindow.close()

        let backup = backups[popup.indexOfSelectedItem]
        switcher.performRestore(
            from: backup,
            preflight: { true },
            onBusy: {
                Dialogs.alert("恢复失败", style: .warning, detail: ProfileError.busy.localizedDescription)
            },
            onStart: { [weak self] in
                self?.statusItemController?.closePopover()
                self?.setSwitchingUI(target: "恢复")
            },
            onProgress: { [weak self] status in
                guard let button = self?.statusItem.button else { return }
                MainActor.assumeIsolated {
                    button.toolTip = status
                }
            },
            onCompletion: { [weak self] outcome in
                guard let self = self else { return }
                self.clearSwitchingUI()
                switch outcome {
                case .success(let r) where r.ok:
                    Dialogs.notify(title: "已恢复", body: "对话列表已恢复到所选时间点。")
                case .success(let r):
                    Dialogs.alert("恢复失败", style: .warning,
                                  detail: "Claude 保持关闭。\n\n" + r.output)
                case .failure(let e):
                    Dialogs.alert("恢复失败", style: .critical, detail: e.localizedDescription)
                }
            }
        )
    }

    func handleSyncPreview() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let r = SyncEngine.run(manager: self.manager, dryRun: true)
            DispatchQueue.main.async {
                let a = NSAlert()
                a.messageText = r.ok ? "预览同步" : "预览失败"
                a.informativeText = r.changed > 0 ? "这次同步会改 \(r.changed) 处，下面是明细（没有改动文件）。" : ""
                let scroll = NSTextView.scrollableTextView()
                scroll.frame = NSRect(x: 0, y: 0, width: 460, height: 260)
                if let tv = scroll.documentView as? NSTextView {
                    tv.string = r.output
                    tv.isEditable = false
                    tv.font = .systemFont(ofSize: 12)
                }
                a.accessoryView = scroll
                a.addButton(withTitle: "好")
                NSApp.activate(ignoringOtherApps: true)
                a.runModal()
            }
        }
    }

    /// Canonical project URLs. Surfaced via the Help menu and the About
    /// dialog. Update these when the repository moves.
    static let helpURL = "https://github.com/uhovohu/swivel-sync-oss"
    static let helpDocURL = "https://github.com/uhovohu/swivel-sync-oss/blob/main/docs/help.zh-CN.md"

}

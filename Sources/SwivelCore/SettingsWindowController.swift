import AppKit
import SwiftUI

enum SettingsPage: String, CaseIterable {
    case general
    case claude
    case cli
    case cpa
    case api

    var helpAnchor: String {
        switch self {
        case .general: return "91-通用"
        case .claude: return "92-claude"
        case .cli: return "93-cli"
        case .cpa: return "94-cpa"
        case .api: return "95-api"
        }
    }

    @MainActor var helpDestination: URL {
        let document = AppDelegate.helpURL.appendingPathComponent("blob/main/docs/help.zh-CN.md")
        var components = URLComponents(url: document, resolvingAgainstBaseURL: false)
        components?.fragment = helpAnchor
        return components?.url ?? document
    }

    @MainActor
    func pageView<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            content()
        }
        .padding(.top, SettingsLayout.pageTopPadding)
        .padding(.horizontal, SettingsLayout.pageHorizontalPadding)
        .padding(.bottom, SettingsLayout.pageBottomPadding)
        .frame(width: SettingsLayout.windowWidth, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.settingsHelpDestination, helpDestination)
    }

    var image: NSImage? {
        SettingsToolbarIcon.image(for: self)
    }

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

enum SettingsToolbarIcon {
    static func image(for page: SettingsPage) -> NSImage? {
        let name = page == .general ? "SettingsGeneral" : "Settings" + page.title
        guard let url = Bundle.resourceURL(name, ext: "pdf"), let image = NSImage(contentsOf: url) else { return nil }
        image.isTemplate = true
        image.accessibilityDescription = page.title
        return image
    }
}

@MainActor
final class SettingsSelection {
    private static let defaultsKey = "settingsSelectedPage"
    private let defaults: UserDefaults

    var onChange: ((SettingsPage) -> Void)?
    var page: SettingsPage {
        didSet {
            guard oldValue != page else { return }
            defaults.set(page.rawValue, forKey: Self.defaultsKey)
            onChange?(page)
        }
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
    private let managed: ManagedWindow
    private let selection = SettingsSelection()
    private let generalModel: GeneralSettingsModel
    private let syncModel: SyncSettingsModel
    private let viewModel: SwivelViewModel
    private let localStore: LocalQuotaStore
    private let cpaStore: CPAStore
    private let gatewayModel: GatewaySettingsModel
    private var cpaModel: CPASettingsModel?
    private var apiModel: CPASettingsModel?

    init(managed: ManagedWindow, manager: ProfileManager, viewModel: SwivelViewModel, localStore: LocalQuotaStore, cpaStore: CPAStore,
         gatewayModel: GatewaySettingsModel, onSyncNow: @escaping () -> Void,
         onRestore: @escaping () -> Void, onIconChange: @escaping () -> Void, onClose: @escaping () -> Void) {
        self.managed = managed
        self.viewModel = viewModel
        self.localStore = localStore
        self.cpaStore = cpaStore
        self.gatewayModel = gatewayModel
        generalModel = GeneralSettingsModel(onIconChange: onIconChange)
        syncModel = SyncSettingsModel(manager: manager, onSyncNow: onSyncNow, onRestore: onRestore)
        managed.onClose = { [weak self] in
            self?.selection.onChange = nil
            onClose()
        }
    }

    func show(page requestedPage: SettingsPage? = nil, addGateway: Bool = false) {
        let page = requestedPage ?? selection.page
        if page == selection.page, selection.onChange != nil { reload(page) }
        selection.page = page
        if addGateway { gatewayModel.draft = GatewayDraft() }

        // Match Safari and Passwords settings windows: fixed width, content-driven
        // height per tab, and both minimize and zoom disabled (this is an accessory app).
        managed.show(title: selection.page.title) {
            SettingsTabController(selection: selection, onPageVisible: { [weak self] page in
                self?.reload(page)
            }, makePage: { [weak self] page in
                AnyView(page.pageView {
                    self?.pageContent(page)
                })
            })
        }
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

    @ViewBuilder
    private func pageContent(_ page: SettingsPage) -> some View {
        switch page {
        case .general:
            GeneralSettingsView(model: generalModel)
        case .claude:
            SyncSettingsView(model: syncModel, accountsModel: viewModel)
            GatewaySettingsView(model: gatewayModel)
                .padding(.top, 8)
        case .cli:
            LocalSettingsView(store: localStore)
        case .cpa:
            if let model = cpaModel {
                CPASettingsView(model: model, store: cpaStore)
                QuickSettingsView(model: model, store: cpaStore)
                    .padding(.top, 4)
            }
        case .api:
            if let model = apiModel {
                CPASettingsView(model: model, store: cpaStore)
            }
        }
    }
}

@MainActor
private final class SettingsViewport: ObservableObject {
    @Published var maxHeight: CGFloat?
}

private struct SettingsScrollPage: View {
    @ObservedObject var viewport: SettingsViewport
    let content: AnyView
    /// Pages without lists never outgrow the screen, so they get no scroll view.
    let scrolls: Bool

    var body: some View {
        if !scrolls {
            content.frame(width: SettingsLayout.windowWidth)
        } else if #available(macOS 13.3, *) {
            // Only scroll when the page is taller than the screen allows.
            scroll.scrollBounceBehavior(.basedOnSize)
        } else {
            scroll
        }
    }

    private var scroll: some View {
        // No indicator: it would flash while the window animates to a new height.
        ScrollView(.vertical) { content }
            .scrollIndicators(.never)
            .frame(maxHeight: viewport.maxHeight)
            .frame(width: SettingsLayout.windowWidth)
    }
}

@MainActor
final class SettingsTabController: NSTabViewController {
    private let selection: SettingsSelection
    private let onPageVisible: (SettingsPage) -> Void
    private let makePage: (SettingsPage) -> AnyView
    private var currentPage: SettingsPage?
    private let viewport = SettingsViewport()

    init(selection: SettingsSelection, onPageVisible: @escaping (SettingsPage) -> Void,
         makePage: @escaping (SettingsPage) -> AnyView) {
        self.selection = selection
        self.onPageVisible = onPageVisible
        self.makePage = makePage
        super.init(nibName: nil, bundle: nil)
        tabStyle = .toolbar
        // The system animates the window to each page's preferred height;
        // no crossfade between pages.
        transitionOptions = [.allowUserInteraction]
        for page in SettingsPage.allCases {
            let host = NSHostingController<SettingsScrollPage?>(rootView: nil)
            host.sizingOptions = [.preferredContentSize]
            host.title = page.title
            let item = NSTabViewItem(viewController: host)
            item.identifier = page.rawValue
            item.label = page.title
            item.image = page.image
            addTabViewItem(item)
        }
        selection.onChange = { [weak self] in self?.select($0) }
        select(selection.page)
    }

    required init?(coder: NSCoder) { nil }

    private func select(_ page: SettingsPage) {
        guard let index = SettingsPage.allCases.firstIndex(of: page) else { return }
        guard currentPage != page else { return }
        currentPage = page
        onPageVisible(page)
        if let host = tabViewItems[index].viewController as? NSHostingController<SettingsScrollPage?>,
           host.rootView == nil {
            host.rootView = SettingsScrollPage(viewport: viewport, content: makePage(page), scrolls: page != .general)
        }
        if selectedTabViewItemIndex != index { selectedTabViewItemIndex = index }
        guard isViewLoaded, let window = view.window else { return }
        window.title = page.title
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        guard let window = view.window else { return }
        window.toolbarStyle = .preference
        window.toolbar?.displayMode = .iconAndLabel
        if let index = SettingsPage.allCases.firstIndex(of: selection.page), selectedTabViewItemIndex != index {
            selectedTabViewItemIndex = index
        }
        window.title = selection.page.title
        updateViewport()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didChangeScreenNotification, object: window)
        center.addObserver(self, selector: #selector(updateViewport), name: NSWindow.didChangeScreenNotification, object: window)
        center.removeObserver(self, name: NSWindow.didResizeNotification, object: window)
        center.addObserver(self, selector: #selector(keepOnScreen), name: NSWindow.didResizeNotification, object: window)
        keepOnScreen(nil)
    }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        guard tabView.window?.isVisible == true, let id = tabViewItem?.identifier as? String,
              let page = SettingsPage(rawValue: id), page != currentPage else { return }
        selection.page = page
    }

    @objc private func updateViewport() {
        guard let window = view.window, let screen = window.screen ?? NSScreen.main else { return }
        viewport.maxHeight = floor(window.contentRect(forFrameRect: screen.visibleFrame).height)
    }

    @objc private func keepOnScreen(_ notification: Notification?) {
        guard let window = view.window, let screen = window.screen ?? NSScreen.main else { return }
        if window.frame.minY < screen.visibleFrame.minY {
            window.setFrameOrigin(NSPoint(x: window.frame.minX, y: screen.visibleFrame.minY))
        }
    }
}

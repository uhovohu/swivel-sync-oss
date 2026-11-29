import SwiftUI

/// Main popover content — the successor to the old NSMenu. Same
/// information architecture, one glass surface:
///
///   ┌──────────────────────────────┐
///   │ ⚠ status banner (if degraded)│
///   │ ▣ Personal          [Update] │   header: active account
///   │ ──────────────────────────── │
///   │ Usage · 5-hour window        │
///   │ ▣ Personal    ▓▓▓░ 73%       │   account rows
///   │ ▣ Work        ░░░░  ✓        │
///   │ ＋ Add Account…              │
///   │ ──────────────────────────── │
///   │ ● operational           ⚙︎   │   footer
///   └──────────────────────────────┘
struct PopoverRootView: View {
    @ObservedObject var model: SwivelViewModel
    @ObservedObject var cpaStore: CPAStore
    @ObservedObject var localStore: LocalQuotaStore
    @AppStorage("selectedQuotaPage") private var selectedPage = "Claude"
    let actions: UIActions

    private let popoverWidth: CGFloat = 280

    var body: some View {
        PopoverContentLayout {
            content
        }
        .frame(width: popoverWidth)
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
        // The real glass is a behind-window NSVisualEffectView installed by
        // StatusItemController (a SwiftUI blur material can't blur through
        // the clear popover, and would just gray out flat). We layer only a
        // legibility scrim on top so the muted row text stays readable over
        // a bright wallpaper.
        .glassLegibilityScrim()
        // Switching pages never queries: all pages show their stored
        // records. The Claude page rebuilds its rows from stored records.
        .onChange(of: selectedPage) { page in
            if page == "Claude" { model.refresh() }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let status = model.serviceStatus,
               status.level != .none, status.level != .unknown {
                statusBanner(status)
            }

            pagePicker
            if page == "CLI" {
                CPAPageView(localStore: localStore, style: CPAStyle(width: popoverWidth), openSettings: actions.localSettings)
            } else if page == "CPA" {
                CPAPageView(store: cpaStore, style: CPAStyle(width: popoverWidth), openSettings: actions.cpaSettings)
            } else if page == "API" {
                APIPageView(store: cpaStore, style: CPAStyle(width: popoverWidth), openSettings: actions.apiSettings)
            } else if model.accounts.isEmpty {
                onboarding
            } else {
                accountSection
            }

            Divider().padding(.horizontal, 12)
            footer
        }
    }

    private var pagePicker: some View {
        // All pages use the CPA page's sizes, so nothing shifts on a switch.
        let style = CPAStyle(width: popoverWidth)
        return HStack(spacing: style.controlGap) {
            if visiblePages.count > 1 {
                PageTabs(selection: $selectedPage, pages: visiblePages)
            } else {
                Spacer()
            }
            RefreshButton(style: style,
                          busy: pageIsRefreshing) {
                switch page {
                case "CLI": return localStore.refreshAll()
                case "CPA": return cpaStore.refreshAll()
                case "API": return cpaStore.refreshAllAPI()
                default: return model.queryUsage()
                }
            }
        }
        .padding(.leading, 19)
        .padding(.trailing, 14)
        .padding(.top, style.headerTop)
        .padding(.bottom, style.headerBottom)
    }

    /// Claude always; CLI, CPA and API only once something is configured
    /// for them (their settings stay in the gear menu either way).
    private var visiblePages: [String] {
        var pages = ["Claude"]
        if !localStore.selections.isEmpty { pages.append("CLI") }
        if !cpaStore.sources.isEmpty || !cpaStore.quickSources.isEmpty { pages.append("CPA") }
        if !cpaStore.apiSources.isEmpty { pages.append("API") }
        return pages
    }

    /// The selected page, falling back to Claude when it has been hidden.
    private var page: String { visiblePages.contains(selectedPage) ? selectedPage : "Claude" }

    private var pageIsRefreshing: Bool {
        switch page {
        case "CLI": return localStore.isRefreshing
        case "CPA": return cpaStore.isRefreshing
        case "API": return cpaStore.isRefreshingAPI
        default: return model.isQueryingUsage
        }
    }

    // MARK: - Status banner

    private func statusBanner(_ status: ClaudeStatusSnapshot) -> some View {
        Button(action: actions.openStatusPage) {
            HStack(spacing: 8) {
                Circle()
                    .fill(MenuStyle.statusColor(for: status.level))
                    .frame(width: 8, height: 8)
                Text("Claude: \(status.description)")
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(2)
                    // Keep both lines on every page: the CPA page's scroll
                    // view otherwise squeezes the banner to one line.
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
            }
            .padding(.leading, 17)   // Swivel Sync: left margin matches the right icon column
            .padding(.trailing, 12)
            .padding(.vertical, 8)
            .background(MenuStyle.statusColor(for: status.level).opacity(0.12))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("打开 Claude 状态页")
    }

    // MARK: - Accounts

    /// Section header: usage-mode label on the left, the re-save control on
    /// the right (only when there's an active account). The active account
    /// itself is identified by the bold ✓ row below — no separate header
    /// echoing it.
    private var sectionHeader: some View {
        // Same font and position as the CPA page's group title (TCS), so the
        // line stays put on a page switch. The icons ride in an overlay and
        // don't change the line's height.
        let style = CPAStyle(width: popoverWidth)
        return HStack(spacing: 0) {
            Text("实时用量 · 5h / 7d")
                .font(style.groupFont)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .overlay(alignment: .trailing) {
            HStack(spacing: 8) {
                // Oldest query time among the accounts, like a CPA group's.
                if let date = model.oldestQueryTime {
                    Text(QuotaRecordStore.clock(date))
                        .font(style.groupDetailFont)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                }
                headerIcons
            }
        }
        .padding(.leading, 19)   // Swivel Sync: left margin matches the right icon column
        .padding(.trailing, 14)
        .padding(.top, style.groupTop)
        .padding(.bottom, 4)
    }

    private var headerIcons: some View {
        HStack(spacing: 8) {
            syncMenu
            if let active = model.activeName, model.activeGatewayID == nil {
                Button(action: actions.updateCurrent) {
                    Image(systemName: "square.and.arrow.down")
                        .resizable()
                        .scaledToFit()
                        .fontWeight(.medium)
                        .frame(width: 14, height: 14)
                        .foregroundStyle(.secondary)
                        // Swivel Sync: same 24pt slot as the rows' ⇆ / ✓
                        // column so the icon lines up with it.
                        .frame(width: 24)
                        .offset(y: -0.5)   // tray glyph sits low; nudge up to balance
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("用当前 Claude 登录状态重新保存 \(active) 的快照")
            }
        }
    }

    private var accountSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            sectionHeader

            ForEach(model.accounts) { account in
                AccountRowView(account: account, actions: actions, style: CPAStyle(width: popoverWidth))
                    .padding(.leading, 13)   // Swivel Sync: left margin matches the right icon column
                    .padding(.trailing, 8)
            }

            addAccountRow
                .padding(.top, 2)
                .padding(.bottom, 8)

            // Like the CLI/CPA/API pages: shown once a gateway is configured;
            // 「Gateway 设置…」 in the gear menu is the way to add the first one.
            if !model.gateways.isEmpty {
                Divider().padding(.horizontal, 12)
                gatewaySection
            }
        }
    }

    // MARK: - Gateways

    private var gatewaySection: some View {
        let style = CPAStyle(width: popoverWidth)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text("Gateway")
                    .font(style.groupFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text("\(model.gateways.count) 账号")
                    .font(style.groupDetailFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.trailing, style.rightInset)
            }
                .padding(.leading, 19)
                .padding(.trailing, 14)
                .padding(.top, style.groupTop)
                .padding(.bottom, 4)

            ForEach(model.gateways) { gateway in
                GatewayRowView(gateway: gateway, isActive: gateway.id == model.activeGatewayID,
                               usage: model.gatewayUsage[gateway.id] ?? [], actions: actions)
                    .padding(.leading, 13)
                    .padding(.trailing, 8)
            }

            addRow("添加 Gateway…", help: "添加一个第三方推理网关", action: actions.addGateway)
                .padding(.top, 2)
                .padding(.bottom, 8)
        }
    }

    private var addAccountRow: some View {
        addRow("添加账号…", help: "把当前 Claude 登录的账号存为新账号", action: actions.addAccount)
    }

    private func addRow(_ title: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "plus.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(.system(size: 12))
                Spacer()
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightButtonStyle())
        .padding(.leading, 13)   // Swivel Sync: left margin matches the right icon column
        .padding(.trailing, 8)
        .help(help)
    }

    // MARK: - Onboarding (zero accounts)

    private var onboarding: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("欢迎使用 Swivel Sync")
                .font(.system(size: 13, weight: .bold))
            Text("快速切换 Claude 账号。")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 6) {
                Text("1. 在 Claude 里登录一个账号")
                Text("2. 把它存为账号")
                Text("3. 退出登录，登另一个账号，也存下来")
            }
            .font(.system(size: 12))
            .foregroundStyle(.secondary)

            Button("把当前登录存为账号…", action: actions.addAccount)
                .controlSize(.regular)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 8) {
            if page == "CLI" {
                Text("\(localStore.selections.count) CLI")
                    .font(CPAStyle(width: popoverWidth).footerFont)
                    .foregroundStyle(.secondary)
            } else if page == "CPA" {
                let quickCount = cpaStore.quickSources.count
                Text("\(cpaStore.sources.count) CPA" + (quickCount > 0 ? " · \(quickCount) Quick" : ""))
                    .font(CPAStyle(width: popoverWidth).footerFont)
                    .foregroundStyle(.secondary)
            } else if page == "API" {
                Text("\(cpaStore.apiSources.count) API")
                    .font(CPAStyle(width: popoverWidth).footerFont)
                    .foregroundStyle(.secondary)
            } else {
                Button(action: actions.openStatusPage) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(footerStatusColor)
                            .frame(width: 7, height: 7)
                        Text(footerStatusText)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("打开 Claude 状态页")
            }

            Spacer()

            settingsMenu
        }
        .padding(.leading, 19)   // Swivel Sync: left margin matches the right icon column
        .padding(.trailing, 14)
        .padding(.vertical, 9)
    }

    private var footerStatusColor: Color {
        guard let status = model.serviceStatus else { return Color(.systemGray) }
        return MenuStyle.statusColor(for: status.level)
    }

    private var footerStatusText: String {
        guard let status = model.serviceStatus else { return "正在检查 Claude 状态…" }
        switch status.level {
        case .none: return "Claude 服务正常"
        case .minor, .major, .critical: return "Claude: \(status.description)"
        case .maintenance: return "Claude：维护中"
        case .unknown: return "Claude：状态未知"
        }
    }

    /// Swivel Sync: header sync menu. A plain Button that pops a native
    /// NSMenu, because a SwiftUI borderless Menu forces its icon to the full
    /// label color; this way it can stay gray like the icon beside it.
    private var syncMenu: some View {
        Button {
            ClosureMenu.popUp([
                ("关闭 Claude 并立即同步", actions.syncNow),
                ("预览同步…", actions.syncPreview),
                nil,
                ("同步设置…", actions.syncSettings),
                ("打开备份文件夹", actions.openSyncBackups),
            ])
        } label: {
            Image(systemName: "arrow.triangle.2.circlepath")
                .resizable()
                .scaledToFit()
                .fontWeight(.medium)
                .frame(width: 13.5, height: 13.5)   // glyph size
                .frame(width: 14, height: 14)       // hit area
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("同步")
    }

    private var settingsMenu: some View {
        Menu {
            Button("通用设置…", action: actions.generalSettings)
            Button("同步设置…", action: actions.syncSettings)
            Button("CLI 设置…", action: actions.localSettings)
            Button("CPA 设置…", action: actions.cpaSettings)
            Button("API 设置…", action: actions.apiSettings)
            Button("Gateway 设置…", action: actions.gatewaySettings)
            Divider()
            Button("帮助与文档", action: actions.help)
            Button("关于", action: actions.about)
            Divider()
            Button("退出", action: actions.quit)
        } label: {
            Image(systemName: "gearshape.fill")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("设置")
    }
}

/// Measures the ideal height and pins the content to the top while AppKit resizes.
private struct PopoverContentLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        var size = subviews[0].sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        // AppKit places the popover window on whole points; a fractional height
        // lands its top edge on alternating half points and nudges everything by a pixel.
        size.height = size.height.rounded(.up)
        return size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, anchor: .topLeading,
                          proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}

/// Row-shaped button feedback: subtle rounded highlight on hover, a bit
/// stronger while pressed. Matches the NSMenu row affordance closely
/// enough that the popover doesn't feel foreign next to real menus.
struct HoverHighlightButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        // @State needs a real View for storage — a ButtonStyle struct
        // isn't installed in the hierarchy, so hover state lives in
        // this inner body view instead.
        HighlightBody(configuration: configuration)
    }

    private struct HighlightBody: View {
        let configuration: Configuration
        @State private var hovering = false

        var body: some View {
            configuration.label
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(
                            configuration.isPressed
                                ? Color.primary.opacity(0.12)
                                : hovering ? Color.primary.opacity(0.08) : .clear
                        )
                )
                .onHover { hovering = $0 }
        }
    }
}

/// Pops a native menu at the mouse location; items run Swift closures.
final class ClosureMenu: NSObject {
    private let handlers: [() -> Void]
    private init(_ handlers: [() -> Void]) { self.handlers = handlers }

    @objc private func fire(_ sender: NSMenuItem) { handlers[sender.tag]() }

    static func popUp(_ items: [(String, () -> Void)?]) {
        let target = ClosureMenu(items.compactMap { $0?.1 })
        let menu = NSMenu()
        var idx = 0
        for item in items {
            guard let (title, _) = item else { menu.addItem(.separator()); continue }
            let mi = NSMenuItem(title: title, action: #selector(fire(_:)), keyEquivalent: "")
            mi.target = target
            mi.tag = idx
            idx += 1
            menu.addItem(mi)
        }
        // Keep the target alive while the menu is open (popUp is modal).
        withExtendedLifetime(target) {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }
}

/// Refresh icon: spins while a query runs; a press that only hits the cache
/// gets a single half-second turn so it never looks dead.
struct RefreshButton: View {
    let style: CPAStyle
    let busy: Bool
    /// An account row's own button: sized and coloured like the collapse
    /// chevron beside it (given here), instead of the page button's look.
    var rowIcon: (font: Font, width: CGFloat, height: CGFloat)? = nil
    /// Runs the refresh; returns true if a real query started.
    let action: () -> Bool
    @State private var angle: Double = 0

    var body: some View {
        Button {
            if !action() {
                withAnimation(.easeInOut(duration: 0.5)) { angle += 360 }
            }
        } label: {
            TimelineView(.animation(paused: !busy)) { context in
                Image(systemName: "arrow.clockwise")
                    .font(rowIcon?.font ?? style.refreshFont)
                    .foregroundStyle(rowIcon == nil ? Color.secondary : Color.primary)
                    .rotationEffect(.degrees(busy ? spin(at: context.date) : angle))
                    .frame(width: rowIcon?.width ?? style.refreshWidth,
                           height: rowIcon?.height ?? style.refreshHeight)
                    .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .help(rowIcon == nil ? "刷新" : "只刷新这个号")
    }

    /// One turn per 0.9 s, continuing from wherever the icon rests.
    private func spin(at date: Date) -> Double {
        angle + date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.9) / 0.9 * 360
    }
}

/// The page switch at the top of the popover. Drawn by hand, because the
/// system segmented control fixes its own font: 12-point semibold labels, the
/// same weight selected or not — the selected page differs by color only.
private struct PageTabs: View {
    @Binding var selection: String
    let pages: [String]
    @Namespace private var slider

    var body: some View {
        HStack(spacing: 0) {
            ForEach(pages, id: \.self) { page in
                let selected = page == selection
                Button {
                    // The selected block slides to the new page.
                    withAnimation(.easeInOut(duration: 0.2)) { selection = page }
                } label: {
                    Text(page)
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(selected ? Color.white : Color.primary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 20)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: 5)
                                    .fill(Color.primary.opacity(0.45))
                                    .matchedGeometryEffect(id: "selected", in: slider)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(1)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.1)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("额度页面")
    }
}

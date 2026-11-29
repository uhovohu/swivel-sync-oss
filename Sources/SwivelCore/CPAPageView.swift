import SwiftUI

struct CPAPageView: View {
    private struct Group: Identifiable {
        let id: String
        let name: String
        let result: CPAResult?
        var isListing = false
        var isEnabled: (String) -> Bool = { _ in true }
        var isQuerying: (String) -> Bool = { _ in false }
        var refresh: ((String) -> Bool)? = nil
        var move: ((String, Int) -> Void)? = nil
        var toggle: ((String) -> Void)? = nil
    }

    private let groups: [Group]
    private let page: String
    let style: CPAStyle
    let openSettings: () -> Void

    init(store: CPAStore, style: CPAStyle, openSettings: @escaping () -> Void) {
        page = "CPA"
        self.style = style
        self.openSettings = openSettings
        let results = store.cpaResults
        func group(id: String, name: String, result: CPAResult?, kind: CPAAccountSourceKind) -> Group {
            let isQuick = kind == .quick
            return Group(id: id, name: isQuick ? name : name.uppercased(), result: result,
                  isListing: isQuick ? store.isQueryingQuick(id) : store.isListing(id),
                  isEnabled: { store.isUsageEnabled(sourceID: id, accountID: $0, kind: kind) },
                  // One request returns every account of the source, so a row refreshes the group.
                  isQuerying: { isQuick ? store.isQueryingQuick(id) : store.isQuerying(sourceID: id, accountID: $0) },
                  refresh: { isQuick ? store.refreshQuick(id: id) : store.refreshAccount(sourceID: id, accountID: $0) },
                  move: { store.moveAccount(sourceID: id, accountID: $0, delta: $1, kind: kind) },
                  toggle: { store.toggleUsage(sourceID: id, accountID: $0, kind: kind) })
        }
        groups = store.sources.map { source in
            group(id: source.id, name: source.name, result: results[source.id], kind: .cpa)
        } + store.quickSources.map { source in
            group(id: source.id, name: source.name, result: store.quickResult(source.id), kind: .quick)
        }
    }

    init(localStore: LocalQuotaStore, style: CPAStyle, openSettings: @escaping () -> Void) {
        page = "CLI"
        self.style = style
        self.openSettings = openSettings
        // One group per tool (AGY …), each listing that tool's accounts.
        let accounts = localStore.accounts
        var kinds: [String] = []
        for account in accounts where !kinds.contains(account.kind) { kinds.append(account.kind) }
        groups = kinds.map { kind in
            let members = accounts.filter { $0.kind == kind }
            return Group(id: "local-\(kind)", name: LocalLogin.toolName(kind),
                         result: CPAResult(accounts: members, fetchedAt: members.compactMap(\.fetchedAt).min()),
                         isQuerying: localStore.isQuerying, refresh: localStore.refresh,
                         toggle: { id in
                             do { try localStore.disable(id) }
                             catch { Dialogs.alert("保存 CLI 设置失败", style: .warning, detail: error.localizedDescription) }
                         })
        }
    }

    var body: some View {
        QuotaPageScrollView(style: style) {
            VStack(alignment: .leading, spacing: 0) {
                if groups.isEmpty {
                    VStack(spacing: style.emptySpacing) {
                        Text(page == "CLI" ? "还没有启用 CLI 登录" : "还没有配置 CPA").foregroundStyle(.secondary)
                        Button("打开 \(page) 设置…", action: openSettings)
                    }
                    .font(style.detailFont)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, style.emptyPadding)
                }
                ForEach(groups) { group in
                    // A line between one CPA and the next; each CPA is then
                    // laid out the same way (title, then its accounts).
                    if group.id != groups.first?.id {
                        // 12 pt from the popover edges, like every other divider in the panel.
                        Divider()
                            .padding(.leading, 12 - style.leftMargin)
                            .padding(.trailing, 12 - style.rightMargin)
                            .padding(.top, style.groupTop)
                    }
                    quotaGroup(group)
                }
            }
            .padding(.leading, style.leftMargin)
            .padding(.trailing, style.rightMargin)
            .padding(.bottom, style.groupTop)
        }
    }

    private func quotaGroup(_ group: Group) -> some View {
        let result = group.result
        return VStack(alignment: .leading, spacing: style.groupAccountsGap) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(group.name)
                    .font(style.groupFont).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
                Text(groupDetail(result))
                    .font(style.groupDetailFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.trailing, style.rightInset)
            }
            VStack(alignment: .leading, spacing: style.accountGap) {
                if let error = result?.error {
                    Text(error).font(style.detailFont).foregroundStyle(.secondary)
                } else if result == nil {
                    Text(group.isListing ? "正在查询…" : "尚未查询")
                        .font(style.detailFont).foregroundStyle(.secondary)
                } else if result?.accounts.isEmpty == true {
                    Text("没有启用的账号").font(style.detailFont).foregroundStyle(.secondary)
                }
                ForEach(result?.accounts ?? []) { account in
                    CPAAccountView(account: account, collapseKey: group.id + "/" + account.id, style: style,
                                   usageEnabled: group.isEnabled(account.id),
                                   isQuerying: group.isQuerying(account.id),
                                   refresh: group.refresh.map { refresh in { refresh(account.id) } },
                                   move: group.move.map { move in { move(account.id, $0) } },
                                   toggleUsage: group.toggle.map { toggle in { toggle(account.id) } })
                }
            }
        }
        .padding(.top, style.groupTop)
    }

    private func groupDetail(_ result: CPAResult?) -> String {
        // The time is the oldest query time among this CPA's accounts.
        let count = result?.accounts.count ?? 0
        return "\(count) 账号 · \(result?.fetchedAt.map { QuotaRecordStore.clock($0) } ?? "—")"
    }
}

struct CPAAccountView: View {
    let account: CPAAccountQuota
    let collapseKey: String
    let style: CPAStyle
    let usageEnabled: Bool
    let isQuerying: Bool
    /// Starts a refresh from this row; true if a query really started.
    let refresh: (() -> Bool)?
    let move: ((Int) -> Void)?
    let toggleUsage: (() -> Void)?
    @State private var hovering = false
    @AppStorage("collapsedCPAAccounts") private var collapsedRaw = ""

    private var collapsed: Bool { CollapsedIDs.contains(collapsedRaw, collapseKey) }
    private var isAntigravity: Bool { account.kind.lowercased() == "antigravity" }
    private var isQuick: Bool { account.kind == "quick" }
    private var showsResetAtZero: Bool { isQuick || account.kind == "opencode" }
    private var serviceName: String {
        switch account.kind.lowercased() {
        case "codex": return "Codex"
        case "antigravity": return "Antigravity"
        case "claude": return "Claude"
        case "xai": return "xAI"
        case "gemini-web2api": return "Gemini Web"
        case "quick": return "Quick"
        case "opencode": return "OpenCode"
        default: return account.kind
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: style.titleGap) {
            HStack(spacing: style.titleSpacing) {
                Text(serviceName).font(style.serviceFont).fixedSize()
                Text([account.plan, account.email.isEmpty ? nil : account.email].compactMap { $0 }.joined(separator: " "))
                    .font(style.detailFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                // Takes no width at rest, so the email shows in full; on
                // hover the controls take their room and the email shortens.
                trailingAccessory
                    .frame(width: hovering ? nil : 0, alignment: .trailing)
                    .clipped()
            }
            if !collapsed {
                // Quick responses carry the batch timestamp even on account errors.
                if account.fetchedAt == nil || (isQuick && account.error != nil && account.groups.isEmpty) {
                    // Disabled accounts retain old data, but add no empty-state text.
                    if usageEnabled && account.error != nil {
                        Text("这次没查到").font(style.detailFont).foregroundStyle(.secondary)
                            .help(account.error ?? "")
                    }
                } else if account.kind.lowercased() == "xai", account.groups.allSatisfy({ $0.buckets.isEmpty }) {
                    HStack(spacing: style.labelBarGap) {
                        Text("7d").font(style.labelFont).frame(width: style.labelWidth, alignment: .trailing)
                        Text("本周还没用过").font(style.detailFont)
                    }
                    .foregroundStyle(.secondary)
                    .frame(height: style.rowHeight)
                } else {
                    ForEach(Array(account.groups.enumerated()), id: \.offset) { _, group in
                        if isAntigravity {
                            Text(groupName(group.name))
                                .font(style.subgroupFont)
                                .foregroundStyle(.secondary)
                                .padding(.top, style.subgroupTop)
                        }
                        ForEach(Array(orderedBuckets(group.buckets).enumerated()), id: \.offset) { _, bucket in
                            QuotaBucketRow(bucket: bucket, label: label(bucket.window), style: style,
                                           showsResetAtZero: showsResetAtZero)
                        }
                    }
                    if showsResetAtZero, !account.cooldowns.isEmpty {
                        let cooldowns = isQuick ? account.cooldowns.prefix(1) : account.cooldowns[...]
                        TimelineView(.everyMinute) { context in
                            ForEach(cooldowns.filter { $0.until > context.date }, id: \.model) { cooldown in
                                let minutes = Int(ceil(cooldown.until.timeIntervalSince(context.date) / 60))
                                Text("冷却：\(cooldown.model) 到 \(QuotaRecordStore.clock(cooldown.until))（还有 \(minutes) 分钟）")
                                    .font(style.detailFont).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        // Hover highlights the whole account, like the Claude page's rows.
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 6).fill(hovering ? Color.primary.opacity(0.08) : .clear))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .padding(.horizontal, -6)
        .padding(.vertical, -4)
    }

    private var trailingAccessory: some View {
        HStack(spacing: style.rowAccessoryGap) {
            if let note = account.hoverNote {
                Text(note).font(style.groupDetailFont).foregroundStyle(.secondary).fixedSize()
            }
            if usageEnabled || account.fetchedAt != nil {
                Text(account.fetchedAt.map { QuotaRecordStore.clock($0) } ?? "")
                    .font(style.groupDetailFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(width: style.rowTimeWidth, alignment: .trailing)
                    .help(account.error.map { "上次查询失败：\($0)" } ?? "")
                if usageEnabled, let refresh {
                    RefreshButton(style: style, busy: isQuerying,
                                  rowIcon: (style.chevronFont, style.chevronWidth, style.chevronHeight),
                                  action: refresh)
                } else {
                    Color.clear.frame(width: style.chevronWidth, height: style.chevronHeight)
                }
            }
            HStack(spacing: style.rowAccessoryGap) {
                Button(action: toggleCollapsed) {
                    Image(systemName: collapsed ? "chevron.down" : "chevron.up")
                        .font(style.chevronFont)
                        .foregroundStyle(.primary)
                        .frame(width: style.chevronWidth, height: style.chevronHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(collapsed ? "展开" : "收起")
                if move != nil || toggleUsage != nil { manageMenu }
            }
            .frame(width: style.rowManagementWidth, height: style.chevronHeight, alignment: .trailing)
        }
        .frame(height: style.chevronHeight)
        .fixedSize()
        .opacity(hovering ? 1 : 0)
        .allowsHitTesting(hovering)
    }

    private var manageMenu: some View {
        Menu {
            if let move {
                Button("上移") { move(-1) }
                Button("下移") { move(1) }
            }
            if let toggleUsage {
                Button(action: toggleUsage) {
                    labelWithCheck("查询用量", checked: usageEnabled)
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(style.rowMenuFont)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    private func toggleCollapsed() {
        collapsedRaw = CollapsedIDs.toggling(collapsedRaw, collapseKey)
    }

    private func groupName(_ raw: String) -> String {
        if raw == "Gemini Models" { return "Gemini" }
        if raw.localizedCaseInsensitiveContains("Argon") { return "Argon" }
        if raw.localizedCaseInsensitiveContains("Claude") || raw.localizedCaseInsensitiveContains("GPT") { return "Claude / GPT" }
        return raw
    }

    private func orderedBuckets(_ buckets: [CPAQuotaBucket]) -> [CPAQuotaBucket] {
        guard ["codex", "antigravity", "gemini-web2api", "claude", "xai"].contains(account.kind.lowercased()) else { return buckets }
        let rank = ["five_hour": 0, "weekly": 1, "seven_day": 1, "seven_day_fable": 2]
        return buckets.enumerated().sorted {
            let lhs = rank[$0.element.window, default: 3]
            let rhs = rank[$1.element.window, default: 3]
            return lhs == rhs ? $0.offset < $1.offset : lhs < rhs
        }.map(\.element)
    }

    private func label(_ window: String) -> String {
        guard ["codex", "antigravity", "gemini-web2api", "claude", "xai"].contains(account.kind.lowercased()) else { return window }
        switch window {
        case "five_hour": return "5h"
        case "weekly", "seven_day": return "7d"
        case "seven_day_fable": return "Fable"
        default: return window
        }
    }
}

struct QuotaBucketRow: View {
    let bucket: CPAQuotaBucket
    let label: String
    let style: CPAStyle
    let showsResetAtZero: Bool

    var body: some View {
        let usage = bucket.remainingFraction.map { max(0, min(1, 1 - $0)) }
        let percent = usage.map { Int(($0 * 100).rounded()) }
        let color = usage.map { UsageFormatting.usageColor($0) } ?? Color.secondary
        let showsReset = showsResetAtZero || (percent ?? 0) != 0
        HStack(spacing: 0) {
            Text(label)
                .font(bucket.window == "seven_day_fable" ? style.fableFont : style.labelFont)
                .foregroundStyle(.secondary)
                .fixedSize()
                .frame(width: style.labelWidth, alignment: .trailing)
                .padding(.trailing, style.labelBarGap)
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color(.quaternaryLabelColor))
                    Capsule().fill(color).frame(width: geometry.size.width * CGFloat(usage ?? 0))
                }
            }
            .frame(width: style.barWidth, height: style.barHeight)
            .padding(.trailing, style.columnGap)
            Text(percent.map { "\($0)%" } ?? "—")
                .font(style.percentageFont)
                .foregroundStyle((usage ?? 0) >= UsageFormatting.warningAt ? color : .primary)
                .monospacedDigit()
                .fixedSize()
                .frame(width: style.percentWidth, alignment: .trailing)   // same as the Claude page
                .padding(.trailing, style.columnGap)
            Text(showsReset ? resetText : "")
                .font(style.countdownFont)
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize()
            Spacer(minLength: 0)
        }
        .frame(height: style.rowHeight)
    }

    private var resetText: String {
        bucket.resetTime.map { UsageFormatting.shortResetDelta(to: $0) } ?? ""
    }
}

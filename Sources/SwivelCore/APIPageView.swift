import SwiftUI

struct APIPageView: View {
    @ObservedObject var store: CPAStore
    let style: CPAStyle

    var body: some View {
        let subscriptions = store.visibleAPIs.filter { $0.kind.isSubscription }
        let groups = apiGroups
        let results = store.apiResults
        QuotaPageScrollView(style: style) {
            VStack(alignment: .leading, spacing: 0) {
                if !subscriptions.isEmpty {
                    subscriptionSection(sources: subscriptions, results: results)
                        .padding(.leading, style.leftMargin)
                        .padding(.trailing, style.rightMargin)
                }
                if !subscriptions.isEmpty && !groups.isEmpty {
                    Divider()
                        .padding(.horizontal, 12)
                        .padding(.top, style.groupTop)
                }
                if !groups.isEmpty {
                    balanceSection(groups: groups, results: results)
                        .padding(.leading, style.leftMargin)
                        .padding(.trailing, style.rightMargin)
                }
            }
            .padding(.bottom, style.groupTop)
        }
    }

    private func subscriptionSection(sources: [APISource], results: [String: APIBalance]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            style.sectionHeader("API 订阅", count: sources.count, time: sources.filter { store.isAPIUsageEnabled($0.id) }.compactMap { store.apiQueryTime(id: $0.id) }.min())
                .padding(.top, style.groupTop)
                .padding(.bottom, style.groupAccountsGap)

            VStack(alignment: .leading, spacing: style.accountGap) {
                ForEach(sources) { source in
                    let key = QuotaRecordStore.apiKey(source.id)
                    CPAAccountView(account: subscriptionAccount(source: source, result: results[source.id]),
                                   collapseKey: key, style: style, usageEnabled: store.isAPIUsageEnabled(source.id),
                                   isQuerying: store.isQueryingAPI(id: source.id),
                                   refresh: { store.refreshAPI(id: source.id) },
                                   move: { moveSubscription(id: source.id, offset: $0) },
                                   toggleUsage: { store.toggleAPIUsage(source.id) })
                }
            }
        }
    }

    private func subscriptionAccount(source: APISource, result: APIBalance?) -> CPAAccountQuota {
        let buckets = result?.subscriptionWindows ?? []
        let balanceNote = source.kind == .deeprelay ? result?.balance.map { String(format: "$%.2f", $0) } : nil
        return CPAAccountQuota(id: source.id, kind: source.kind.rawValue, email: source.name,
                               plan: result?.plan ?? (source.kind == .opencode ? "Go" : nil),
                               groups: buckets.isEmpty ? [] : [CPAQuotaGroup(name: "", buckets: buckets)],
                               error: result?.error, fetchedAt: store.apiQueryTime(id: source.id),
                               cooldowns: result?.cooldowns ?? [], hoverNote: balanceNote)
    }

    private func moveSubscription(id: String, offset: Int) {
        let sources = store.apiSources
        let indices = sources.indices.filter { sources[$0].kind.isSubscription && store.isAPIVisible(sources[$0].id) }
        guard let from = indices.firstIndex(where: { sources[$0].id == id }),
              indices.indices.contains(from + offset) else { return }
        try? store.moveAPI(id: id, offset: indices[from + offset] - indices[from])
    }

    private func balanceSection(groups: [APIServiceGroup], results: [String: APIBalance]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            style.sectionHeader("API 余额", count: groups.reduce(0) { $0 + $1.sources.count }, time: store.oldestAPIQueryTime)
                .padding(.top, style.groupTop)
                .padding(.bottom, style.groupAccountsGap)

            VStack(alignment: .leading, spacing: style.accountGap) {
                ForEach(groups) { group in
                    APIServiceView(store: store, group: group, results: results, style: style,
                                   move: { store.moveAPIService(group.kind, delta: $0) })
                }
            }
        }
    }

    private var apiGroups: [APIServiceGroup] {
        store.apiServiceKinds.compactMap { kind in
            let sources = store.visibleAPIs.filter { $0.kind == kind }
            return sources.isEmpty ? nil : APIServiceGroup(kind: kind, sources: sources)
        }
    }
}

private struct APIServiceGroup: Identifiable {
    let kind: APIKind
    let sources: [APISource]

    var id: String { kind.rawValue }
    /// The page shows the short service name; the settings keep the longer
    /// kind title (「OpenAI 赠额」「Claude 赠额」).
    var name: String {
        switch kind {
        case .openAI: return "OpenAI"
        case .claudeGrant: return "Claude"
        default: return kind.title
        }
    }
}

private struct APIServiceView: View {
    @ObservedObject var store: CPAStore
    let group: APIServiceGroup
    let results: [String: APIBalance]
    let style: CPAStyle
    let move: (Int) -> Void
    @AppStorage private var collapsed: Bool
    @State private var hovering = false

    init(store: CPAStore, group: APIServiceGroup, results: [String: APIBalance], style: CPAStyle, move: @escaping (Int) -> Void) {
        self.store = store
        self.group = group
        self.results = results
        self.style = style
        self.move = move
        _collapsed = AppStorage(wrappedValue: false, "collapsedAPIService.\(group.kind.rawValue)")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: style.titleGap) {
            HStack(spacing: style.titleSpacing) {
                Text(group.name).font(style.serviceFont).fixedSize()
                Spacer(minLength: 0)
                HStack(spacing: style.rowAccessoryGap) {
                    Button { collapsed.toggle() } label: {
                        Image(systemName: collapsed ? "chevron.down" : "chevron.up")
                            .font(style.chevronFont)
                            .foregroundStyle(.primary)
                            .frame(width: style.chevronWidth, height: style.chevronHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(collapsed ? "展开" : "收起")
                    manageMenu
                }
                .frame(width: style.rowManagementWidth, height: style.chevronHeight, alignment: .trailing)
                .fixedSize()
                .opacity(hovering ? 1 : 0)
                .allowsHitTesting(hovering)
            }
            if !collapsed {
                ForEach(group.sources) { source in
                    APIBalanceRow(source: source, serviceName: group.name, result: results[source.id], style: style)
                    if source.kind == .exa {
                        APIBalanceRow(source: source, serviceName: group.name, result: results[source.id],
                                      style: style, permanent: true)
                    }
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 6).fill(hovering ? Color.primary.opacity(0.08) : .clear))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .padding(.horizontal, -6)
        .padding(.vertical, -4)
    }

    private var manageMenu: some View {
        Menu {
            Button("上移") { move(-1) }
            Button("下移") { move(1) }
            Divider()
            ForEach(group.sources) { source in
                Toggle(group.sources.count == 1 ? "查询用量" : "查询用量 · \(source.name)",
                       isOn: Binding(get: { store.isAPIUsageEnabled(source.id) },
                                     set: { _ in store.toggleAPIUsage(source.id) }))
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(style.rowMenuFont)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }
}

private struct APIBalanceRow: View {
    let source: APISource
    let serviceName: String
    let result: APIBalance?
    let style: CPAStyle
    var permanent: Bool = false
    @State private var hovering = false

    var body: some View {
        let cost = cpaCost
        let showsCost = hovering && cost != nil
        HStack(spacing: 0) {
            HStack(spacing: style.columnGap) {
                Text(rowName)
                    .font(style.detailFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                amount
                    .font(style.percentageFont)
                    .monospacedDigit()
                    .lineLimit(1)
                    .help(result?.error ?? "")
                    .fixedSize()
            }
            .frame(width: style.amountEdge)
            ZStack(alignment: .leading) {
                Text(expiry)
                    .opacity(showsCost ? 0 : 1)
                    .accessibilityHidden(showsCost)
                if let cost {
                    Text("$\(String(format: "%.2f", cost))")
                        .foregroundStyle(Color(.systemOrange))
                        .opacity(showsCost ? 1 : 0)
                        .accessibilityHidden(!showsCost)
                }
            }
            .font(style.countdownFont)
            .foregroundStyle(.primary)
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, style.columnGap)
        }
        .frame(height: style.rowHeight)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }

    private var rowName: String {
        if permanent { return "" }
        return source.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? serviceName : source.name
    }

    private var cpaCost: Double? {
        result?.error == nil ? result?.cpaCost : nil
    }

    private var expiry: String {
        if permanent { return "" }
        if let date = source.kind.usesEnteredExpiry ? source.expiryEnd : result?.expiresAt { return UsageFormatting.shortResetDelta(to: date) }
        return source.kind == .deepseek && result?.allowance == nil ? "" : "/"
    }

    private var amount: Text {
        if permanent {
            guard result?.error == nil, let permanent = result?.permanentBalance else {
                return Text("—").foregroundColor(.primary)
            }
            return Text("$" + number(permanent)).foregroundColor(.primary)
        }
        guard result?.error == nil, let balance = result?.balance else {
            return Text("—").foregroundColor(.primary)
        }
        let currency = source.kind == .deepseek ? "¥" : "$"
        let value = Text(currency + number(balance))
            .foregroundColor(hovering && cpaCost != nil ? Color(.systemOrange) : .primary)
        if let allowance = result?.allowance {
            let limit = Text(" / $" + number(allowance)).foregroundColor(.primary)
            return Text("\(value)\(limit)")
        }
        return value
    }

    private func number(_ value: Double) -> String {
        value.rounded() == value ? String(format: "%.0f", value) : String(format: "%.2f", value)
    }
}

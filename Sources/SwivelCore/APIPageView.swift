import SwiftUI

struct APIPageView: View {
    @ObservedObject var store: CPAStore
    let style: CPAStyle
    let openSettings: () -> Void

    var body: some View {
        QuotaPageScrollView(style: style) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    Text("API 余额").font(style.groupFont).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                    Text(store.oldestAPIQueryTime.map { QuotaRecordStore.clock($0) } ?? "—")
                        .font(style.groupDetailFont)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.trailing, style.rightInset)
                }
                .padding(.top, style.groupTop)
                // Same gap as a CPA title to its first account.
                .padding(.bottom, style.groupAccountsGap)

                if store.apiSources.isEmpty {
                    VStack(spacing: style.emptySpacing) {
                        Text("还没有配置 API").foregroundStyle(.secondary)
                        Button("打开 API 设置…", action: openSettings)
                    }
                    .font(style.detailFont)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, style.emptyPadding)
                }
                VStack(alignment: .leading, spacing: style.accountGap) {
                    ForEach(apiGroups) { group in
                        APIServiceView(group: group, results: store.apiResults, style: style,
                                       move: { store.moveAPIService(group.kind, delta: $0) })
                    }
                }
            }
            .padding(.leading, style.leftMargin)
            .padding(.trailing, style.rightMargin)
            .padding(.bottom, style.groupTop)
        }
    }

    private var apiGroups: [APIServiceGroup] {
        store.apiServiceKinds.map { kind in
            APIServiceGroup(kind: kind, sources: store.apiSources.filter { $0.kind == kind })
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
    let group: APIServiceGroup
    let results: [String: APIBalance]
    let style: CPAStyle
    let move: (Int) -> Void
    @AppStorage private var collapsed: Bool
    @State private var hovering = false

    init(group: APIServiceGroup, results: [String: APIBalance], style: CPAStyle, move: @escaping (Int) -> Void) {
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
    @State private var hovering = false

    var body: some View {
        let cost = cpaCost
        let showsCost = hovering && cost != nil
        HStack(spacing: 0) {
            HStack(spacing: style.columnGap) {
                Text(source.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? serviceName : source.name)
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

    private var cpaCost: Double? {
        result?.error == nil ? result?.cpaCost : nil
    }

    private var expiry: String {
        if let date = source.kind == .gemini ? source.expiryEnd : result?.expiresAt { return UsageFormatting.shortResetDelta(to: date) }
        return source.kind == .deepseek && result?.allowance == nil ? "" : "/"
    }

    private var amount: Text {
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

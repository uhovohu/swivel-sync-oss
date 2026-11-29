import SwiftUI

/// One account row showing its last successful live quota windows.
/// The row body is display-only; the trailing switch button is the sole
/// click-to-switch affordance. Switching quits and relaunches Claude, so it
/// must be a deliberate target — never a stray click in the usage area.
/// The active row shows a ✓ and no switch button.
struct AccountRowView: View {
    let account: AccountDisplay
    let actions: UIActions
    let style: CPAStyle

    @State private var hovering = false
    /// Swivel Sync: names of collapsed accounts, newline-joined.
    @AppStorage("collapsedAccounts") private var collapsedRaw = ""

    /// Keep the saved expansion choice when the profile's display name changes.
    static func migrateCollapsedName(from oldName: String, to newName: String) {
        CollapsedIDs.migrate(key: "collapsedAccounts", from: oldName, to: newName)
    }

    private var collapsed: Bool {
        CollapsedIDs.contains(collapsedRaw, account.name)
    }

    private func toggleCollapsed() {
        collapsedRaw = CollapsedIDs.toggling(collapsedRaw, account.name)
    }

    var body: some View {
        // Display-only row. Switching quits and relaunches Claude, so it has
        // to be a deliberate target (`switchButton`), never a click anywhere
        // in the usage area — a stray click must not blow away a session.
        // Hover still scopes the row (locates its switch and "…" controls).
        rowContent
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(rowBackground)
            )
            .onHover { hovering = $0 }
    }

    private var rowBackground: Color {
        if hovering && !account.isActive {
            return Color.primary.opacity(0.08)
        }
        return .clear
    }

    private var rowContent: some View {
        // Outer HStack so the ✓/⇄ marker centers vertically across the whole
        // row: live mode stacks the name and available usage windows, and
        // the marker should sit at the row's middle, not pinned to the top
        // name line. The text lines stack on the left; the marker is a
        // centered trailing column (HStack defaults to .center alignment).
        // The switch button sits on the name's line, so folding or
        // unfolding the usage lines below never moves the name or the button.
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                primaryLine
                if collapsed {
                    EmptyView()
                } else if let live = account.liveUsage {
                    // Independent windows, each with its own reset.
                    windowLine("5h", live.fiveHour)
                    windowLine("7d", live.sevenDay)
                    if let fable = live.sevenDayFable {
                        windowLine("Fable", fable)
                    }
                } else if !account.usageOff, let error = account.usageError {
                    Text("这次没查到").font(style.detailFont).foregroundStyle(.secondary)
                        .padding(.leading, 17)   // align under name, past swatch
                        .help(error)
                }
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 6)
    }

    /// One window's line in live mode — label, mini gauge, %, and its own
    /// reset. Fixed-width columns so 5h and 7d line up under each other and
    /// across rows. Mirrors how claude.ai's own usage panel lists windows.
    @ViewBuilder
    private func windowLine(_ label: String, _ w: LiveUsage.Window?) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: true, vertical: false)
                .frame(width: 16, alignment: label == "Fable" ? .trailing : .leading)
            miniGauge(w?.utilization)
            Text(w.map { "\(Int(($0.utilization * 100).rounded()))%" } ?? "—")
                .foregroundStyle(w.map { UsageFormatting.usageColor($0.utilization) } ?? Color(.tertiaryLabelColor))
                .monospacedDigit()
                .frame(width: 34, alignment: .trailing)
            // Just the countdown, no "resets" label: trailing a % in a usage
            // row, the time already reads as "until reset", and dropping the
            // word keeps it on one line. lineLimit guards against any wrap
            // in edge cases.
            Text(w?.resetsAt.map { UsageFormatting.shortResetDelta(to: $0) } ?? "")
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .font(.system(size: 11, weight: .bold))   // Swivel Sync: same weight as the CPA page
        .padding(.leading, 17)   // align under name, past swatch
    }

    /// Right side of the name line in live mode: an "overage" chip when
    /// active.
    @ViewBuilder
    private func liveTrailingCluster(_ live: LiveUsage) -> some View {
        HStack(spacing: 6) {
            if live.overageActive {
                Text("超额")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Color(.systemOrange))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color(.systemOrange).opacity(0.18)))
            }
        }
    }

    private func miniGauge(_ util: Double?) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color(.quaternaryLabelColor))
                if let u = util, u > 0 {
                    Capsule()
                        .fill(UsageFormatting.usageColor(u))
                        .frame(width: max(geo.size.width * u, 3))
                }
            }
        }
        .frame(width: 64, height: 5)
    }

    private var primaryLine: some View {
        HStack(spacing: 8) {
            swatch

            Text(account.name)
                .font(.system(size: 12, weight: account.isActive ? .bold : .regular))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 8)

            if collapsed {
                EmptyView()
            } else if let live = account.liveUsage {
                liveTrailingCluster(live)
            } else {
                Text("无数据")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }

            // Takes no width at rest, so the name shows in full; on hover
            // the controls take their room and the name shortens.
            trailingAccessory
                .frame(width: hovering ? nil : 0, alignment: .trailing)
                .clipped()

            statusActionSlot
        }
    }

    /// Trailing status/action marker: ✓ for the active account, the switch
    /// button for every other row. Both occupy the same fixed-width slot,
    /// vertically centered across the row by `rowContent`'s outer HStack, so
    /// the marker forms a clean aligned column down the list no matter how
    /// many usage lines a row carries.
    private var statusActionSlot: some View {
        rowStatusActionSlot(
            isActive: account.isActive,
            activeHelp: "\(account.name) — 当前账号",
            inactiveHelp: "切换到 \(account.name)",
            switchAction: { actions.switchTo(account.name) }
        )
    }

    private var swatch: some View {
        rowColorSwatch(account.colorHex)
    }

    /// Far-right slot for the "…" management menu, revealed on hover.
    /// Reserves a fixed width even at rest so showing the menu doesn't shift
    /// the row's other columns.
    @ViewBuilder
    private var trailingAccessory: some View {
        // Swivel Sync: always laid out, only faded in on hover, so showing
        // the buttons never changes the row's size and the text stays put.
        HStack(spacing: 4) {
            // Live mode: this account's query time and its own refresh
            // button (refresh only — never a switch or a collapse). Both
            // slots are always laid out; an account never queried, or one
            // with queries turned off, just leaves its slot empty.
            if !account.usageOff || account.liveUsage != nil {
                Text(account.liveUsage.map { QuotaRecordStore.clock($0.fetchedAt) } ?? "")
                    .font(style.groupDetailFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(width: style.rowTimeWidth, alignment: .trailing)
                    .help(account.usageError.map { "上次查询失败：\($0)" } ?? "")
                if !account.usageOff {
                    RefreshButton(style: style, busy: account.isQuerying,
                                  rowIcon: (.system(size: 10, weight: .semibold), 16, 14)) {
                        actions.refreshUsage(account.name)
                    }
                } else {
                    Color.clear.frame(width: 16, height: 14)
                }
            }
            // The original pair, in its original 40-point slot.
            HStack(spacing: 4) {
                Button(action: toggleCollapsed) {
                    Image(systemName: collapsed ? "chevron.down" : "chevron.up")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 16, height: 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(collapsed ? "展开" : "收起")
                manageMenu
            }
            .frame(width: 40, height: 14, alignment: .trailing)
        }
        .frame(height: 14)
        .fixedSize()
        .opacity(hovering ? 1 : 0)
        .allowsHitTesting(hovering)
    }

    private var manageMenu: some View {
        Menu {
            Button("重命名…") { actions.rename(account.name) }
            Button("上移") { actions.move(account.name, -1) }
            Button("下移") { actions.move(account.name, 1) }
            Button { actions.toggleUsage(account.name) } label: {
                labelWithCheck("查询用量", checked: !account.usageOff)
            }

            rowColorMenu(currentHex: account.colorHex) { hex in
                actions.setColor(account.name, hex)
            }

            Divider()

            // The account in use can't be deleted: the item grays out and
            // says what to do instead.
            if account.isActive {
                Button("删除（先切到别的账号）") {}.disabled(true)
            } else {
                Button("删除…", role: .destructive) { actions.delete(account.name) }
            }
        } label: {
            // A borderless Menu tints its label with the full label color;
            // the collapse chevron next to it uses .primary to match.
            Image(systemName: "ellipsis")
                .font(.system(size: 11, weight: .semibold))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

}

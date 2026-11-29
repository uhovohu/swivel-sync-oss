import SwiftUI

/// One gateway on the Claude page, shaped like `AccountRowView`: name line
/// with ✓ or switch button, then one line per model with its 1d / 7d tokens.
struct GatewayRowView: View {
    let gateway: Gateway
    let isActive: Bool
    let usage: [GatewayModelUsage]
    let actions: UIActions

    @State private var hovering = false
    /// Collapsed gateway ids, newline-joined.
    @AppStorage("collapsedGateways") private var collapsedRaw = ""

    private var collapsed: Bool {
        CollapsedIDs.contains(collapsedRaw, gateway.id)
    }

    private func toggleCollapsed() {
        collapsedRaw = CollapsedIDs.toggling(collapsedRaw, gateway.id)
    }

    var body: some View {
        // The switch button sits on the name's line, so folding or
        // unfolding the usage lines below never moves the name or the button.
        VStack(alignment: .leading, spacing: 2) {
            primaryLine
            if !collapsed {
                if usage.isEmpty {
                    Text("No usage in 7d")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.tertiary)
                        .padding(.leading, 17)
                }
                ForEach(usage, id: \.model) { modelLine($0) }
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(hovering && !isActive ? Color.primary.opacity(0.08) : .clear)
        )
        .onHover { hovering = $0 }
    }

    private func modelLine(_ usage: GatewayModelUsage) -> some View {
        HStack(spacing: 6) {
            Text(GatewayUsageScanner.modelName(usage.model))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: 64, alignment: .leading)
                .help(usage.model)
            Text("1d").foregroundStyle(.tertiary)
            Text(GatewayUsageScanner.tokenCount(usage.day))
                .frame(width: 40, alignment: .trailing)
            Text("7d").foregroundStyle(.tertiary)
                .padding(.leading, 6)
            Text(GatewayUsageScanner.tokenCount(usage.week))
                .frame(width: 40, alignment: .trailing)
            Spacer(minLength: 0)
        }
        .font(.system(size: 11, weight: .bold))
        .monospacedDigit()
        .padding(.leading, 17)   // align under name, past swatch
    }

    private var primaryLine: some View {
        HStack(spacing: 8) {
            swatch
            Text(gateway.name)
                .font(.system(size: 12, weight: isActive ? .bold : .regular))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            // Takes no width at rest, so the name shows in full.
            trailingAccessory
                .frame(width: hovering ? nil : 0, alignment: .trailing)
                .clipped()
            statusActionSlot
        }
    }

    private var statusActionSlot: some View {
        rowStatusActionSlot(
            isActive: isActive,
            activeHelp: "\(gateway.name) — 当前在用",
            inactiveHelp: "切换到 \(gateway.name)",
            switchAction: { actions.switchToGateway(gateway.id) }
        )
    }

    private var swatch: some View {
        rowColorSwatch(gateway.colorHex)
    }

    private var trailingAccessory: some View {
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
        .fixedSize()
        .opacity(hovering ? 1 : 0)
        .allowsHitTesting(hovering)
    }

    private var manageMenu: some View {
        Menu {
            Button("重命名…") { actions.renameGateway(gateway.id) }
            Button("上移") { actions.moveGateway(gateway.id, -1) }
            Button("下移") { actions.moveGateway(gateway.id, 1) }
            rowColorMenu(currentHex: gateway.colorHex) { hex in
                actions.setGatewayColor(gateway.id, hex)
            }
            Divider()
            if isActive {
                Button("删除（先切到别处）") {}.disabled(true)
            } else {
                Button("删除…", role: .destructive) { actions.deleteGateway(gateway.id) }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 11, weight: .semibold))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }
}

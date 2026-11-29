import SwiftUI
import AppKit

/// All CPA dimensions use the approved 340-point design as their baseline.
struct CPAStyle {
    let width: CGFloat
    var s: CGFloat { width / 340 }
    func pt(_ value: CGFloat) -> CGFloat { value * s }
    /// Vertical spacing is tightened as a whole by this factor (user: 整体间距同比例缩小).
    static let spacingScale: CGFloat = 0.8
    func vgap(_ value: CGFloat) -> CGFloat { pt(value) * Self.spacingScale }
    func font(_ size: CGFloat, _ weight: Font.Weight) -> Font {
        .system(size: pt(size), weight: weight)
    }

    var controlGap: CGFloat { pt(8) }
    var refreshWidth: CGFloat { pt(24) }
    var refreshHeight: CGFloat { pt(20) }
    var headerTop: CGFloat { pt(19) }
    var headerBottom: CGFloat { pt(4) }
    var refreshFont: Font { font(13, .medium) }
    /// Same outer margins as the Claude page (unscaled), so switching pages doesn't shift anything.
    var leftMargin: CGFloat { 19 }
    var rightMargin: CGFloat { 14 }
    var groupTop: CGFloat { vgap(16) }
    var groupAccountsGap: CGFloat { vgap(16) }
    var accountGap: CGFloat { vgap(22) }
    var titleGap: CGFloat { vgap(4) }
    var subgroupTop: CGFloat { vgap(8) }
    var rowHeight: CGFloat { vgap(19) }   // row pitch ≈ the Claude page's 5h/7d lines
    var labelWidth: CGFloat { pt(30) }
    /// One gap between every column: label, bar, percent, countdown.
    var columnGap: CGFloat { pt(12) }
    var labelBarGap: CGFloat { columnGap }
    var barHeight: CGFloat { 5 }   // same as the Claude page's gauges
    /// Fixed bar length (≈115 pt at the 280-pt popover); spare width stays at the right.
    var barWidth: CGFloat { pt(140) }
    /// Exactly as wide as "100%" in the percentage font, so the bar's gap
    /// to the widest number equals every other gap.
    var percentWidth: CGFloat {
        let font = NSFont.monospacedDigitSystemFont(ofSize: pt(12), weight: .bold)
        return ceil(("100%" as NSString).size(withAttributes: [.font: font]).width)
    }
    /// From the row's left edge to the percentages' right edge; the API
    /// amounts end on the same line.
    var amountEdge: CGFloat { labelWidth + columnGap + barWidth + columnGap + percentWidth }
    var rightInset: CGFloat { pt(5) }
    var titleSpacing: CGFloat { pt(5) }
    var chevronWidth: CGFloat { pt(16) }
    var chevronHeight: CGFloat { pt(14) }
    var rowAccessoryGap: CGFloat { pt(4) }
    var rowManagementWidth: CGFloat { pt(40) }
    /// An account row's query time ("HH:mm", in the group-detail font): a
    /// fixed slot, so the row lays out the same with or without a time.
    var rowTimeWidth: CGFloat {
        let font = NSFont.systemFont(ofSize: pt(12), weight: .regular)
        return ceil(("00:00" as NSString).size(withAttributes: [.font: font]).width)
    }
    var emptySpacing: CGFloat { pt(12) }
    var emptyPadding: CGFloat { pt(24) }
    var screenReserve: CGFloat { pt(180) }

    var groupFont: Font { font(13, .bold) }
    var groupDetailFont: Font { font(12, .regular) }
    var serviceFont: Font { font(15, .medium) }
    var detailFont: Font { font(12, .regular) }
    var subgroupFont: Font { font(11, .bold) }
    var labelFont: Font { font(12, .bold) }
    var fableFont: Font { font(11, .bold) }
    var percentageFont: Font { font(12, .bold) }
    var countdownFont: Font { font(12, .bold) }
    var footerFont: Font { font(13, .bold) }
    var chevronFont: Font { font(10, .semibold) }
    var rowMenuFont: Font { font(11, .semibold) }
}

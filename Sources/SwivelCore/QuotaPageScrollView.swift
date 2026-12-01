import AppKit
import SwiftUI

struct QuotaPageScrollView<Content: View>: View {
    let style: CPAStyle
    @ViewBuilder let content: Content

    private var maximumHeight: CGFloat {
        // Leave room for the menu bar, picker, optional status banner and footer.
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        return max(style.pt(100), (screen?.visibleFrame.height ?? style.pt(700)) - style.screenReserve)
    }

    var body: some View {
        // Avoid the one-frame shift of a resizing scroll view when the content already fits.
        CappedHeight(maximum: maximumHeight) {
            ViewThatFits(in: .vertical) {
                content
                ScrollView(.vertical) { content }
                    .scrollIndicators(.never)
            }
        }
    }
}

/// Offers its child the maximum height and takes the height the child picks.
private struct CappedHeight: Layout {
    let maximum: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews[0].sizeThatFits(ProposedViewSize(width: proposal.width, height: maximum))
        return CGSize(width: size.width, height: min(size.height, maximum))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

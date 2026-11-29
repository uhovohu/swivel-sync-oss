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
        // Content that fits is laid out plainly, like the Claude page: an
        // NSScrollView in a resizing popover nudges its content for a frame.
        // Only content taller than the screen allows gets a scroll view.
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
        subviews[0].place(at: bounds.origin, anchor: .topLeading,
                          proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

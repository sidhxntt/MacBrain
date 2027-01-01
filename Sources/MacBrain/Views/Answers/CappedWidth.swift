import SwiftUI

/// Text as wide as it needs, but no wider than `maximum`, and as tall as it
/// is at that width. With `frame(maxWidth:)` a parent that asks for the
/// ideal size, as a scroll view does, gets the height of a single line, and
/// text that wraps is cut off. The width does not follow the proposal: a
/// grid that squeezes a column measures its rows before it does.
struct CappedWidth: Layout {
    let maximum: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let text = subviews.first else { return .zero }
        let width = min(text.sizeThatFits(.unspecified).width, maximum)
        return text.sizeThatFits(ProposedViewSize(width: width, height: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

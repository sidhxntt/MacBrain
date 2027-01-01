import SwiftUI

/// A small line in spaced capitals, as in the corners of the website's slides.
struct BrandLabel: View {
    let text: String
    var size: CGFloat = 11

    var body: some View {
        Text(text)
            .font(Brand.label(size))
            .tracking(0.9)
            .textCase(.uppercase)
            .lineLimit(1)
    }
}

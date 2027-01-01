import AppKit
import SwiftUI

/// A compact title that continuously reveals long names while its chat row is hovered.
struct DesktopScrollingChatTitle: View {
    let title: String
    let isHovering: Bool

    @State private var marqueeOffset: CGFloat = 0

    private let interTitleGap: CGFloat = 34

    @State private var availableWidth: CGFloat = 0

    private var shouldMarquee: Bool {
        isHovering && titleWidth > availableWidth
    }

    private var titleWidth: CGFloat {
        (title as NSString).size(
            withAttributes: [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize)]
        ).width
    }

    private var cycleDistance: CGFloat {
        titleWidth + interTitleGap
    }

    private var cycleDuration: Double {
        max(5.5, Double(cycleDistance / 24))
    }

    var body: some View {
        // At rest a title that is too long ends in an ellipsis.
        Text(title)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .opacity(shouldMarquee ? 0 : 1)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
            .overlay(alignment: .leading) {
                if shouldMarquee {
                    HStack(spacing: interTitleGap) {
                        titleText
                        titleText
                    }
                    .offset(x: marqueeOffset)
                    .onAppear(perform: startMarquee)
                }
            }
            .clipped()
        .allowsHitTesting(false)
        .accessibilityLabel(title)
    }

    private var titleText: some View {
        Text(title)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
    }

    private func startMarquee() {
        marqueeOffset = 0
        withAnimation(.linear(duration: cycleDuration).repeatForever(autoreverses: false)) {
            marqueeOffset = -cycleDistance
        }
    }
}

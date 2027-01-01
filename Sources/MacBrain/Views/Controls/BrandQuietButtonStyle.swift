import SwiftUI

/// Every button that is not the main one: a dark capsule with a hairline and
/// light capitals, red when it deletes something.
struct BrandQuietButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration)
    }

    private struct Face: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovering = false

        var body: some View {
            configuration.label
                .font(Brand.label(11))
                .tracking(0.6)
                .textCase(.uppercase)
                .lineLimit(1)
                .foregroundStyle(configuration.role == .destructive ? Brand.redText : Brand.paper)
                .padding(.horizontal, 12)
                .frame(minHeight: 26)
                .background(Brand.paper.opacity(fillOpacity), in: Capsule())
                .overlay { Capsule().strokeBorder(Brand.paper.opacity(0.18), lineWidth: 1) }
                .opacity(isEnabled ? 1 : 0.4)
                .contentShape(Capsule())
                .onHover { isHovering = $0 }
        }

        private var fillOpacity: Double {
            guard isEnabled else { return 0.06 }
            if configuration.isPressed { return 0.24 }
            return isHovering ? 0.15 : 0.06
        }
    }
}

extension ButtonStyle where Self == BrandQuietButtonStyle {
    static var brandQuiet: BrandQuietButtonStyle { BrandQuietButtonStyle() }
}

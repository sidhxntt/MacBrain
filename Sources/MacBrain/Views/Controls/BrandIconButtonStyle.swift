import SwiftUI

/// A button that is only a symbol: bare until it is pointed at.
struct BrandIconButtonStyle: ButtonStyle {
    static let size: CGFloat = 28

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration)
    }

    private struct Face: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovering = false

        var body: some View {
            configuration.label
                .labelStyle(.iconOnly)
                .foregroundStyle(Brand.paper.opacity(isHovering && isEnabled ? 1 : 0.7))
                .frame(width: BrandIconButtonStyle.size, height: BrandIconButtonStyle.size)
                .background(Brand.paper.opacity(fillOpacity), in: Circle())
                .opacity(isEnabled ? 1 : 0.4)
                .contentShape(Circle())
                .onHover { isHovering = $0 }
        }

        private var fillOpacity: Double {
            guard isEnabled else { return 0 }
            if configuration.isPressed { return 0.22 }
            return isHovering ? 0.12 : 0
        }
    }
}

extension ButtonStyle where Self == BrandIconButtonStyle {
    static var brandIcon: BrandIconButtonStyle { BrandIconButtonStyle() }
}

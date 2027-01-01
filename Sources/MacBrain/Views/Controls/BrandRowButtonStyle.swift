import SwiftUI

/// A line in an opened list, yellow while it is pointed at.
struct BrandRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration)
    }

    private struct Face: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovering = false

        private var isLit: Bool { isHovering && isEnabled }

        var body: some View {
            configuration.label
                .font(.callout)
                .lineLimit(1)
                .foregroundStyle(foreground)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(isLit ? Brand.saffron : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
                .contentShape(Rectangle())
                .onHover { isHovering = $0 }
        }

        private var foreground: Color {
            if isLit { return Brand.ink }
            return configuration.role == .destructive ? Brand.redText : Brand.paper
        }
    }
}

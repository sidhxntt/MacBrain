import SwiftUI

/// The main button of a screen: a yellow capsule with dark capitals, red when
/// it deletes something.
struct BrandButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration)
    }

    private struct Face: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(Brand.label(12))
                .tracking(0.7)
                .textCase(.uppercase)
                .lineLimit(1)
                .foregroundStyle(configuration.role == .destructive ? Brand.paper : Brand.ink)
                .padding(.horizontal, 16)
                .frame(minHeight: 28)
                .background(configuration.role == .destructive ? Brand.red : Brand.saffron, in: Capsule())
                .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
                .contentShape(Capsule())
        }
    }
}

extension ButtonStyle where Self == BrandButtonStyle {
    static var brand: BrandButtonStyle { BrandButtonStyle() }
}

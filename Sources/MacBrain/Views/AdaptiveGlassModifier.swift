import SwiftUI

extension View {
    /// A flat surface on the black window: a dark field with a hairline, or
    /// yellow for the main action.
    func adaptiveGlass<S: Shape>(
        role: AdaptiveGlassRole,
        in shape: S
    ) -> some View {
        modifier(AdaptiveGlassModifier(role: role, shape: shape))
    }
}

private struct AdaptiveGlassModifier<S: Shape>: ViewModifier {
    let role: AdaptiveGlassRole
    let shape: S

    func body(content: Content) -> some View {
        content
            .background {
                // Behind the content: the action's tint is opaque.
                shape.fill(Brand.raised)
                    .overlay { shape.fill(tint.opacity(role.fallbackTintOpacity)) }
            }
            .overlay {
                shape.stroke(Brand.paper.opacity(role.outlineOpacity), lineWidth: 1)
            }
            .shadow(
                color: .black.opacity(0.16),
                radius: role.shadowRadius,
                y: 3
            )
    }

    private var tint: Color {
        switch role {
        case .userMessage, .prominentAction: Brand.saffron
        case .composer, .assistantMessage: Brand.paper
        }
    }
}

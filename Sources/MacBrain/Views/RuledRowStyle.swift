import SwiftUI

/// A question as a ruled row, as in the website's list of sources.
struct RuledRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Row(configuration: configuration)
    }

    private struct Row: View {
        let configuration: Configuration
        @State private var isHovering = false

        var body: some View {
            HStack(spacing: 8) {
                configuration.label
                    .font(.callout.weight(.medium))
                Spacer(minLength: 0)
                Image(systemName: "arrow.right")
                    .font(.caption.weight(.bold))
                    .opacity(isHovering ? 1 : 0.45)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 8)
            .background(.foreground.opacity(configuration.isPressed ? 0.16 : isHovering ? 0.08 : 0))
            .overlay(alignment: .top) {
                Rectangle().fill(.foreground.opacity(0.3)).frame(height: 1)
            }
            .contentShape(Rectangle())
            .onHover { isHovering = $0 }
        }
    }
}

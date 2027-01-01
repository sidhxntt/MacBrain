import SwiftUI

struct AnswerChipStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Chip(configuration: configuration)
    }

    private struct Chip: View {
        let configuration: Configuration
        @State private var isHovering = false

        var body: some View {
            configuration.label
                .font(.caption)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    .quaternary.opacity(configuration.isPressed ? 1 : isHovering ? 0.8 : 0.5), in: Capsule()
                )
                .contentShape(Capsule())
                .onHover { isHovering = $0 }
        }
    }
}

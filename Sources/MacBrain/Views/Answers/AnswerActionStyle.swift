import SwiftUI

struct AnswerActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Action(configuration: configuration)
    }

    private struct Action: View {
        let configuration: Configuration
        @State private var isHovering = false

        var body: some View {
            configuration.label
                .font(.callout)
                .foregroundStyle(isHovering ? .primary : .secondary)
                .frame(width: 24, height: 20)
                .background(
                    .quaternary.opacity(configuration.isPressed ? 0.9 : isHovering ? 0.6 : 0),
                    in: RoundedRectangle(cornerRadius: 6)
                )
                .contentShape(Rectangle())
                .onHover { isHovering = $0 }
        }
    }
}

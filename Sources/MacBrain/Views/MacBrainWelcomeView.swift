import SwiftUI

struct MacBrainWelcomeView: View {
    static let suggestions = [
        "What’s on my calendar this week?",
        "What reminders are due this week?",
        "How many emails did I get today?",
        "Which notes did I edit this week?",
    ]

    let greeting: String
    let onAsk: (String) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPresented = false

    var body: some View {
        VStack(spacing: 16) {
            VStack(spacing: 8) {
                BundleSVGImage(resourceName: "center")
                    .frame(width: 48, height: 48)

                Text(greeting)
                    .font(.title3.weight(.semibold))

                Text("Ask about anything MacBrain remembers from your work.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .accessibilityElement(children: .combine)

            VStack(spacing: 8) {
                ForEach(Self.suggestions, id: \.self) { question in
                    Button(question) { onAsk(question) }
                        .buttonStyle(SuggestionStyle())
                        .accessibilityHint("Asks this question")
                }
            }
            .frame(maxWidth: 320)
        }
        .padding(16)
        .opacity(isPresented ? 1 : 0)
        .scaleEffect(reduceMotion || isPresented ? 1 : 0.97)
        .offset(y: reduceMotion || isPresented ? 0 : 12)
        .onAppear(perform: present)
    }

    private func present() {
        guard !isPresented else { return }

        if reduceMotion {
            isPresented = true
        } else {
            withAnimation(.easeOut(duration: 0.56)) {
                isPresented = true
            }
        }
    }
}

private struct SuggestionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Suggestion(configuration: configuration)
    }

    private struct Suggestion: View {
        let configuration: Configuration
        @State private var isHovering = false

        var body: some View {
            configuration.label
                .font(.callout)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    .quaternary.opacity(configuration.isPressed ? 1 : isHovering ? 0.8 : 0.5),
                    in: RoundedRectangle(cornerRadius: 8)
                )
                .contentShape(Rectangle())
                .onHover { isHovering = $0 }
        }
    }
}

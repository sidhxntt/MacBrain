import SwiftUI

/// An empty chat: one yellow slide with the name, the invitation and a few
/// questions to start with.
struct MacBrainWelcomeView: View {
    let greeting: String
    /// About the connected sources; none while there are none.
    let questions: [String]
    let onAsk: (String) -> Void
    /// Set while nothing is connected.
    let onConnectSources: (() -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPresented = false

    var body: some View {
        // Takes the room there is. Asked for its own height, the slide would be
        // 600 points high and push the window's other parts out of view.
        GeometryReader { geometry in
            // A low window leaves the painted name out rather than cutting it off.
            ViewThatFits(in: .vertical) {
                slide(showsSignature: true)
                slide(showsSignature: false)
            }
            .frame(maxWidth: 760, maxHeight: 600)
            .padding(16)
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .opacity(isPresented ? 1 : 0)
        .scaleEffect(reduceMotion || isPresented ? 1 : 0.97)
        .offset(y: reduceMotion || isPresented ? 0 : 12)
        .onAppear(perform: present)
    }

    private func slide(showsSignature: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                BrandLabel(text: greeting)
                Spacer(minLength: 0)
                BrandLabel(text: "On your Mac")
            }

            Spacer(minLength: 12)

            VStack(spacing: 8) {
                if showsSignature {
                    BrandSignature()
                        .frame(height: 60)
                        .padding(.bottom, 6)
                }
                (Text("Ask it ").font(Brand.title(showsSignature ? 54 : 40))
                    + Text("anything.").font(Brand.titleItalic(showsSignature ? 54 : 40)))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Text(onConnectSources == nil
                    ? "Answers come from the sources you connect, worked out on this Mac."
                    : "MacBrain answers from your own notes, mail and files. Connect the first one.")
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)

            Spacer(minLength: 12)

            if let onConnectSources {
                Button("Connect your sources", action: onConnectSources)
                    .buttonStyle(OnboardingButtonStyle(tone: .yellow))
                    .padding(.bottom, 24)
            } else {
                VStack(spacing: 0) {
                    ForEach(questions, id: \.self) { question in
                        Button(question) { onAsk(question) }
                            .buttonStyle(RuledRowStyle())
                            .accessibilityHint("Asks this question")
                    }
                }
                .frame(maxWidth: 440)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(Brand.ink)
        .background(Brand.saffron, in: RoundedRectangle(cornerRadius: 6))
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

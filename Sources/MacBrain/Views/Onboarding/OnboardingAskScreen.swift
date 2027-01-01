import SwiftUI

struct OnboardingAskScreen: View {
    let questions: [String]
    let inferenceStore: InferenceStore
    let sourceLibrary: SourceLibraryStore
    @ObservedObject var readiness: ReadinessStore
    /// With the question clicked, or `nil` for the button.
    let onFinish: (String?) -> Void

    private var line: String {
        if !readiness.canAnswer {
            return "You can ask when the brain is ready. Have a look around meanwhile."
        }
        return questions.isEmpty ? "About your notes, mail, files and more." : "Click one to try it, or start with your own."
    }

    var body: some View {
        OnboardingSlide(
            tone: .night, step: "Step 3 of 3",
            title: Text("Ask ").font(Brand.title(60)) + Text("anything.").font(Brand.titleItalic(60)),
            line: line
        ) {
            VStack(spacing: 0) {
                ForEach(questions, id: \.self) { question in
                    Button(question) { onFinish(question) }
                        .buttonStyle(RuledRowStyle())
                        .accessibilityHint("Asks this question")
                }
            }
            .frame(maxWidth: 440)
            .disabled(!readiness.canAnswer)
            .opacity(readiness.canAnswer ? 1 : 0.5)
        } actions: {
            Button(readiness.canAnswer ? "Start asking" : "Open MacBrain") { onFinish(nil) }
                .buttonStyle(OnboardingButtonStyle(tone: .night))
                .keyboardShortcut(.defaultAction)
            BackgroundActivityList(
                inferenceStore: inferenceStore, sourceLibrary: sourceLibrary, isWaitingForIndex: !readiness.canAnswer
            )
                .tint(OnboardingTone.night.text)
        }
    }
}

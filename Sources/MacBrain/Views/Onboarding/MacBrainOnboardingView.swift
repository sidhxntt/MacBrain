import SwiftUI

/// Setup, one full-window screen at a time.
struct MacBrainOnboardingView: View {
    @ObservedObject var store: OnboardingStore
    @ObservedObject var sourceLibrary: SourceLibraryStore
    @ObservedObject var inferenceStore: InferenceStore
    let readiness: ReadinessStore
    /// The question to ask at once, if one was clicked.
    let onFinish: (String?) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            screen
                .id(store.step)
                .transition(reduceMotion ? .opacity : .push(from: .trailing))
        }
        .animation(.easeInOut(duration: 0.35), value: store.step)
        .ignoresSafeArea()
        .toolbarBackground(.hidden, for: .windowToolbar)
        .navigationTitle("")
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Set up MacBrain")
    }

    @ViewBuilder
    private var screen: some View {
        switch store.step {
        case .introduction:
            OnboardingWelcomeScreen(onContinue: store.advance)
        case .localAI:
            OnboardingBrainScreen(store: inferenceStore, onContinue: store.advance)
        case .sources:
            OnboardingSourcesScreen(
                store: sourceLibrary, inferenceStore: inferenceStore, onContinue: store.advance
            )
        case .ready:
            OnboardingAskScreen(
                questions: summary.exampleQuestions, inferenceStore: inferenceStore, sourceLibrary: sourceLibrary,
                readiness: readiness, onFinish: finish
            )
        }
    }

    private var summary: OnboardingReadySummary {
        OnboardingPresentation.readySummary(
            records: sourceLibrary.records, healthBySourceID: sourceLibrary.indexHealthBySourceID
        )
    }

    private func finish(asking question: String?) {
        // What went wrong was shown on its tile.
        sourceLibrary.alertMessage = nil
        store.complete(mode: inferenceStore.isReadyForLocalChat && summary.hasSearchableSource ? .configured : .limited)
        onFinish(question)
    }
}

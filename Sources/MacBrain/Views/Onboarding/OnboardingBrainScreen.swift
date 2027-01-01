import SwiftUI

/// Gets the two local models. The download goes on behind the next screens.
struct OnboardingBrainScreen: View {
    @ObservedObject var store: InferenceStore
    let onContinue: () -> Void

    var body: some View {
        OnboardingSlide(
            tone: .red, step: "Step 1 of 3",
            title: Text("Set up the ").font(Brand.title(60)) + Text("brain.").font(Brand.titleItalic(60)),
            line: store.setupProgress == nil
                ? store.setupLine
                : "Press Continue, it goes on in the background. Your Mac stays awake; just keep the lid open."
        ) {
            BrainSetupProgress(store: store)
                .frame(height: 64, alignment: .top)
        } actions: {
            if store.isBrainReady || store.setupProgress != nil {
                Button("Continue", action: onContinue)
                    .buttonStyle(OnboardingButtonStyle(tone: .red))
                    .keyboardShortcut(.defaultAction)
            } else {
                BrainSetupButton(store: store)
                    .keyboardShortcut(.defaultAction)
                OnboardingSkipButton(action: onContinue)
            }
        }
        .task { await store.watchForBrain() }
    }
}

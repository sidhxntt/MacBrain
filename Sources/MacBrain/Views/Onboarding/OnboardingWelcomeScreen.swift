import SwiftUI

struct OnboardingWelcomeScreen: View {
    let onContinue: () -> Void

    var body: some View {
        VStack(spacing: 28) {
            Spacer()
            BrandSignature()
                .frame(height: 96)
            Text("Give your Mac a ").font(Brand.title(60)) + Text("brain.").font(Brand.titleItalic(60))
            Button("Get started", action: onContinue)
                .buttonStyle(OnboardingButtonStyle(tone: .yellow))
                .keyboardShortcut(.defaultAction)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(OnboardingTone.yellow.text)
        .background(OnboardingTone.yellow.background)
    }
}

import SwiftUI

/// The colours of one setup screen, from the website's slides.
struct OnboardingTone {
    let background: Color
    let text: Color
    /// The main button's fill; its text has the background's colour.
    let button: Color

    static let yellow = OnboardingTone(background: Brand.saffron, text: Brand.ink, button: Brand.ink)
    static let red = OnboardingTone(background: Brand.red, text: Brand.paper, button: Brand.paper)
    static let white = OnboardingTone(background: Brand.paper, text: Brand.ink, button: Brand.ink)
    static let night = OnboardingTone(background: Brand.night, text: Brand.paper, button: Brand.paper)
}

/// One setup screen: a heading, a line, what belongs to it and one main button.
struct OnboardingSlide<Content: View, Actions: View>: View {
    let tone: OnboardingTone
    let step: String
    let title: Text
    let line: String
    @ViewBuilder let content: Content
    @ViewBuilder let actions: Actions

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                BrandLabel(text: step)
                Spacer()
                BrandLabel(text: "On your Mac")
            }

            Spacer(minLength: 16)

            VStack(spacing: 8) {
                title
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                Text(line)
                    .font(.title3)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 480)
            }

            content
                .padding(.top, 28)

            Spacer(minLength: 16)

            VStack(spacing: 12) { actions }
                .frame(height: 100, alignment: .top)
        }
        .padding(.horizontal, 32)
        // Clear of the window's buttons.
        .padding(.top, 48)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(tone.text)
        .background(tone.background)
        .environment(\.colorScheme, .light)
    }
}

struct OnboardingButtonStyle: ButtonStyle {
    let tone: OnboardingTone

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Brand.label(14))
            .tracking(0.9)
            .textCase(.uppercase)
            .lineLimit(1)
            .foregroundStyle(tone.background)
            .padding(.horizontal, 28)
            .frame(height: 40)
            .background(tone.button, in: Capsule())
            .opacity(configuration.isPressed ? 0.8 : 1)
            .contentShape(Capsule())
    }
}

/// The quiet way past a screen.
struct OnboardingSkipButton: View {
    let action: () -> Void

    var body: some View {
        Button("Skip for now", action: action)
            .buttonStyle(.plain)
            .font(.callout)
            .opacity(0.75)
    }
}

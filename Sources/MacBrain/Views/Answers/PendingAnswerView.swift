import SwiftUI

/// Stands where the answer will appear until its first text arrives.
struct PendingAnswerView: View {
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            ProgressView()
                .progressViewStyle(.brand)
            Text(text)
                .foregroundStyle(.secondary)
                .contentTransition(.opacity)
        }
        // One line of text high, so the answer starts where this stood.
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
        .accessibilityAddTraits(.updatesFrequently)
    }
}

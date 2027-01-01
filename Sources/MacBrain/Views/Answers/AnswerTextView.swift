import SwiftUI

/// A run of answer text. VoiceOver reads it without the source numbers; the
/// sources follow the answer as buttons.
struct AnswerTextView: View {
    let markdown: String

    var body: some View {
        Text(ChatMarkdownRenderer.render(markdown))
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(AnswerPlainText.inline(markdown))
    }
}

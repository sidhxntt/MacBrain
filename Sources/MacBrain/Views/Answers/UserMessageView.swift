import SwiftUI

struct UserMessageView: View {
    let text: String
    @Environment(\.isCompactChat) private var isCompact

    var body: some View {
        Text(verbatim: text)
            .lineSpacing(3)
            .textSelection(.enabled)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 16))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.leading, isCompact ? 32 : 96)
            .accessibilityLabel("You: \(text)")
    }
}

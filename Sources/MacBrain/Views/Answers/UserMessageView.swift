import SwiftUI

struct UserMessageView: View {
    let text: String
    @Environment(\.isCompactChat) private var isCompact

    var body: some View {
        Text(verbatim: text)
            .lineSpacing(2)
            .textSelection(.enabled)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .foregroundStyle(Brand.ink)
            .background(Brand.saffron, in: RoundedRectangle(cornerRadius: 12))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.leading, isCompact ? 32 : 64)
            .accessibilityLabel("You: \(text)")
    }
}

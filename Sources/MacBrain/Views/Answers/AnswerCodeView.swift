import SwiftUI

struct AnswerCodeView: View {
    let language: String?
    let text: String

    var body: some View {
        ScrollView(.horizontal) {
            Text(text)
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .padding(12)
        }
        .scrollIndicators(.automatic)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityLabel(language.map { "\($0) code" } ?? "Code")
        .accessibilityValue(text)
    }
}

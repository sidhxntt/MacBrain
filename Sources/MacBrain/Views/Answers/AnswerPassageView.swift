import SwiftUI

struct AnswerPassageView: View {
    let title: String
    let sourceName: String
    let symbolName: String
    let passage: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title)
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(sourceName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: symbolName)
                    .foregroundStyle(.secondary)
            }
            if !passage.isEmpty {
                Text(verbatim: passage)
                    .font(.callout)
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(width: 320, alignment: .leading)
    }
}

import SwiftUI

struct AnswerListView: View {
    let list: AnswerList
    @Binding var showsRecords: Bool
    let names: ContactDirectory

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(list.items.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(marker(at: index))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(minWidth: markerWidth, alignment: .trailing)
                        .accessibilityHidden(list.start == nil)
                    VStack(alignment: .leading, spacing: 6) {
                        AnswerTextView(markdown: item.text)
                        ForEach(Array(item.children.enumerated()), id: \.offset) { _, child in
                            AnswerBlockView(block: child, showsRecords: $showsRecords, names: names)
                        }
                    }
                }
            }
        }
    }

    private func marker(at index: Int) -> String {
        list.start.map { "\($0 + index)." } ?? "•"
    }

    /// Wide enough for the last number, so every item's text lines up.
    private var markerWidth: CGFloat {
        guard let start = list.start else { return 10 }
        return start + list.items.count > 10 ? 24 : 16
    }
}

import SwiftUI

struct AnswerSourceChip: View {
    let source: AnswerSource
    let showsNumber: Bool
    @Binding var previewedSource: Int?
    @ObservedObject var support: AnswerSupportStore
    @Environment(\.openURL) private var openURL
    @Environment(\.isCompactChat) private var isCompact

    var body: some View {
        let title = source.displayTitle(names: support.names)
        Button(action: open) {
            HStack(spacing: 5) {
                if showsNumber {
                    Text(source.id, format: .number)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Image(systemName: source.symbolName)
                    .foregroundStyle(.secondary)
                Text(verbatim: title)
                    .lineLimit(1)
                    .frame(maxWidth: isCompact ? 180 : 240)
                    .fixedSize(horizontal: true, vertical: false)
                Text(source.sourceName)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        }
        .buttonStyle(AnswerChipStyle())
        .help(title)
        .popover(isPresented: isPreviewed, arrowEdge: .bottom) {
            AnswerSourcePreview(source: source, title: title, support: support)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Source: \(title), \(source.sourceName)")
        .accessibilityHint(source.url == nil ? "Shows the cited passage" : "Opens the source")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, open)
    }

    private var isPreviewed: Binding<Bool> {
        Binding(
            get: { previewedSource == source.id },
            set: { if !$0, previewedSource == source.id { previewedSource = nil } }
        )
    }

    private func open() {
        if let url = source.url { openURL(url) } else { previewedSource = source.id }
    }
}

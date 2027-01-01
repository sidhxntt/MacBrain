import SwiftUI

struct AnswerRecordRow: View {
    let record: AnswerRecord
    let names: ContactDirectory
    @Environment(\.openURL) private var openURL
    @State private var isHovering = false
    @State private var showsDetails = false

    var body: some View {
        let title = record.displayTitle(names: names)
        let detail = record.displayDetail(names: names)
        Button(action: open) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: record.kind?.symbolName ?? "doc.text")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(verbatim: title)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let time = record.time {
                            Text(verbatim: time)
                                .font(.callout)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .layoutPriority(1)
                        }
                    }
                    if let detail {
                        Text(verbatim: detail)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(isHovering ? AnyShapeStyle(.quaternary.opacity(0.6)) : AnyShapeStyle(.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(title)
        .popover(isPresented: $showsDetails, arrowEdge: .trailing) {
            AnswerPassageView(
                title: title,
                sourceName: record.kind?.friendlyName ?? "On this Mac",
                symbolName: record.kind?.symbolName ?? "doc.text",
                passage: [detail, record.time].compactMap { $0 }.joined(separator: "\n")
            )
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([title, detail, record.time].compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint(record.url == nil ? "Shows the details" : "Opens the source")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, open)
    }

    private func open() {
        if let url = record.url { openURL(url) } else { showsDetails = true }
    }
}

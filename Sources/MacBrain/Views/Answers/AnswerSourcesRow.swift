import SwiftUI

/// The sources of an answer as small buttons, the first few of many.
struct AnswerSourcesRow: View {
    static let visibleSources = 3

    let title: String?
    let sources: [AnswerSource]
    @Binding var previewedSource: Int?
    @ObservedObject var support: AnswerSupportStore
    @State private var showsAll = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
            }
            FlowLayout(spacing: 6) {
                ForEach(shown) { source in
                    AnswerSourceChip(
                        source: source,
                        showsNumber: sources.count > 1 && title == nil,
                        previewedSource: $previewedSource,
                        support: support
                    )
                }
                if shown.count < sources.count {
                    Button("+\(sources.count - shown.count) more") { showsAll = true }
                        .buttonStyle(AnswerChipStyle())
                        .accessibilityLabel("Show \(sources.count - shown.count) more sources")
                } else if sources.count > Self.visibleSources, showsAll {
                    Button("Show fewer") { showsAll = false }
                        .buttonStyle(AnswerChipStyle())
                }
            }
        }
        .onChange(of: previewedSource) { _, number in
            // A number in the text may point at a source that is not shown.
            if let number, !shown.contains(where: { $0.id == number }) { showsAll = true }
        }
    }

    private var shown: [AnswerSource] {
        showsAll || sources.count <= Self.visibleSources ? sources : Array(sources.prefix(Self.visibleSources))
    }
}

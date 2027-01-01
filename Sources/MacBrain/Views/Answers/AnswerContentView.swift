import SwiftUI

struct AnswerContentView: View {
    let presentation: AnswerPresentation
    @Binding var showsRecords: Bool
    @ObservedObject var support: AnswerSupportStore

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let symbolName {
                Image(systemName: symbolName)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            AnswerBlocksView(blocks: presentation.blocks, showsRecords: $showsRecords, names: support.names)
        }
    }

    private var symbolName: String? {
        switch presentation.state {
        case .answer: nil
        case .notFound, .relatedSources: "magnifyingglass"
        case .failed: "exclamationmark.triangle"
        }
    }
}

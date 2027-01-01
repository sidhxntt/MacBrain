import SwiftUI

struct AnswerBlocksView: View {
    let blocks: [AnswerBlock]
    @Binding var showsRecords: Bool
    let names: ContactDirectory

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // A block's place is its identity: text that grows while it
            // streams updates in place.
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                AnswerBlockView(block: block, showsRecords: $showsRecords, names: names)
                    .padding(.top, index > 0 && block.isHeading ? 6 : 0)
            }
        }
        .textSelection(.enabled)
        .multilineTextAlignment(.leading)
    }
}

private extension AnswerBlock {
    var isHeading: Bool {
        if case .heading = self { return true }
        return false
    }
}

import SwiftUI

/// The cited passage of a source that has no place to open.
struct AnswerSourcePreview: View {
    let source: AnswerSource
    let title: String
    let support: AnswerSupportStore
    @State private var passage: String?
    @State private var isLoaded = false

    var body: some View {
        AnswerPassageView(
            title: title,
            sourceName: source.sourceName,
            symbolName: source.symbolName,
            passage: isLoaded ? passage ?? "The cited passage isn’t available any more." : " "
        )
        .task(id: source) {
            passage = await support.excerpt(for: source)
            isLoaded = true
        }
    }
}

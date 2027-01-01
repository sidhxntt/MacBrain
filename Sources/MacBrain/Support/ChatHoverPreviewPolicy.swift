import Foundation

enum ChatHoverPreviewPolicy {
    static let titleCharacterLimit = 36

    static func shouldShowPreview(for title: String) -> Bool {
        true
    }

    static func shouldAutoScrollTitle(for title: String) -> Bool {
        title.count > titleCharacterLimit
    }

    static func previewText(for session: ChatSession) -> String {
        guard let last = session.messages.last else { return "New local conversation" }
        let text = last.role == .user ? last.text : AnswerPlainText.text(
            of: AnswerPresentation(text: last.text), names: .empty, includesCollapsedRecords: false
        )
        let preview = ExcerptText.shortened(text, limit: 180)
        return preview.isEmpty ? "New local conversation" : preview
    }
}

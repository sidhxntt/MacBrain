import SwiftUI

struct AnswerBlockView: View {
    let block: AnswerBlock
    @Binding var showsRecords: Bool
    let names: ContactDirectory

    var body: some View {
        switch block {
        case let .heading(level, text):
            AnswerTextView(markdown: text)
                .font(level <= 2 ? .title3.weight(.semibold) : .headline)
                .accessibilityAddTraits(.isHeader)
        case let .paragraph(text):
            AnswerTextView(markdown: text)
        case let .list(list):
            AnswerListView(list: list, showsRecords: $showsRecords, names: names)
        case let .code(language, text):
            AnswerCodeView(language: language, text: text)
        case let .table(table):
            AnswerTableView(table: table)
        case let .quote(text):
            AnswerTextView(markdown: text)
                .foregroundStyle(.secondary)
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    Capsule().fill(.quaternary).frame(width: 3)
                }
        case .rule:
            Divider()
        case let .records(list):
            AnswerRecordListView(list: list, isOpen: $showsRecords, names: names)
        }
    }
}

import SwiftUI

/// A table, as wide as its cells need. One wider than its space scrolls
/// sideways instead of squeezing its columns.
struct AnswerTableView: View {
    let table: AnswerTable

    var body: some View {
        ViewThatFits(in: .horizontal) {
            grid
            ScrollView(.horizontal) { grid }
        }
    }

    private var grid: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 20, verticalSpacing: 8) {
            GridRow {
                ForEach(Array(table.header.enumerated()), id: \.offset) { _, cell in
                    CappedWidth(maximum: 240) { Text(ChatMarkdownRenderer.render(cell)) }
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(Array(table.rows.enumerated()), id: \.offset) { _, row in
                Divider().gridCellUnsizedAxes(.horizontal)
                GridRow {
                    ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                        CappedWidth(maximum: 240) { Text(ChatMarkdownRenderer.render(cell)) }
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}

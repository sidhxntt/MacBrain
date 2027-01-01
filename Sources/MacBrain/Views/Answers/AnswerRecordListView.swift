import SwiftUI

/// The emails, events or other records an answer counts or lists.
struct AnswerRecordListView: View {
    let list: AnswerRecordList
    @Binding var isOpen: Bool
    let names: ContactDirectory
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title = list.disclosureTitle {
                HStack(spacing: 8) {
                    Button(action: toggle) {
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .rotationEffect(.degrees(isOpen ? 90 : 0))
                                .accessibilityHidden(true)
                            Text(isOpen ? title.replacingOccurrences(of: "Show ", with: "Hide ") : title)
                                .font(.callout.weight(.medium))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                    .accessibilityValue(isOpen ? "Open" : "Closed")

                    if let caption = list.caption {
                        Text(caption)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if isOpen || list.disclosureTitle == nil {
                VStack(spacing: 0) {
                    ForEach(Array(list.records.enumerated()), id: \.offset) { index, record in
                        if index > 0 { Divider().padding(.leading, 40) }
                        AnswerRecordRow(record: record, names: names)
                    }
                }
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .transition(.opacity)
            }
        }
    }

    private func toggle() {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { isOpen.toggle() }
    }
}

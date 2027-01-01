import SwiftUI

struct AnswerFeedbackSettingsSection: View {
    @ObservedObject var chatStore: ChatStore
    @ObservedObject var support: AnswerSupportStore
    @State private var exported: AnswerFeedbackDocument?
    @State private var isExporting = false
    @State private var isConfirmingRemoval = false
    @State private var exportFailure: String?

    init(chatStore: ChatStore) {
        self.chatStore = chatStore
        support = chatStore.answerSupport
    }

    var body: some View {
        Section("Answer ratings") {
            LabeledContent("Rated answers") { Text(support.feedback.count, format: .number) }
            Button("Export as Eval Questions…", systemImage: "square.and.arrow.up", action: export)
                .disabled(support.feedback.isEmpty)
            Button("Delete All Ratings", systemImage: "trash", role: .destructive) { isConfirmingRemoval = true }
                .disabled(support.feedback.isEmpty)
            Text(exportFailure ?? "Ratings and notes stay on this Mac. An export is a file you save yourself; it holds the questions and answers you rated.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .fileExporter(
            isPresented: $isExporting, document: exported, contentType: .json,
            defaultFilename: "macbrain-rated-answers"
        ) { result in
            if case .failure = result { exportFailure = "The file could not be saved. Try another folder." }
        }
        .confirmationDialog("Delete all ratings and notes?", isPresented: $isConfirmingRemoval) {
            Button("Delete All Ratings", role: .destructive, action: support.removeAllFeedback)
        }
    }

    private func export() {
        exportFailure = nil
        let candidates = AnswerFeedbackExport.candidates(
            sessions: chatStore.openSessions + chatStore.archivedSessions,
            feedback: Array(support.feedback.values)
        )
        guard let data = try? AnswerFeedbackExport.data(for: candidates) else {
            exportFailure = "The ratings could not be exported."
            return
        }
        exported = AnswerFeedbackDocument(data: data)
        isExporting = true
    }
}

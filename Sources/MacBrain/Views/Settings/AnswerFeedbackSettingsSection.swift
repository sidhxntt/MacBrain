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
        SettingsSection("Answer ratings") {
            SettingRow("Rated answers", detail: exportFailure ?? "Your thumbs up and down. They stay on this Mac unless you export them.") {
                HStack(spacing: 8) {
                    Text(support.feedback.count, format: .number)
                        .foregroundStyle(.secondary)
                    Button("Export…", action: export)
                        .help("Saves the questions and answers you rated, for testing MacBrain.")
                    Button("Delete All", role: .destructive) { isConfirmingRemoval = true }
                }
                .buttonStyle(.brandQuiet)
                .disabled(support.feedback.isEmpty)
            }
        }
        .fileExporter(
            isPresented: $isExporting, document: exported, contentType: .json,
            defaultFilename: "macbrain-rated-answers"
        ) { result in
            if case .failure = result { exportFailure = "The file could not be saved. Try another folder." }
        }
        .brandDialog(
            "Delete all ratings and notes?",
            message: "This cannot be undone.",
            isPresented: $isConfirmingRemoval,
            confirm: "Delete all", role: .destructive,
            action: support.removeAllFeedback
        )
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

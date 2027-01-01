import Foundation

struct LocalKnowledgeResponder: ChatResponder {
    static let noSourcesMessage =
        "I don't have matching local source material yet. Add a selected Note folder, Mail mailbox, local folder, or Git repository with the + button."

    let repository: LocalSourceRepository

    func respond(to prompt: String) async throws -> String {
        let result = await repository.searchLexicalEvidence(prompt, limit: 3)
        guard !result.evidence.isEmpty else {
            return Self.noSourcesMessage
        }

        return AnswerFallback.relatedSources.text(evidence: result.evidence)
    }
}

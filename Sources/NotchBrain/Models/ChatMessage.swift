import Foundation

struct ChatMessage: Identifiable, Equatable, Sendable {
    enum Role: String, Equatable, Sendable {
        case user
        case assistant
    }

    let id: UUID
    let role: Role
    let text: String
    let createdAt: Date
    /// Citation IDs (`S1`, …) listed in the answer's rendered Sources section.
    let groundingSourceIDs: [String]
    /// Index chunks the answer cited, in citation order, so a follow-up can
    /// retrieve the same source text again. Empty for answers that cite none,
    /// cached answers, and messages stored before chunk IDs were recorded.
    let groundingChunkIDs: [UUID]

    init(
        id: UUID = UUID(),
        role: Role,
        text: String,
        createdAt: Date = .now,
        groundingSourceIDs: [String] = [],
        groundingChunkIDs: [UUID] = []
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.createdAt = createdAt
        self.groundingSourceIDs = groundingSourceIDs
        self.groundingChunkIDs = groundingChunkIDs
    }

    /// This message as a completed answer: grounded by the citation IDs its
    /// rendered Sources section lists and, only when it lists any, by the
    /// index chunks the responder reported for them.
    func groundedAsAnswer(citedChunkIDs: [UUID]) -> ChatMessage {
        var seen = Set<String>()
        let sourceIDs = ChatCitationCard.parse(from: text)
            .map(\.citationID)
            .filter { seen.insert($0).inserted }
        return ChatMessage(
            id: id,
            role: role,
            text: text,
            createdAt: createdAt,
            groundingSourceIDs: sourceIDs,
            groundingChunkIDs: sourceIDs.isEmpty ? [] : citedChunkIDs
        )
    }
}

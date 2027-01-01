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
    /// Connected sources the answer was read from without citing index
    /// chunks: a typed operation ("What is my newest note?") or a file read.
    /// Recorded even when the text lists no source, so that the answer can
    /// be left out of a later prompt once one of them may not be used.
    let usedSourceIDs: Set<UUID>

    init(
        id: UUID = UUID(),
        role: Role,
        text: String,
        createdAt: Date = .now,
        groundingSourceIDs: [String] = [],
        groundingChunkIDs: [UUID] = [],
        usedSourceIDs: Set<UUID> = []
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.createdAt = createdAt
        self.groundingSourceIDs = groundingSourceIDs
        self.groundingChunkIDs = groundingChunkIDs
        self.usedSourceIDs = usedSourceIDs
    }

    /// Whether an answer holds content of the user's sources, cited or not.
    var drawsOnSources: Bool {
        role == .assistant && (!groundingSourceIDs.isEmpty || !usedSourceIDs.isEmpty || listsUnattributedRecords)
    }

    /// Whether the answer lists records without saying which source they are
    /// from: a typed operation's answer stored before `usedSourceIDs` was
    /// recorded, whose lines read `title — source — Modified: date`.
    var listsUnattributedRecords: Bool {
        role == .assistant && groundingSourceIDs.isEmpty && usedSourceIDs.isEmpty
            && text.split(whereSeparator: \.isNewline).contains { line in
                let parts = line.components(separatedBy: " — ")
                return parts.count >= 3
                    && ["Modified: ", "Starts: ", "Due: "].contains { parts[parts.count - 1].hasPrefix($0) }
            }
    }

    /// This message as a completed answer: grounded by the citation IDs its
    /// rendered Sources section lists and, only when it lists any, by the
    /// index chunks the responder reported for them. The sources it was read
    /// from are kept whether or not it lists any.
    func groundedAsAnswer(citedChunkIDs: [UUID], usedSourceIDs: Set<UUID> = []) -> ChatMessage {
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
            groundingChunkIDs: sourceIDs.isEmpty ? [] : citedChunkIDs,
            usedSourceIDs: usedSourceIDs
        )
    }
}

extension [ChatMessage] {
    /// The conversation without the answers `isDropped` names. The question
    /// goes with its answer, or the model would answer it again.
    func droppingExchanges(where isDropped: (ChatMessage) -> Bool) -> [ChatMessage] {
        var kept = [ChatMessage]()
        for message in self {
            if message.role == .assistant, isDropped(message) {
                if kept.last?.role == .user { kept.removeLast() }
            } else {
                kept.append(message)
            }
        }
        return kept
    }
}

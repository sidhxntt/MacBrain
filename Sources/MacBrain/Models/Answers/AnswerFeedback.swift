import Foundation

/// The user's rating of one answer. It names the message only; the question
/// and answer stay in the chat.
struct AnswerFeedback: Codable, Equatable, Identifiable, Sendable {
    enum Rating: String, Codable, Sendable {
        case up
        case down
    }

    let messageID: UUID
    var rating: Rating
    var note: String
    var updatedAt: Date

    var id: UUID { messageID }

    init(messageID: UUID, rating: Rating, note: String = "", updatedAt: Date = .now) {
        self.messageID = messageID
        self.rating = rating
        self.note = note
        self.updatedAt = updatedAt
    }
}

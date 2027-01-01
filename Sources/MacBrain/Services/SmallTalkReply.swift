import Foundation

/// Fixed replies to a greeting, thanks or "who are you?", given at once and
/// without the model. Anything that asks for more than that is `nil`.
enum SmallTalkReply {
    static func reply(to prompt: String) -> String? {
        let normalized = SourceVocabulary.normalize(prompt)
        let text = normalized.text
        if identityQuestions.contains(text) { return identity }
        if wellbeingQuestions.contains(text) { return "I'm doing well, thanks. What can I help you with?" }
        if greetings.contains(text) { return "Hi! What can I help you with?" }
        // "Ok" and "got it" need no thanks in return.
        if closings.contains(text) { return "Okay." }
        // Thanks and praise alone; "perfect pancake recipe" is a request.
        return LocalQueryPlanner.isAcknowledgement(prompt, normalized) || bareThanks.contains(text) ? "You're welcome!" : nil
    }

    static let identity =
        "I'm MacBrain, an assistant that runs entirely on this Mac. I answer from the sources you connect, such as notes, mail, messages, calendar and files, and from general knowledge."

    private static let identityQuestions: Set<String> = [
        "who are you", "what are you", "what is your name", "what s your name", "whats your name",
        "who r u", "tell me who you are", "introduce yourself", "who am i talking to",
    ]

    private static let wellbeingQuestions: Set<String> = [
        "how are you", "how s it going", "how is it going", "how are you doing", "what s up", "whats up",
    ]

    private static let greetings: Set<String> = [
        "hi", "hello", "hey", "hello there", "hey there", "hi there", "good morning", "good afternoon",
        "good evening", "nice to meet you",
    ]

    private static let closings: Set<String> = [
        "ok", "okay", "got it", "alright", "understood", "noted", "makes sense", "that makes sense", "ok got it",
    ]

    /// Thanks the planner lists whole (a question mark or not).
    private static let bareThanks: Set<String> = ["thanks", "thank you", "thx", "cool"]
}

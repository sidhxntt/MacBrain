import Foundation

/// Names a chat after the first thing really asked in it, without a model.
enum ChatTitleGenerator {
    /// The title of a chat with nothing to name it after.
    static let placeholder = "New chat"
    /// The placeholder of chats stored by earlier versions.
    static let legacyPlaceholder = "Untitled"

    private static let maximumLength = 44

    /// `title`, or a new one when it says nothing about the chat: the
    /// placeholder, or a greeting earlier versions took as the title. Any
    /// other title stands, so a name the user gave is never replaced.
    static func refreshed(_ title: String, messages: [ChatMessage]) -> String {
        guard isPlaceholder(title) || isTitleOfGreeting(title, messages: messages) else { return title }
        return self.title(for: messages) ?? placeholder
    }

    /// A title from the first message that is more than a greeting.
    static func title(for messages: [ChatMessage]) -> String? {
        messages.first { $0.role == .user && !isGreeting($0.text) }.map { title(for: $0.text) }
    }

    static func title(for prompt: String) -> String {
        let firstLine = prompt.split(whereSeparator: \.isNewline).first.map(String.init) ?? prompt
        var text = firstLine.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        for leadIn in leadIns { text = removing(leadIn, from: text) }
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: " ?!.,:;\"'“”‘’"))
        text = trimmed.isEmpty ? text : trimmed
        text = text.prefix(1).uppercased() + text.dropFirst()
        guard text.count > maximumLength else { return text }
        let cut = text.prefix(maximumLength)
        let end = cut.lastIndex(of: " ") ?? cut.endIndex
        return cut[..<end].trimmingCharacters(in: CharacterSet(charactersIn: " ,;:-–")) + "…"
    }

    static func isGreeting(_ text: String) -> Bool {
        let words = text.lowercased().split { !$0.isLetter && $0 != "'" && $0 != "’" }.map(String.init)
        guard !words.isEmpty else { return !text.contains(where: \.isNumber) }
        return words.count <= 5 && words.allSatisfy(greetingWords.contains)
            && !greetingOpeners.isDisjoint(with: words)
    }

    static func isPlaceholder(_ title: String) -> Bool {
        [placeholder, legacyPlaceholder].contains { $0.caseInsensitiveCompare(title) == .orderedSame }
    }

    private static func isTitleOfGreeting(_ title: String, messages: [ChatMessage]) -> Bool {
        isGreeting(title) && messages.contains {
            $0.role == .user
                && $0.text.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(title) == .orderedSame
        }
    }

    /// Removed from the front in this order, when enough is left.
    private static let leadIns = [
        #"^["'“‘]+"#,
        #"^(?:hi|hello|hey|ok|okay)\b[,!.]?\s+"#,
        #"^(?:mac ?brain)\b[,:!]?\s+"#,
        #"^(?:please\s+)?(?:can|could|would|will) you\s+(?:please\s+)?"#,
        #"^(?:please\s+)?(?:tell|show|give) me\s+(?:about\s+)?"#,
        #"^(?:what|who)(?:['’]?s| is| are| was| were)\s+(?:(?:my|the|a|an)\s+)?"#,
        #"^(?:my|the)\s+"#,
    ]

    /// A remainder starting with one of these needs what was in front of it.
    private static let dependentWords: Set<String> = [
        "i", "you", "we", "they", "he", "she", "it", "this", "that", "these", "those", "there",
        "on", "in", "at", "for", "to", "from", "with", "up", "due",
    ]

    private static func removing(_ pattern: String, from text: String) -> String {
        guard let range = text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) else { return text }
        let rest = text[range.upperBound...]
        let words = rest.split(separator: " ")
        guard words.count >= 2, let first = words.first, !dependentWords.contains(first.lowercased()) else {
            return pattern == leadIns[0] ? String(rest) : text
        }
        return String(rest)
    }

    private static let greetingOpeners: Set<String> = [
        "hi", "hii", "hello", "helo", "hey", "heya", "hiya", "yo", "sup", "howdy", "greetings", "namaste",
        "morning", "afternoon", "evening", "thanks", "thank", "thx", "ok", "okay", "cool", "test", "testing",
    ]

    private static let greetingWords = greetingOpeners.union([
        "good", "there", "macbrain", "mac", "brain", "you", "again", "so", "much", "all", "everyone", "friend", "buddy",
    ])
}

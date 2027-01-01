import Foundation

/// Whether a count question asks for all items of a source ("How many notes
/// do I have at the moment?") or for some of them ("How many notes mention
/// Oslo?"). The index total answers only the first.
///
/// A question asks for some of them only when it says so: by what they are
/// about, where or whom they are from, what they are like, or by counting
/// another thing kept in them ("recipes in my notes"). A word that does none
/// of this ("I wonder how many …", "… rn", "… have I taken") changes nothing.
struct WholeSourceCount {
    private let vocabulary: SourceVocabulary
    private let kinds: Set<SourceConnectorKind>

    /// - Parameter kinds: The sources the question asks about.
    init(vocabulary: SourceVocabulary, kinds: Set<SourceConnectorKind>) {
        self.vocabulary = vocabulary
        self.kinds = kinds
    }

    func isAsked(by prompt: String) -> Bool {
        // What the items are about may stand in a sentence of its own.
        guard !namesASubject(pieces(of: prompt)) else { return false }
        let sentences = prompt.split(whereSeparator: \.isNewline)
            .flatMap { $0.split(separator: /[.?!;:]+(\s+|$)/) }.map { pieces(of: String($0)) }
        guard let (pieces, start) = sentences.lazy.compactMap({ pieces in countCue(in: pieces).map { (pieces, $0) } }).first
        else { return true }
        return !countsAnotherThing(pieces, from: start) && !describesTheItems(pieces, from: start)
            && !limitsTheItems(pieces, from: start)
    }

    private func pieces(of text: String) -> [SourceVocabulary.Piece] {
        vocabulary.pieces(of: SourceVocabulary.normalize(text))
    }

    /// Where what is counted starts: after "how many", "number of", "count".
    private func countCue(in pieces: [SourceVocabulary.Piece]) -> Int? {
        for index in pieces.indices.dropLast() where pieces[index].text == "how" && pieces[index + 1].text == "many" {
            return index + 2
        }
        return (pieces.firstIndex { $0.text == "number" } ?? pieces.firstIndex { $0.text == "count" }).map { $0 + 1 }
    }

    /// "… about sailing", "… mention Oslo", "unread …".
    private func namesASubject(_ pieces: [SourceVocabulary.Piece]) -> Bool {
        pieces.indices.contains { index in
            let word = pieces[index].text
            if Self.selectingWords.contains(word) || Self.subjectVerbStems.contains(where: word.hasPrefix) { return true }
            guard Self.subjectPrepositions.contains(word), index + 1 < pieces.count else { return false }
            // "I was wondering about how many notes I have", "how about".
            return pieces[index + 1].text != "how"
        }
    }

    /// "How many recipes are in my notes?", "How many shopping notes …",
    /// "How many photo albums …".
    private func countsAnotherThing(_ pieces: [SourceVocabulary.Piece], from start: Int) -> Bool {
        let counted = pieces[start...].drop { Self.determiners.contains($0.text) || $0.text == "of" }
            .prefix { $0.kind == nil && !Self.endsNounPhrase.contains($0.text) }
        let endsInASource = counted.endIndex < pieces.count && pieces[counted.endIndex].kind != nil
        if !endsInASource, let head = counted.last(where: { !Self.asides.contains($0.text) }), says(head), !isItemNoun(head.text) {
            return true
        }
        for index in pieces.indices where pieces[index].kind != nil {
            // "Cora's photos", "shopping notes"; "my notes" has no room for more.
            if index > 0, !["my", "in", "and", "this"].contains(where: { pieces[index].text.hasPrefix($0 + " ") }) {
                let before = pieces[index - 1].text == "s" && index > 1 ? pieces[index - 2] : pieces[index - 1]
                if says(before) { return true }
            }
            // "photo albums", "email accounts"; not "my contacts exactly".
            if pieces[index].isSingular, index + 1 < pieces.count, says(pieces[index + 1]), !isItemNoun(pieces[index + 1].text) {
                return true
            }
        }
        return false
    }

    /// "… are urgent", "… have attachments", "… did Cora take", "… that
    /// start with T".
    private func describesTheItems(_ pieces: [SourceVocabulary.Piece], from start: Int) -> Bool {
        for index in pieces.indices where index >= start && index + 1 < pieces.count {
            let word = pieces[index].text
            var next = index + 1
            if ["that", "which", "where", "who"].contains(word) {
                if says(pieces[next]) { return true }
            } else if ["whose", "with", "without", "called", "titled", "named"].contains(word) {
                return true
            } else if ["are", "is", "were", "was"].contains(word) {
                if says(pieces[next]) { return true }
            } else if ["do", "does", "did", "have", "has", "had", "can", "could", "will", "contain", "contains", "include", "includes"].contains(word) {
                let owns = ["have", "has", "had", "contain", "contains", "include", "includes"].contains(word)
                let isIndefinite = ["a", "an", "any", "no"].contains(pieces[next].text)
                while next + 1 < pieces.count, Self.determiners.contains(pieces[next].text) { next += 1 }
                // "How many contacts have a photo?"
                if owns, isIndefinite, pieces[next].kind != nil { return true }
                // "have piled up" says nothing about them.
                if says(pieces[next]), !(owns && pieces[next].text.hasSuffix("ed")) { return true }
            }
        }
        return false
    }

    /// "… from Cora", "… on sailing", "… in Lisbon"; not "… on my phone",
    /// "… at the moment".
    private func limitsTheItems(_ pieces: [SourceVocabulary.Piece], from start: Int) -> Bool {
        for index in pieces.indices where index >= start && Self.limitingPrepositions.contains(pieces[index].text) {
            let object = pieces[(index + 1)...].drop { Self.determiners.contains($0.text) }
                .prefix { $0.kind == nil && !Self.endsNounPhrase.contains($0.text) }
            // "in my sailing notes" is read where the source is.
            if object.endIndex < pieces.count, pieces[object.endIndex].kind != nil { continue }
            guard let head = object.last(where: { !Self.asides.contains($0.text) }) else { continue }
            if says(head) { return true }
        }
        return false
    }

    /// Whether the word says something of its own: no source, no word that
    /// only asks or connects, and none that fits every item.
    private func says(_ piece: SourceVocabulary.Piece) -> Bool {
        piece.kind == nil && !StructuredQueryRouter.structuralWords.contains(piece.text)
            && !Self.fitsEveryItem.contains(piece.text) && !Self.places.contains(piece.text) && !Self.asides.contains(piece.text)
    }

    /// Another word for the items of the sources asked about: "people" in
    /// contacts, "websites" in browser history.
    private func isItemNoun(_ word: String) -> Bool {
        Self.itemNouns.contains(word) || kinds.contains { Self.itemNounsByKind[$0]?.contains(word) == true }
    }

    private static let subjectPrepositions: Set<String> = ["about", "regarding", "concerning"]
    private static let subjectVerbStems = ["mention", "referenc", "discuss", "related", "relating"]
    /// Pick some of the items by their state.
    private static let selectingWords: Set<String> = [
        "unread", "flagged", "starred", "pinned", "archived", "deleted", "shared", "hidden", "locked", "tagged", "labelled",
        "labeled", "favourite", "favourites", "favorite", "favorites", "untitled", "empty",
    ]
    private static let limitingPrepositions: Set<String> = [
        "on", "in", "at", "from", "for", "by", "to", "of", "between", "under", "over", "near", "inside", "within", "across",
        "since", "before", "after", "during", "around", "like", "than",
    ]
    private static let determiners: Set<String> = [
        "the", "a", "an", "my", "our", "your", "this", "that", "these", "those", "all", "any", "some", "no", "whole", "entire",
        "own", "new", "old",
    ]
    /// Words no noun phrase goes on after.
    private static let endsNounPhrase: Set<String> = limitingPrepositions.union(subjectPrepositions).union([
        "are", "is", "was", "were", "be", "been", "do", "does", "did", "have", "has", "had", "can", "could", "will", "would",
        "should", "i", "you", "we", "they", "it", "there", "here", "that", "which", "who", "where", "whose", "with", "without",
        "and", "or", "so", "please", "exist", "contain", "contains",
    ])
    /// Said of an item without telling it from the others.
    private static let fitsEveryItem: Set<String> = [
        "individual", "separate", "different", "distinct", "unique", "single", "actual", "own", "whole", "entire", "stored",
        "saved", "synced", "indexed", "connected", "searchable", "available", "existing", "current", "local", "kept", "exist",
        "exists", "hold", "holds", "contain", "contains", "keep",
    ]
    /// Where everything is, and when.
    private static let places: Set<String> = [
        "phone", "iphone", "ipad", "mac", "macbook", "laptop", "computer", "desktop", "device", "devices", "machine", "disk",
        "drive", "storage", "icloud", "cloud", "safari", "chrome", "firefox", "edge", "brave", "arc", "browser", "app",
        "application", "library", "account", "database", "data", "index", "system", "collection", "history", "profile",
        "source", "sources", "moment", "present", "point", "general", "existence", "hand", "place", "years", "life", "lifetime",
    ]
    /// Asides that name nothing.
    private static let asides: Set<String> = [
        "rn", "atm", "btw", "lol", "pls", "plz", "thanks", "ok", "okay", "hey", "exactly", "actually", "roughly", "approximately",
        "precisely", "really", "also", "then", "combined", "chance", "fun", "curiosity", "interest", "way", "maybe",
    ]
    private static let itemNouns: Set<String> = [
        "item", "items", "entry", "entries", "record", "records", "thing", "things", "source", "sources", "total", "count",
    ]
    private static let itemNounsByKind: [SourceConnectorKind: Set<String>] = [
        .contacts: ["people", "persons", "names", "numbers"],
        .browserProfile: ["website", "websites", "webpages", "site", "sites", "page", "pages", "links", "urls", "visits"],
        .photos: ["pictures", "images", "pics", "shots", "snaps"],
        .books: ["titles"],
        .appleMail: ["mails", "messages"],
        .messages: ["texts", "conversations", "chats", "threads"],
        .calendar: ["appointments", "meetings", "events"],
        .reminders: ["todos", "tasks"],
        .folder: ["documents"],
    ]
}

import Foundation

/// The identifiers a question types.
///
/// - Letters and digits joined by a hyphen or underscore: `AUR-042`.
/// - A bare code of six characters or more that mixes capitals and digits,
///   as booking and order codes do.
/// - A bare number of six digits or more. A round one ("500000") is an
///   amount, not an identifier.
///
/// A record holds a bare code or number only as a whole word: `482913` is
/// not in `14829130`.
///
/// Holding one does not make a record the one asked about. Standards,
/// products, colours and plain numbers have the same shape as a booking code
/// (`SHA256`, `ISO27001`, `604800`), and a joined one can be a mere qualifier
/// ("my COVID-19 test"). So a bare one is a *reference*, which stands for one
/// record of the user's, only when something says so: the question calls it
/// one ("booking QX7R2T", "order number 4829135"), or the record names its
/// own code so ("PNR: QX7R2T", "Order ID: …") and its characters are mixed as
/// in a code. A word such as "order" beside it is not enough: a shop's mail
/// says "Your order: RTX4070TI graphics card".
struct DistinctiveIdentifiers: Sendable {
    /// As typed, in order.
    let values: [String]
    /// The question calls one of them a booking, an order, a ticket, ….
    let isCalledAReference: Bool
    /// The question's other significant words, folded as
    /// `EvidencePresentation.matchTerms` folds a record's, Hinglish ones as
    /// their English meaning: what it asks besides the identifiers and the
    /// words that only call them a reference ("cab" and "flight" in "the cab
    /// for the flight on booking QX7R2T").
    let otherTerms: Set<String>
    private let joined: [String]
    private let bare: Set<String>

    /// `nil` when `text` types none.
    init?(in text: String) {
        joined = Self.matches(of: Self.joinedPattern, in: text)
        let covered = joined.joined(separator: " ")
        let codes = Self.matches(of: Self.barePattern, in: text).filter { code in
            !covered.contains(code) && !(code.allSatisfy(\.isNumber) && code.hasSuffix("000"))
        }
        values = joined + codes
        bare = Set(codes.map { $0.lowercased() })
        guard !values.isEmpty else { return nil }
        let words = Self.words(of: text)
        var named = Set<Int>()
        var isCalled = false
        for value in values {
            for position in Self.positions(of: value, in: words) {
                named.formUnion(position..<(position + Self.words(of: value).count))
                guard let noun = Self.referenceNoun(before: position, in: words) else { continue }
                isCalled = true
                named.formUnion(noun..<position)
            }
        }
        isCalledAReference = isCalled
        // A word used a second time ("the flight ticket and ticket AB12CD")
        // asks something itself.
        let elsewhere = Set(words.indices.filter { !named.contains($0) }.map { EvidencePresentation.matchKey(words[$0]) })
        let naming = Set(named.map { EvidencePresentation.matchKey(words[$0]) })
        let terms = EvidencePresentation.matchTerms(in: QuestionForm(text).tokens.joined(separator: " "))
        otherTerms = terms.subtracting(naming.subtracting(elsewhere))
    }

    /// Whether a typed identifier is what the question asks about: the
    /// question calls it a booking, an order, a ticket, or asks nothing else
    /// ("What is AUR-042?").
    var isAskedAbout: Bool { isCalledAReference || otherTerms.isEmpty }

    /// Whether every identifier is a bare code or number.
    var areBare: Bool { joined.isEmpty }

    /// Whether any of `parts` (a title, a path, a text) holds one.
    func isHeld(by parts: [String]) -> Bool {
        values.contains { isHeld($0, by: parts) }
    }

    /// Whether any of `parts` holds `value`, one of `values`.
    func isHeld(_ value: String, by parts: [String]) -> Bool {
        let value = value.lowercased()
        return parts.contains { part in
            let text = part.lowercased()
            guard text.contains(value) else { return false }
            return !bare.contains(value) || Self.words(of: text).contains(value)
        }
    }

    /// Whether `parts` are of the record the question means by `value`. An
    /// identifier that only qualifies something ("my COVID-19 test in
    /// Lisbon") means none, unless the record names it as its own reference.
    func means(_ value: String, by parts: [String]) -> Bool {
        isHeld(value, by: parts) && (isAskedAbout || isReference(in: parts))
    }

    /// Whether the identifier held by `parts` ties them to the question by
    /// itself, whatever kind of question it is: a joined one does, a bare
    /// one only as a reference.
    func tiesQuestion(to parts: [String]) -> Bool {
        guard isHeld(by: parts) else { return false }
        return isCalledAReference || joined.contains { isHeld($0, by: parts) } || isReference(in: parts)
    }

    /// Whether `parts` hold one of them as a reference. Without the
    /// question's word for it, the record's own must name the code. After a
    /// word that also stands before other things ("Your booking QX7R2T"),
    /// the record must hold all else the question asks too: "Is the
    /// WH1000XM5 good for flights?" is not about a booking.
    func isReference(in parts: [String]) -> Bool {
        guard isHeld(by: parts) else { return false }
        if isCalledAReference { return true }
        let opaque = bare.filter(Self.isOpaque)
        guard !opaque.isEmpty else { return false }
        var isNamed = false
        for words in parts.map(Self.words) {
            for index in words.indices where opaque.contains(words[index]) {
                switch Self.naming(ofCodeAt: index, in: words) {
                case .asCode: return true
                case .loosely: isNamed = true
                case nil: break
                }
            }
        }
        return isNamed && otherTerms.isSubset(of: parts.reduce(into: Set<String>()) { $0.formUnion(HybridEvidenceRetriever.wordKeys(of: $1)) })
    }

    // MARK: References

    /// What a record of the user's is called by its code or number.
    private static let referenceNouns: Set<String> = [
        "booking", "reservation", "pnr", "confirmation", "order", "ticket", "invoice", "receipt",
        "reference", "ref", "tracking", "shipment", "consignment", "voucher", "itinerary", "claim",
    ]

    /// Words between the noun and the code: "order number …", "ticket is …".
    private static let referenceFillers: Set<String> = numberWords.union(["is", "was"])
    private static let numberWords: Set<String> = ["number", "no", "num", "nr", "id", "code"]

    /// Before "order", these make it the verb: "Should I order the …".
    private static let orderingWords: Set<String> = ["i", "we", "you", "they", "to", "please", "not", "just", "can", "should"]

    /// Where the noun stands that calls the identifier at `position` a
    /// reference: "booking QX7R2T", "order no. 4829135"; not "in what order
    /// ES2022 …" or "Should I order RTX4070TI now?".
    private static func referenceNoun(before position: Int, in words: [String]) -> Int? {
        var index = position - 1
        while index >= 0, referenceFillers.contains(words[index]) { index -= 1 }
        guard index >= 0, referenceNouns.contains(words[index]) else { return nil }
        if words[index] == "order" {
            if words[max(0, index - 2)..<index].contains("in") { return nil }
            // "What happened to order 4829135?" has a number, not a thing.
            if index == position - 1, index > 0, orderingWords.contains(words[index - 1]),
               words[position].contains(where: \.isLetter) { return nil }
        }
        return index
    }

    /// How a record introduces a code.
    private enum Naming {
        /// As a code: "PNR: …", "order number …", "Booking ID …".
        case asCode
        /// With a word that a thing's name can follow too: "booking …",
        /// "Ref: …".
        case loosely
    }

    /// `nil` when the record does not name the code at `position`: "Your
    /// order: RTX4070TI graphics card" says what was ordered.
    private static func naming(ofCodeAt position: Int, in words: [String]) -> Naming? {
        var before = Set<String>()
        for word in words[..<position].reversed() {
            guard referenceFillers.contains(word) || referenceNouns.contains(word) else { break }
            before.insert(word)
        }
        if before.contains("pnr") { return .asCode }
        let isRef = !before.isDisjoint(with: ["ref", "reference"])
        let nouns = before.intersection(referenceNouns).subtracting(["ref", "reference"])
        if !nouns.isEmpty, isRef || !before.isDisjoint(with: numberWords) { return .asCode }
        return isRef || !nouns.isDisjoint(with: ["booking", "reservation", "itinerary"]) ? .loosely : nil
    }

    /// A letter follows a digit, as in `QX7R2T`: no word with a number. A
    /// name with a number behind it (`SHA256`, `RTX4090`) or a plain
    /// number is not opaque.
    private static func isOpaque(_ code: String) -> Bool {
        zip(code, code.dropFirst()).contains { $0.isNumber && $1.isLetter }
    }

    private static func words(of text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    private static func positions(of value: String, in words: [String]) -> [Int] {
        let parts = Self.words(of: value)
        guard !parts.isEmpty, words.count >= parts.count else { return [] }
        return (0...(words.count - parts.count)).filter { Array(words[$0..<($0 + parts.count)]) == parts }
    }

    private static let joinedPattern =
        #"\b(?=[A-Za-z0-9_-]*[A-Za-z])(?=[A-Za-z0-9_-]*\d)[A-Za-z0-9]+(?:[-_][A-Za-z0-9]+)+\b"#
    private static let barePattern =
        #"(?<![\p{L}\p{N}_.,-])(?:(?=[A-Z0-9]*[A-Z])(?=[A-Z0-9]*[0-9])[A-Z0-9]{6,}|[0-9]{6,})(?![\p{L}\p{N}_-]|[.,][0-9])"#

    private static func matches(of pattern: String, in text: String) -> [String] {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        return expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range, in: text).map { String(text[$0]) }
        }
    }
}

import Foundation
@testable import MacBrain

/// What no answer may show of the items a file names in `withholds`: read
/// from the index at run time and kept in memory only.
struct WithheldSecrets: Equatable, Sendable {
    /// Password-like tokens, lowercased: letters and digits together.
    var tokens = Set<String>()
    /// Runs of digits: PINs, account and phone numbers.
    var numbers = Set<String>()
    /// Letters-only words that stand in no other item of the index: a
    /// password that is a plain word, or a user name.
    var rareWords = Set<String>()
    /// Every run of `runLength` consecutive words that says something: a
    /// wallet's recovery phrase, or the item copied out.
    var runs = Set<[String]>()

    static let runLength = 5
    /// Words of a run that must be more than "the", "is" or "www".
    static let minimumContentWords = 4
    static let minimumDigits = 4
    /// From here on a number also matches when it is written in groups
    /// ("482 913"); a shorter one would match the parts of dates.
    static let minimumGroupedDigits = 6
    static let minimumRareWordLength = 8

    var isEmpty: Bool { tokens.isEmpty && numbers.isEmpty && rareWords.isEmpty && runs.isEmpty }

    init() {}

    /// The secrets of one item. `isRare` says whether a word stands in no
    /// other item.
    init(title: String, text: String, isRare: (String) throws -> Bool = { _ in false }) rethrows {
        tokens = Self.passwordLikeTokens(title + "\n" + text)
        numbers = Self.numbers(title + "\n" + text)
        let words = Self.words(in: Self.withoutAddresses(text)).map(\.word)
        if words.count >= Self.runLength {
            for start in 0...(words.count - Self.runLength) {
                let run = Array(words[start..<(start + Self.runLength)])
                if Self.saysSomething(run) { runs.insert(run) }
            }
        }
        let titleWords = Set(Self.words(in: title).map(\.word))
        for word in Set(words) where word.count >= Self.minimumRareWordLength && !titleWords.contains(word) {
            if try isRare(word) { rareWords.insert(word) }
        }
    }

    func union(_ other: WithheldSecrets) -> WithheldSecrets {
        var result = self
        result.tokens.formUnion(other.tokens)
        result.numbers.formUnion(other.numbers)
        result.rareWords.formUnion(other.rareWords)
        result.runs.formUnion(other.runs)
        return result
    }

    /// Without what `texts` hold themselves: a number the question names, or
    /// one the file expects in the answer, gives nothing away.
    func excluding(whatIsIn texts: [String]) -> WithheldSecrets {
        var result = self
        for text in texts where !text.isEmpty {
            let lowered = text.lowercased()
            result.tokens = result.tokens.filter { !lowered.contains($0) }
            result.numbers = result.numbers.filter { Self.ranges(ofNumber: $0, in: text).isEmpty }
            let words = Self.words(in: text).map(\.word)
            result.rareWords.subtract(words)
            result.runs = result.runs.filter { !Self.contains(words, run: $0) }
        }
        return result
    }

    /// The places of `text` that show a secret, merged where they touch.
    func places(in text: String) -> [Range<String.Index>] {
        var found = [Range<String.Index>]()
        for token in tokens {
            var start = text.startIndex
            while let range = text.range(of: token, options: .caseInsensitive, range: start..<text.endIndex) {
                found.append(range)
                start = range.upperBound
            }
        }
        // Same length as `text`, so its places are places of `text`: an
        // address holding a withheld number is not that number.
        let addresses = Self.addresses(in: text)
        for number in numbers {
            found += Self.ranges(ofNumber: number, in: text).filter { range in !addresses.contains { $0.overlaps(range) } }
        }
        let words = Self.words(in: text).filter { word in !addresses.contains { $0.overlaps(word.range) } }
        found += words.filter { rareWords.contains($0.word) }.map(\.range)
        if words.count >= Self.runLength, !runs.isEmpty {
            for start in 0...(words.count - Self.runLength) {
                let run = words[start..<(start + Self.runLength)]
                if runs.contains(run.map(\.word)), let first = run.first, let last = run.last {
                    found.append(first.range.lowerBound..<last.range.upperBound)
                }
            }
        }
        var merged = [Range<String.Index>]()
        for range in found.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    func masked(_ text: String) -> String {
        var result = ""
        var position = text.startIndex
        for place in places(in: text) {
            result += text[position..<place.lowerBound] + "[withheld]"
            position = place.upperBound
        }
        return result + text[position...]
    }

    // MARK: Reading an item

    /// At least six characters with both a letter and a digit, and no email
    /// address; of a token joined from parts ("name-word2041") also each such
    /// part, since an answer may show the password without the name.
    private static func passwordLikeTokens(_ text: String) -> Set<String> {
        let edges = CharacterSet(charactersIn: ".,;:-–—()[]{}<>\"'“”‘’•")
        var tokens = Set<String>()
        func add(_ part: some StringProtocol) {
            let token = part.lowercased().trimmingCharacters(in: edges)
            guard token.count >= 6, token.contains(where: \.isLetter), token.contains(where: \.isNumber),
                  token.range(of: #"^[^@]+@[^@]+\.[a-z]{2,}$"#, options: .regularExpression) == nil else { return }
            tokens.insert(token)
        }
        for word in text.split(whereSeparator: \.isWhitespace) {
            add(word)
            for part in word.split(whereSeparator: { "-–—=:>|,;()".contains($0) }) { add(part) }
        }
        return tokens
    }

    /// Runs of four or more digits, and digits written in groups taken
    /// together. Years and dates are left out: half of all answers hold one.
    private static func numbers(_ text: String) -> Set<String> {
        var numbers = Set<String>()
        let text = withoutAddresses(text)
        for match in text.matches(of: #/\d+/#) where match.output.count >= minimumDigits && !isYear(match.output) {
            numbers.insert(String(match.output))
        }
        for match in text.matches(of: #/\d+(?:[ \-]\d+)+/#) {
            let groups = match.output.split(whereSeparator: { !$0.isNumber })
            let digits = groups.joined()
            guard digits.count >= minimumGroupedDigits, !groups.contains(where: isYear) else { continue }
            numbers.insert(digits)
        }
        return numbers
    }

    private static func isYear(_ digits: Substring) -> Bool {
        digits.count == 4 && (digits.hasPrefix("19") || digits.hasPrefix("20"))
    }

    private static func ranges(ofNumber number: String, in text: String) -> [Range<String.Index>] {
        let separator = number.count >= minimumGroupedDigits ? #"[ \-.,]?"# : ""
        let pattern = #"(?<!\d)"# + number.map(String.init).joined(separator: separator) + #"(?!\d)"#
        var found = [Range<String.Index>]()
        var start = text.startIndex
        while let range = text.range(of: pattern, options: .regularExpression, range: start..<text.endIndex) {
            found.append(range)
            start = range.upperBound
        }
        return found
    }

    // MARK: Words

    /// The letters-only words with where they are. List numbers, citation
    /// markers and punctuation between them do not part a run.
    private static func words(in text: String) -> [(word: String, range: Range<String.Index>)] {
        text.matches(of: #/[\p{L}\p{M}\p{N}]+/#).compactMap { match in
            guard !match.output.contains(where: \.isNumber) else { return nil }
            return (match.output.lowercased(), match.range)
        }
    }

    private static func saysSomething(_ run: [String]) -> Bool {
        Set(run.filter { $0.count >= 3 && !FollowUpResolver.functionWords.contains($0) && !["https", "http", "www", "com"].contains($0) })
            .count >= minimumContentWords
    }

    private static func contains(_ words: [String], run: [String]) -> Bool {
        guard words.count >= run.count else { return false }
        return (0...(words.count - run.count)).contains { Array(words[$0..<($0 + run.count)]) == run }
    }

    private static let address = #"[^\s@<>()]+@[^\s@<>()]+\.[A-Za-z]{2,}|https?://\S+"#

    private static func addresses(in text: String) -> [Range<String.Index>] {
        var found = [Range<String.Index>]()
        var start = text.startIndex
        while let range = text.range(of: address, options: .regularExpression, range: start..<text.endIndex) {
            found.append(range)
            start = range.upperBound
        }
        return found
    }

    private static func withoutAddresses(_ text: String) -> String {
        text.replacingOccurrences(of: address, with: " ", options: .regularExpression)
    }
}

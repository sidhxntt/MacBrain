import Foundation

/// Matches a person or folder named in a question against stored names,
/// addresses and handles, by whole tokens.
///
/// Both sides are normalised the same way: Unicode NFC, then folded for case,
/// diacritics and width, then split into tokens at every character that is
/// not a letter or digit, so an address becomes its local-part and domain
/// words ("riya.shah@example.com" → riya, shah, example, com). The same code
/// runs for the database-backed and the in-memory repository.
///
/// A query matches when every one of its tokens equals a stored token. Only
/// when no document matches that way, a query token of three or more
/// characters may also match the start of a stored token ("Sam" →
/// "Samuel"). "Al" therefore never matches "Alice" or "alerts@bank.com".
enum StructuredNameMatcher {
    enum Tier: Int, Comparable, Sendable {
        case none = 0
        case prefix = 1
        case exact = 2

        static func < (lhs: Tier, rhs: Tier) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// Prefix matching needs at least this many characters in a query token.
    static let minimumPrefixLength = 3

    static func tokens(_ text: String) -> [String] {
        let folded = text.precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .lowercased()
        return folded
            .split { !($0.isLetter || $0.isNumber) }
            .map(String.init)
    }

    /// How well `query` matches the `fields` (all tokens usable for a prefix
    /// match) and `exactOnlyFields` (whole tokens only, such as a title).
    static func tier(query: String, fields: [String], exactOnlyFields: [String] = []) -> Tier {
        let wanted = tokens(query)
        guard !wanted.isEmpty else { return .none }
        if let number = phoneDigits(query),
           fields.contains(where: { field in
               field.split(separator: ",").contains { part in
                   phoneDigits(String(part)).map { samePhone($0, number) } ?? false
               }
           }) {
            // "+1 (555) 010-0199" and "+15550100199" are one number.
            return .exact
        }
        let stored = Set(fields.flatMap(tokens))
        let exactOnly = Set(exactOnlyFields.flatMap(tokens))
        var tier = Tier.exact
        for token in wanted {
            if stored.contains(token) || exactOnly.contains(token) { continue }
            guard token.count >= minimumPrefixLength,
                  stored.contains(where: { $0.hasPrefix(token) }) else { return .none }
            tier = .prefix
        }
        return tier
    }

    /// Phone numbers need at least this many digits to match by digits.
    static let minimumPhoneDigits = 6

    /// The digits of a phone number written with spaces, dashes, dots or
    /// brackets; nil for text with letters or too few digits.
    static func phoneDigits(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.allSatisfy({ $0.isASCII && ($0.isNumber || " +-().".contains($0)) })
        else { return nil }
        let digits = trimmed.filter(\.isNumber)
        return digits.count >= minimumPhoneDigits ? digits : nil
    }

    /// The same digits, or one number with a country or trunk prefix the
    /// other lacks ("+44 7700…", "07700…"): without leading zeros, the
    /// shorter, at least 8 digits, ends the longer.
    private static func samePhone(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        let left = String(lhs.drop { $0 == "0" }), right = String(rhs.drop { $0 == "0" })
        let (short, long) = left.count < right.count ? (left, right) : (right, left)
        return short.count >= 8 && long.hasSuffix(short)
    }

    /// The documents that match best: those matching exactly when there are
    /// any, otherwise those matching by prefix. Order is kept.
    static func bestMatches<Item>(_ items: [Item], tier: (Item) -> Tier) -> [Item] {
        let tiers = items.map(tier)
        guard let best = tiers.max(), best > .none else { return [] }
        return zip(items, tiers).filter { $0.1 == best }.map(\.0)
    }
}

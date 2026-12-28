import Foundation

/// Estimates how many tokens the chat model spends on a text, from the kind of
/// characters in it rather than their number.
///
/// A flat characters-per-token ratio is wrong by about three times for common
/// content: qwen3 spends one token on every digit, and about one on every
/// UTF-8 byte pair of Indic text. Measured on qwen3:8b with 1,200-character
/// samples (characters per token): English prose 5.9, Swift code 4.0, URLs
/// with hashes 1.9, Chinese 1.8, base64 1.3, a table of dates, amounts and
/// phone numbers 1.17, UUIDs 1.13, Hindi (Devanagari) 1.08, Telugu and
/// Gujarati 0.7, Romanized Hindi 2.75.
///
/// The rule, counted on Unicode scalars:
///
/// - a run of lowercase ASCII letters: one token per 2.5 letters, at least
///   one; per 1.6 letters when fewer than a quarter of them are vowels
///   (identifiers, consonant clusters, gibberish);
/// - a run of uppercase ASCII letters: one token per 2 letters, at least one;
/// - an ASCII digit, punctuation mark, symbol, newline or tab: one token, and
///   one more for a single space before it (`+91 98765 43210`);
/// - a space before a letter: nothing (it joins the word); spaces running on:
///   one token per 8;
/// - Bengali through Sinhala (U+0980–U+0DFF): one token per 1.8 UTF-8 bytes;
/// - a combining accent: 1.5 tokens; a zero-width joiner, variation selector
///   or skin-tone modifier: one; any other scalar outside the Basic
///   Multilingual Plane (emoji): two;
/// - anything else: one token per 2.8 UTF-8 bytes.
///
/// Against 36 measured samples the estimate is between 0.96 and 2.3 times the
/// real count: close for digits, identifiers, Indic text and Romanized Hindi,
/// generous for English, code and Chinese. `PromptBudgetPolicy.headroomTokens`
/// covers the 5% it can fall short; runs of spaces, dots or newlines are
/// over-counted many times.
enum PromptTokenEstimator {
    static let lowercaseLettersPerToken = 2.5
    static let sparseLowercaseLettersPerToken = 1.6
    static let uppercaseLettersPerToken = 2.0
    static let spacesPerToken = 8.0
    static let indicBytesPerToken = 1.8
    static let combiningMarkTokens = 1.5
    static let astralScalarTokens = 2.0
    static let nonASCIIBytesPerToken = 2.8

    static func tokens(in text: some StringProtocol) -> Int {
        var total = 0.0
        var lowercaseRun = 0
        var vowels = 0
        var uppercaseRun = 0
        var spaceRun = 0
        var otherBytes = 0

        func endRuns() {
            if lowercaseRun > 0 {
                let rate = vowels * 4 >= lowercaseRun
                    ? lowercaseLettersPerToken
                    : sparseLowercaseLettersPerToken
                total += max(1, Double(lowercaseRun) / rate)
                lowercaseRun = 0
                vowels = 0
            }
            if uppercaseRun > 0 {
                total += max(1, Double(uppercaseRun) / uppercaseLettersPerToken)
                uppercaseRun = 0
            }
            if spaceRun > 1 {
                total += Double(spaceRun - 1) / spacesPerToken
            }
            spaceRun = 0
        }

        for scalar in text.unicodeScalars {
            let value = scalar.value
            switch value {
            case 0x61...0x7A:
                if uppercaseRun > 0 || spaceRun > 0 { endRuns() }
                lowercaseRun += 1
                if Self.vowels.contains(value) { vowels += 1 }
            case 0x41...0x5A:
                if lowercaseRun > 0 || spaceRun > 0 { endRuns() }
                uppercaseRun += 1
            case 0x20:
                if lowercaseRun > 0 || uppercaseRun > 0 { endRuns() }
                spaceRun += 1
            case 0..<0x80:
                // A lone space does not join a digit or punctuation mark.
                if spaceRun == 1 { total += 1 }
                endRuns()
                total += 1
            case 0x0980...0x0DFF:
                endRuns()
                total += Double(UTF8.width(scalar)) / indicBytesPerToken
            case 0x0300...0x036F:
                endRuns()
                total += combiningMarkTokens
            case 0x200D, 0xFE0F, 0x1F3FB...0x1F3FF:
                endRuns()
                total += 1
            case 0x10000...:
                endRuns()
                total += astralScalarTokens
            default:
                endRuns()
                otherBytes += UTF8.width(scalar)
            }
        }
        endRuns()
        total += Double(otherBytes) / nonASCIIBytesPerToken
        return Int(total.rounded(.up))
    }

    private static let vowels: Set<UInt32> = [0x61, 0x65, 0x69, 0x6F, 0x75]

    /// A beginning of `text` estimated at no more than `maximum` tokens, the
    /// longest one wherever the estimate grows with the text (a vowel can
    /// lower a letter run's cost, so not everywhere). Never splits a
    /// character.
    static func prefix(of text: String, maximumTokens maximum: Int) -> String {
        guard maximum > 0 else { return "" }
        guard tokens(in: text) > maximum else { return text }
        // Bisection over character counts; `low` always fits.
        var low = 0
        var high = text.count
        while low < high {
            let middle = (low + high + 1) / 2
            if tokens(in: text.prefix(middle)) <= maximum {
                low = middle
            } else {
                high = middle - 1
            }
        }
        return String(text.prefix(low))
    }
}

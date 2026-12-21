import Foundation

/// Estimates how many tokens the chat model spends on a text, from the kind of
/// characters in it rather than their number.
///
/// A flat characters-per-token ratio is wrong by about three times for common
/// content: qwen3 spends one token on every digit, and about one on every
/// UTF-8 byte pair of non-Latin text. Measured on qwen3:8b with 1,200-character
/// samples (characters per token): English prose 5.9, Swift code 4.0, URLs
/// with hashes 1.9, Chinese 1.8, base64 1.3, a table of dates, amounts and
/// phone numbers 1.17, UUIDs 1.13, Hindi (Devanagari) 1.08.
///
/// The rule, counted on Unicode scalars:
///
/// - a run of lowercase ASCII letters: one token per 4 letters, at least one;
/// - a run of uppercase ASCII letters: one token per 2 letters, at least one;
/// - an ASCII digit, punctuation mark, symbol, newline or tab: one token;
/// - a space: nothing when it is the only one (it joins the next word),
///   one token per 8 when spaces run on;
/// - anything else: one token per 2.8 UTF-8 bytes.
///
/// Against the measured samples the estimate is between 0.95 and 1.94 times
/// the real count: close for digits, identifiers and Indic text, generous for
/// prose, code and Chinese. `PromptBudgetPolicy.headroomTokens` covers the 5%
/// it can fall short.
enum PromptTokenEstimator {
    static let lowercaseLettersPerToken = 4.0
    static let uppercaseLettersPerToken = 2.0
    static let spacesPerToken = 8.0
    static let nonASCIIBytesPerToken = 2.8

    static func tokens(in text: some StringProtocol) -> Int {
        var total = 0.0
        var lowercaseRun = 0
        var uppercaseRun = 0
        var spaceRun = 0
        var nonASCIIBytes = 0

        func endRuns() {
            if lowercaseRun > 0 {
                total += max(1, Double(lowercaseRun) / lowercaseLettersPerToken)
                lowercaseRun = 0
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
            switch scalar.value {
            case 0x61...0x7A:
                if uppercaseRun > 0 || spaceRun > 0 { endRuns() }
                lowercaseRun += 1
            case 0x41...0x5A:
                if lowercaseRun > 0 || spaceRun > 0 { endRuns() }
                uppercaseRun += 1
            case 0x20:
                if lowercaseRun > 0 || uppercaseRun > 0 { endRuns() }
                spaceRun += 1
            case 0..<0x80:
                endRuns()
                total += 1
            default:
                endRuns()
                nonASCIIBytes += UTF8.width(scalar)
            }
        }
        endRuns()
        total += Double(nonASCIIBytes) / nonASCIIBytesPerToken
        return Int(total.rounded(.up))
    }

    /// The longest beginning of `text` estimated at no more than `maximum`
    /// tokens. Never splits a character.
    static func prefix(of text: String, maximumTokens maximum: Int) -> String {
        guard maximum > 0 else { return "" }
        guard tokens(in: text) > maximum else { return text }
        // The estimate grows with every character, so the cut is found by
        // bisection over character counts.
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

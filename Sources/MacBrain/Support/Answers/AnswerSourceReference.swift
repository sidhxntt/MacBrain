import Foundation

/// A source's number inside answer text, written as a Markdown link so it
/// flows with the text and can be clicked.
enum AnswerSourceReference {
    static let scheme = "macbrain-source"
    /// A narrow space no line breaks at: a number stays with its word.
    static let space = "\u{202F}"

    static func markdown(for numbers: [Int]) -> String {
        numbers.map { "[\($0)](\(scheme):\($0))" }.joined(separator: space)
    }

    static func number(in url: URL) -> Int? {
        guard url.scheme == scheme else { return nil }
        return Int(url.absoluteString.dropFirst(scheme.count + 1))
    }
}

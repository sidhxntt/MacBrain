import Foundation

/// Invisible characters in text from the user's sources. Between two letters
/// they show nothing, but they keep a rule from finding a word.
enum HiddenCharacters {
    /// `text` without the characters that only serve to hide something
    /// (tags, bidirectional overrides, zero-width spaces). Joiners and
    /// variation selectors, which Indic scripts, Persian and emoji need, go
    /// only where they stand between ASCII characters and do nothing.
    static func removed(from text: String) -> String {
        guard text.unicodeScalars.contains(where: \.properties.isDefaultIgnorableCodePoint) else { return text }
        var result = String.UnicodeScalarView()
        var joiners = String.UnicodeScalarView()
        for scalar in text.unicodeScalars where !isHiding(scalar) {
            if scalar.properties.isDefaultIgnorableCodePoint {
                joiners.append(scalar)
                continue
            }
            if !joiners.isEmpty {
                if !(scalar.isASCII && result.last?.isASCII ?? true) { result += joiners }
                joiners.removeAll()
            }
            result.append(scalar)
        }
        if result.last?.isASCII == false { result += joiners }
        return String(result)
    }

    private static func isHiding(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00AD, 0x200B, 0x200E, 0x200F, 0x202A...0x202E, 0x2060...0x2064, 0x2066...0x2069, 0xFEFF, 0xE0000...0xE007F:
            true
        default:
            false
        }
    }
}

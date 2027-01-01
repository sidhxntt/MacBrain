/// Rewrites what a prompt's reader could take for a delimiter: a line that
/// opens or closes a source block, and a chat-template token.
///
/// The text can come from anyone, so this is a hand-written scan and not a
/// pattern: an accent, a joiner or a space may stand between any two parts of
/// a delimiter, and a pattern that allows for that takes time that grows with
/// the square of a long run of them. Here a run is passed over once per word
/// or bracket before it, whatever its length; `reads` counts the steps, so a
/// test can hold the scan to that without a clock.
///
/// It compares Unicode scalars, never `Character`s: the model reads bytes,
/// and a joiner or an accent after `>` makes one `Character` of the two that
/// no longer equals `>`.
struct PromptDelimiterScanner {
    /// How often a scalar was looked at.
    private(set) var reads = 0
    private var scalars: [Unicode.Scalar]
    private var isChanged = false

    /// `text` in which no block line and no chat-template token is left.
    static func neutralized(_ text: String) -> String {
        var scanner = PromptDelimiterScanner(text)
        return scanner.neutralize() ?? text
    }

    init(_ text: String) {
        scalars = Array(text.unicodeScalars)
    }

    /// The rewritten text, or `nil` when there was nothing to rewrite.
    mutating func neutralize() -> String? {
        quoteBlockLines()
        openTemplateTokens()
        return isChanged ? String(String.UnicodeScalarView(scalars)) : nil
    }

    // MARK: Block lines

    /// Puts "quoted" between `BEGIN` or `END` and `SOURCE`: in capitals
    /// whatever follows, in any case before a bracket.
    private mutating func quoteBlockLines() {
        var result = [Unicode.Scalar]()
        var copied = 0
        var index = 0
        while index < scalars.count {
            guard let wordEnd = end(of: Self.begin, at: index) ?? end(of: Self.end, at: index) else {
                index += 1
                continue
            }
            var sourceStart = wordEnd
            var isIdentifierJoin = true
            while let scalar = read(sourceStart), scalar == "_" || scalar == "-" || scalar == "*" || Self.isFiller(scalar) {
                if scalar != "_", scalar != "-" { isIdentifierJoin = false }
                sourceStart += 1
            }
            guard let sourceEnd = end(of: Self.source, at: sourceStart) else {
                index = sourceStart
                continue
            }
            let isCapitals = scalars[sourceStart..<sourceEnd].elementsEqual(Self.capitalSource)
            // `BACKEND_SOURCE_DIR` is a name, and holds no delimiter's bytes.
            let isName = isIdentifierJoin && (isNamePart(index - 1) || isNamePart(sourceEnd))
            if !isName, isCapitals || isBracketNext(from: sourceEnd) {
                result += scalars[copied..<wordEnd]
                result += Self.quoted
                copied = sourceStart
            }
            index = sourceEnd
        }
        guard copied > 0 else { return }
        scalars = result + scalars[copied...]
        isChanged = true
    }

    private mutating func isBracketNext(from start: Int) -> Bool {
        var index = start
        while let scalar = read(index), scalar == "*" || scalar == ":" || Self.isFiller(scalar) { index += 1 }
        return read(index) == "[" || read(index) == "("
    }

    private mutating func isNamePart(_ index: Int) -> Bool {
        guard let scalar = read(index), scalar.isASCII else { return false }
        return scalar == "_" || scalar.properties.isAlphabetic || scalar.properties.numericType != nil
    }

    // MARK: Chat-template tokens

    /// Turns the angle brackets of `<|…|>`, `<think>`, `</system>` and the
    /// like into parentheses.
    private mutating func openTemplateTokens() {
        var index = 0
        while index < scalars.count {
            guard read(index) == "<", let close = endOfPipeToken(at: index) ?? endOfNamedToken(at: index) else {
                index += 1
                continue
            }
            scalars[index] = "("
            scalars[close] = ")"
            isChanged = true
            index = close + 1
        }
    }

    /// The place of the `>` that closes `<|name|>`.
    private mutating func endOfPipeToken(at start: Int) -> Int? {
        let pipe = skippingFiller(from: start + 1)
        guard read(pipe) == "|" else { return nil }
        for index in (pipe + 1)...(pipe + 1 + Self.maximumTokenName) {
            switch read(index) {
            case "|":
                let close = skippingFiller(from: index + 1)
                return read(close) == ">" ? close : nil
            case nil, "\n", "<", ">":
                return nil
            default:
                continue
            }
        }
        return nil
    }

    /// The place of the `>` that closes `<name>` or `</name>`.
    private mutating func endOfNamedToken(at start: Int) -> Int? {
        var index = skippingFiller(from: start + 1)
        if read(index) == "/" { index = skippingFiller(from: index + 1) }
        for name in Self.tokenNames {
            guard let nameEnd = end(of: name, at: index) else { continue }
            let close = skippingFiller(from: nameEnd)
            return read(close) == ">" ? close : nil
        }
        return nil
    }

    private static let maximumTokenName = 40

    // MARK: Reading

    private mutating func read(_ index: Int) -> Unicode.Scalar? {
        guard scalars.indices.contains(index) else { return nil }
        reads += 1
        return scalars[index]
    }

    /// Where `word`, given in lower case, ends when it stands at `start` in
    /// any case.
    private mutating func end(of word: [Unicode.Scalar], at start: Int) -> Int? {
        for (offset, letter) in word.enumerated() {
            guard let scalar = read(start + offset) else { return nil }
            let isCapital = ("A"..."Z").contains(scalar)
            guard (isCapital ? scalar.value + 32 : scalar.value) == letter.value else { return nil }
        }
        return start + word.count
    }

    private mutating func skippingFiller(from start: Int) -> Int {
        var index = start
        while let scalar = read(index), Self.isFiller(scalar) { index += 1 }
        return index
    }

    /// White space, and the accents and invisible characters that may stand
    /// between the parts of a delimiter without hiding it from the model.
    private static func isFiller(_ scalar: Unicode.Scalar) -> Bool {
        let properties = scalar.properties
        if properties.isWhitespace { return true }
        guard !scalar.isASCII else { return false }
        switch properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: return true
        default: return properties.isDefaultIgnorableCodePoint
        }
    }

    private static let begin = Array("begin".unicodeScalars)
    private static let end = Array("end".unicodeScalars)
    private static let source = Array("source".unicodeScalars)
    private static let capitalSource = Array("SOURCE".unicodeScalars)
    private static let quoted = Array(" quoted ".unicodeScalars)
    private static let tokenNames = ["think", "system", "tool_call", "tool_response"].map { Array($0.unicodeScalars) }
}

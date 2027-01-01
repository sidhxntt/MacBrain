import Foundation

/// What a citation marker is to the text around it. Whether it is a word of
/// its sentence ("The deadline in [S1] is Friday") or a reference behind one
/// ("The deck [S1] is due") cannot be told from the wording in general, so
/// this does not try: a marker is left out only where a statement is over
/// or a new one begins. Everywhere else the source is named in brackets,
/// which reads as either.
enum CitationPlace {
    /// Behind a finished statement, or before one: it can be left out.
    case reference
    /// The object of "according to" and the like: the name is a plain word.
    case object
    /// Anywhere else.
    case unclear

    private static let objectSlot = expression(
        #"\b(?:(?:mentioned|found|listed|noted|described|stated|recorded|shown|given|named|detailed|written|"#
            + #"referenced|cited|included|contained|documented) (?:in|by)|according to|based on|taken from|refer to|"#
            + #"sources?:)\s*$|\n\s*(?:in|from|(?:as )?per)\s+$"#
    )
    /// Words a statement does not end with, or that ask for an object. A
    /// word too many here only puts a name where none was needed.
    private static let unfinished = expression(
        #"(?<![\p{L}\p{N}'’-])(?:the|this|that|these|those|its|your|my|"#
            + "in|on|at|by|to|of|off|for|from|with|within|without|into|onto|upon|about|per|via|as|than|like|unlike|under|"
            + "over|above|below|beneath|behind|beside|besides|between|among|across|against|along|around|through|"
            + "throughout|toward|towards|until|till|since|before|after|during|beyond|inside|outside|near|versus|vs|except|"
            + "given|using|including|regarding|concerning|considering|following|quoting|citing|reading|checking|"
            + "and|or|nor|but|if|while|whereas|because|although|though|when|where|which|who|whose|what|how|"
            + "either|neither|both|not|only|just|also|namely|see|check|read|open|"
            + "am|is|are|was|were|be|been|being|has|have|had|does|do|did|can|could|will|would|shall|should|may|might|must|"
            + "sources?|says?|said|cites?|quotes?|quoted|mentions?|contains?|includes?|contradicts?|contradicted|match|"
            + "matches|matched|supports?|supported|confirms?|confirmed|references?|refers|describes?|shows?|states?|"
            + #"follows|gives?|indicates?|replaces?|updates|supersedes?|repeats?)$"#
    )
    /// The rest of the line after a marker closes a statement.
    private static let closing = expression(
        #"^[*_]*(?:[)\]}"”]|['’](?!\p{L})|\s*$|\s*[.!?;:|।。！？؟](?!\w))"#
    )
    private static let fullStop = expression(#"^[*_]*\s*(?:$|[.!?|)\]}"”।。！？؟]|['’](?!\p{L}))"#)
    private static let newText = expression(#"^\s*[*_"“‘'`]*[\p{Lu}\p{N}$€£₹]"#)
    private static let newTextAfterLabel = expression(#"^\s*(?:[:–—-]\s+)?[*_"“‘'`]*[\p{Lu}\p{N}$€£₹]"#)
    /// The end of a sentence or a table cell, or the start of a line.
    private static let ended = expression(
        #"(?:[.!?…:;|।。！？؟][)\]"”’'*_]*|\n\s*(?:(?:[-*+•>]|\d{1,3}[.)]|#{1,6})\s+)*[*_]*)\s*$"#
    )

    /// - Parameters:
    ///   - before: The end of the text up to the marker, blanks included,
    ///     with a line break where the text starts.
    ///   - rest: The text after it, to the end of the line.
    static func of(after before: String, before rest: String) -> CitationPlace {
        if matches(objectSlot, before) { return .object }
        if matches(newText, rest), matches(ended, before) { return .reference }
        // On a line of its own only a full stop, or nothing, belongs to the
        // text above: "[S1]: is due Friday" does not.
        let opensLine = before.reversed().prefix(while: \.isWhitespace).contains(where: \.isNewline)
        guard matches(opensLine ? fullStop : closing, rest) else { return .unclear }
        let written = before.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = written.trimmingCharacters(in: CharacterSet(charactersIn: "*_ "))
        // Nothing but markers so far: they are all there is to show.
        guard let last = text.last else { return .unclear }
        // An opening quote or bracket directly before the marker.
        if before.last?.isWhitespace == false, "\"“‘'([{<".contains(last) { return .unclear }
        if ":;–—-/&+=([{<|".contains(last) { return .unclear }
        // The comma goes with the marker, so it must be the last thing.
        if last == "," { return written.last == "," && matches(fullStop, rest) ? .reference : .unclear }
        // "Acme Inc. [S1]: due Friday" would keep both marks.
        if ".!?…।。！？؟".contains(last), !matches(fullStop, rest) { return .unclear }
        return matches(unfinished, text) ? .unclear : .reference
    }

    /// Whether `rest`, which follows a marker, starts a text of its own that
    /// is whole without it. Only a capital or a number shows that: "[S1] do
    /// the laundry" and "[S1] says hi" look the same.
    static func startsNewText(_ rest: String, afterLabel: Bool = false) -> Bool {
        matches(afterLabel ? newTextAfterLabel : newText, rest)
    }

    static func isClosing(_ rest: String) -> Bool { matches(closing, rest) }

    /// `\p{Lu}` would match small letters without regard to case, so only
    /// the words ignore it.
    private static func expression(_ pattern: String) -> NSRegularExpression {
        let ignoresCase = !pattern.contains(#"\p{Lu}"#)
        return try! NSRegularExpression(pattern: pattern, options: ignoresCase ? .caseInsensitive : [])
    }

    private static func matches(_ expression: NSRegularExpression, _ text: String) -> Bool {
        expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}

import Foundation

/// Readable text and fallback headers taken from one RFC 822 message.
struct MailMessageContent: Equatable, Sendable {
    /// Body text, at most the requested number of UTF-8 bytes.
    var body: String
    var wasTruncated: Bool
    var subject: String?
    var from: String?
    var to: String?
    var cc: String?
}

/// Extracts the readable body of a mail message stored by Apple Mail.
///
/// It understands just enough MIME to index mail: nested multiparts,
/// `text/plain` preferred over `text/html`, base64 and quoted-printable
/// transfer encodings, and IANA charsets. Attachments are ignored.
enum MailMessageParser {
    static let defaultBodyLimit = 64 * 1024

    private static let maximumDepth = 8
    private static let maximumParts = 200
    /// Encoded bytes of a single text part that are worth decoding.
    private static let maximumPartBytes = 2 * 1024 * 1024

    /// The RFC 822 bytes inside an `.emlx` file: the first line is the byte
    /// count of the message, and a property list of Mail flags follows it.
    /// The data may be a truncated prefix of the file.
    static func messageData(fromEMLX data: Data) -> Data {
        let bytes = [UInt8](data.prefix(32))
        var digits = 0
        var index = 0
        while index < bytes.count, bytes[index] == 0x20 { index += 1 }
        var length = 0
        while index < bytes.count, bytes[index] >= 0x30, bytes[index] <= 0x39 {
            length = length * 10 + Int(bytes[index] - 0x30)
            digits += 1
            index += 1
            if digits > 12 { return data }
        }
        while index < bytes.count, bytes[index] == 0x20 || bytes[index] == 0x0D { index += 1 }
        guard digits > 0, index < bytes.count, bytes[index] == 0x0A else { return data }
        let start = data.startIndex + index + 1
        let end = min(data.endIndex, start + length)
        return data.subdata(in: start..<max(start, end))
    }

    static func parse(_ message: Data, bodyLimit: Int = defaultBodyLimit) -> MailMessageContent {
        let bytes = [UInt8](message)
        let (headers, extracted) = bytes.withUnsafeBufferPointer { buffer -> ([String: String], ExtractedText?) in
            let parser = Parser(bytes: buffer)
            let root = parser.entity(in: 0..<buffer.count)
            var partBudget = maximumParts
            return (root.headers, parser.text(of: root, depth: 0, partBudget: &partBudget))
        }
        // Bound the clean-up work for a very large part before the exact cap.
        let bounded = truncate(extracted?.text ?? "", maximumUTF8Bytes: max(bodyLimit, 1) * 4)
        let limited = truncate(tidy(bounded.text), maximumUTF8Bytes: bodyLimit)
        return MailMessageContent(
            body: limited.text,
            wasTruncated: bounded.wasTruncated || limited.wasTruncated,
            subject: headers["subject"].map(decodeEncodedWords).flatMap(nonEmpty),
            from: headers["from"].map(decodeEncodedWords).flatMap(nonEmpty),
            to: headers["to"].map(decodeEncodedWords).flatMap(nonEmpty),
            cc: headers["cc"].map(decodeEncodedWords).flatMap(nonEmpty)
        )
    }

    // MARK: Header values

    /// Decodes RFC 2047 encoded words such as `=?UTF-8?B?…?=` in a header value.
    static func decodeEncodedWords(_ value: String) -> String {
        guard value.contains("=?") else { return value }
        var output = ""
        var remainder = Substring(value)
        var previousWasEncodedWord = false
        while let start = remainder.range(of: "=?") {
            let literal = remainder[..<start.lowerBound]
            let afterStart = remainder[start.upperBound...]
            guard let charsetEnd = afterStart.firstIndex(of: "?") else { break }
            let afterCharset = afterStart[afterStart.index(after: charsetEnd)...]
            guard let encodingEnd = afterCharset.firstIndex(of: "?"),
                  afterCharset.distance(from: afterCharset.startIndex, to: encodingEnd) == 1
            else { break }
            let payloadAndRest = afterCharset[afterCharset.index(after: encodingEnd)...]
            guard let end = payloadAndRest.range(of: "?=") else { break }

            var charset = String(afterStart[..<charsetEnd])
            // RFC 2231 allows a language suffix: `=?utf-8*en?…`.
            if let star = charset.firstIndex(of: "*") { charset = String(charset[..<star]) }
            let payload = String(payloadAndRest[..<end.lowerBound])
            let decodedBytes: [UInt8]?
            switch afterCharset[afterCharset.startIndex] {
            case "B", "b":
                decodedBytes = decodeBase64(Array(payload.utf8))
            case "Q", "q":
                decodedBytes = decodeQuotedPrintable(Array(payload.utf8), underscoreIsSpace: true)
            default:
                decodedBytes = nil
            }
            // Whitespace between two encoded words is not part of the text.
            let literalIsOnlyWhitespace = literal.allSatisfy(\.isWhitespace)
            if !(previousWasEncodedWord && literalIsOnlyWhitespace) {
                output += literal
            }
            if let decodedBytes {
                output += string(from: decodedBytes, charset: charset)
                previousWasEncodedWord = true
            } else {
                output += remainder[start.lowerBound..<end.upperBound]
                previousWasEncodedWord = false
            }
            remainder = payloadAndRest[end.upperBound...]
        }
        output += remainder
        return output
    }

    /// Splits `Display Name <user@example.com>` into its two halves.
    static func splitAddress(_ value: String) -> (name: String, address: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let open = trimmed.lastIndex(of: "<"),
              let close = trimmed.lastIndex(of: ">"),
              open < close
        else { return ("", trimmed) }
        let address = String(trimmed[trimmed.index(after: open)..<close])
            .trimmingCharacters(in: .whitespaces)
        let name = String(trimmed[..<open])
            .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"")))
        return (name, address)
    }

    // MARK: Transfer encodings and charsets

    static func decodeQuotedPrintable(_ input: [UInt8], underscoreIsSpace: Bool = false) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(input.count)
        input.withUnsafeBufferPointer { buffer in
            let count = buffer.count
            var index = 0
            while index < count {
                // Copy the literal run up to the next "=" in one step.
                let escape = ByteSearch.index(of: 0x3D, in: buffer, from: index, to: count) ?? count
                if escape > index {
                    let runStart = output.count
                    output.append(contentsOf: UnsafeBufferPointer(rebasing: buffer[index..<escape]))
                    if underscoreIsSpace {
                        // Header encoded words only, which are short.
                        for position in runStart..<output.count where output[position] == 0x5F {
                            output[position] = 0x20
                        }
                    }
                }
                index = escape
                guard index < count else { break }

                if index + 1 < count, buffer[index + 1] == 0x0A {
                    index += 2  // soft line break (LF)
                } else if index + 2 < count, buffer[index + 1] == 0x0D, buffer[index + 2] == 0x0A {
                    index += 3  // soft line break (CRLF)
                } else if index + 2 < count,
                          let high = hexValue(buffer[index + 1]),
                          let low = hexValue(buffer[index + 2])
                {
                    output.append(high << 4 | low)
                    index += 3
                } else if index + 1 == count {
                    index += 1  // trailing "=" of a truncated soft break
                } else {
                    output.append(0x3D)
                    index += 1
                }
            }
        }
        return output
    }

    static func decodeBase64(_ input: [UInt8]) -> [UInt8]? {
        if let data = Data(base64Encoded: Data(input), options: .ignoreUnknownCharacters) {
            return [UInt8](data)
        }
        // The message was cut off mid-part. Lines hold whole groups, so
        // dropping the unfinished last line usually leaves valid base64.
        if let lastNewline = input.lastIndex(of: 0x0A),
           let data = Data(base64Encoded: Data(input[..<lastNewline]), options: .ignoreUnknownCharacters)
        {
            return [UInt8](data)
        }
        // Last resort: keep only alphabet characters and repair the padding.
        var filtered = input.filter { byte in
            (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                || (byte >= 0x30 && byte <= 0x39) || byte == 0x2B || byte == 0x2F
        }
        filtered.removeLast(filtered.count % 4 == 1 ? 1 : 0)
        while filtered.count % 4 != 0 { filtered.append(0x3D) }
        guard let data = Data(base64Encoded: Data(filtered)) else { return nil }
        return [UInt8](data)
    }

    static func string(from bytes: [UInt8], charset: String?) -> String {
        let data = Data(bytes)
        let name = charset?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        let declaresUTF8 = name == "utf-8" || name == "utf8"
        if !name.isEmpty, !declaresUTF8 {
            let encoding = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            if encoding != kCFStringEncodingInvalidId {
                let nsEncoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))
                if let decoded = String(data: data, encoding: nsEncoding) { return decoded }
            }
        }
        if let utf8 = String(data: data, encoding: .utf8) { return utf8 }
        // Not strictly valid UTF-8. A body cut off mid-character, or with a
        // few damaged bytes, is still UTF-8: replace the bad bytes instead of
        // misreading every accented character in it as Windows-1252.
        if declaresUTF8 || looksLikeDamagedUTF8(bytes) {
            return String(decoding: bytes, as: UTF8.self)
        }
        // Windows-1252 maps every byte Mail is likely to have stored.
        return String(data: data, encoding: .windowsCP1252)
            ?? String(data: data, encoding: .isoLatin1)
            ?? String(decoding: data, as: UTF8.self)
    }

    /// True when well-formed UTF-8 sequences outnumber the bytes that are
    /// not part of one. Text in a single-byte charset almost never forms a
    /// well-formed multi-byte sequence, so it is not mistaken for UTF-8.
    private static func looksLikeDamagedUTF8(_ bytes: [UInt8]) -> Bool {
        var valid = 0
        var invalid = 0
        var index = 0
        let end = min(bytes.count, 64 * 1024)
        while index < end {
            let byte = bytes[index]
            if byte < 0x80 {
                index += 1
                continue
            }
            let length: Int
            switch byte {
            case 0xC2...0xDF: length = 2
            case 0xE0...0xEF: length = 3
            case 0xF0...0xF4: length = 4
            default: length = 0
            }
            var isValid = length > 0 && index + length <= bytes.count
            if isValid {
                for offset in 1..<length where bytes[index + offset] & 0xC0 != 0x80 {
                    isValid = false
                    break
                }
            }
            if isValid {
                valid += 1
                index += length
            } else {
                invalid += 1
                index += 1
            }
        }
        return valid > 0 && invalid <= valid
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: byte - 0x30
        case 0x41...0x46: byte - 0x41 + 10
        case 0x61...0x66: byte - 0x61 + 10
        default: nil
        }
    }

    // MARK: Text clean-up

    /// Normalises line endings, strips trailing whitespace and collapses runs of blank lines.
    static func tidy(_ text: String) -> String {
        let input = Array(text.utf8)
        var output: [UInt8] = []
        output.reserveCapacity(input.count)
        input.withUnsafeBufferPointer { buffer in
            let count = buffer.count
            var lineStart = 0
            var blankRun = 0
            while lineStart <= count {
                let newline = ByteSearch.index(of: 0x0A, in: buffer, from: lineStart, to: count) ?? count
                var lineEnd = newline
                while lineEnd > lineStart {
                    let last = buffer[lineEnd - 1]
                    if last == 0x20 || last == 0x09 || last == 0x0D {
                        lineEnd -= 1
                    } else if last == 0xA0, lineEnd - 2 >= lineStart, buffer[lineEnd - 2] == 0xC2 {
                        lineEnd -= 2  // no-break space
                    } else {
                        break
                    }
                }
                if lineEnd == lineStart {
                    blankRun += 1
                    if blankRun == 1, !output.isEmpty { output.append(0x0A) }
                } else {
                    blankRun = 0
                    output.append(contentsOf: UnsafeBufferPointer(rebasing: buffer[lineStart..<lineEnd]))
                    output.append(0x0A)
                }
                guard newline < count else { break }
                lineStart = newline + 1
            }
        }
        while output.last == 0x0A { output.removeLast() }
        return String(decoding: output, as: UTF8.self)
    }

    static func truncate(_ text: String, maximumUTF8Bytes: Int) -> (text: String, wasTruncated: Bool) {
        let utf8 = text.utf8
        guard utf8.count > maximumUTF8Bytes else { return (text, false) }
        var end = utf8.index(utf8.startIndex, offsetBy: max(0, maximumUTF8Bytes))
        while end > utf8.startIndex, String.Index(end, within: text) == nil {
            end = utf8.index(before: end)
        }
        return (String(text[..<end]), true)
    }

    private static func nonEmpty(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: MIME structure

    private struct Entity {
        var headers: [String: String]
        var body: Range<Int>
    }

    private struct ExtractedText {
        var text: String
        /// False when the text was derived from HTML.
        var isPlain: Bool
    }

    /// Headers the parser reads. Everything else (routing, signatures) is skipped unparsed.
    private static let wantedHeaders: Set<String> = [
        "content-type", "content-transfer-encoding", "content-disposition", "subject", "from", "to", "cc",
    ]

    /// Valid only inside `parse`, while the message bytes are pinned.
    private struct Parser {
        let bytes: UnsafeBufferPointer<UInt8>

        func entity(in range: Range<Int>) -> Entity {
            let lower = range.lowerBound
            let upper = range.upperBound
            // A part may start with the empty line straight away.
            if lower < upper, bytes[lower] == 0x0A {
                return Entity(headers: [:], body: (lower + 1)..<upper)
            }
            if lower + 1 < upper, bytes[lower] == 0x0D, bytes[lower + 1] == 0x0A {
                return Entity(headers: [:], body: (lower + 2)..<upper)
            }
            // Otherwise the header block ends at the first empty line.
            var search = lower
            while let newline = ByteSearch.index(of: 0x0A, in: bytes, from: search, to: upper) {
                if newline + 1 < upper, bytes[newline + 1] == 0x0A {
                    return Entity(headers: headers(in: lower..<newline), body: (newline + 2)..<upper)
                }
                if newline + 2 < upper, bytes[newline + 1] == 0x0D, bytes[newline + 2] == 0x0A {
                    return Entity(headers: headers(in: lower..<newline), body: (newline + 3)..<upper)
                }
                search = newline + 1
            }
            return Entity(headers: headers(in: range), body: upper..<upper)
        }

        private func headers(in range: Range<Int>) -> [String: String] {
            var headers: [String: String] = [:]
            var currentName: String?
            var currentValue: [UInt8] = []
            func flush() {
                if let currentName, headers[currentName] == nil {
                    let value = String(bytes: currentValue, encoding: .utf8)
                        ?? String(decoding: currentValue, as: UTF8.self)
                    headers[currentName] = value.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                currentName = nil
                currentValue.removeAll(keepingCapacity: true)
            }

            var lineStart = range.lowerBound
            while lineStart < range.upperBound {
                let newline = ByteSearch.index(of: 0x0A, in: bytes, from: lineStart, to: range.upperBound)
                    ?? range.upperBound
                var lineEnd = newline
                if lineEnd > lineStart, bytes[lineEnd - 1] == 0x0D { lineEnd -= 1 }
                if lineEnd > lineStart {
                    let first = bytes[lineStart]
                    if first == 0x20 || first == 0x09 {
                        // Folded continuation of the previous header.
                        if currentName != nil {
                            currentValue.append(0x20)
                            currentValue.append(contentsOf: UnsafeBufferPointer(rebasing: bytes[(lineStart + 1)..<lineEnd]))
                        }
                    } else {
                        flush()
                        if let colon = ByteSearch.index(of: 0x3A, in: bytes, from: lineStart, to: lineEnd),
                           colon > lineStart, colon - lineStart <= 32
                        {
                            let name = String(
                                decoding: UnsafeBufferPointer(rebasing: bytes[lineStart..<colon]),
                                as: UTF8.self
                            ).trimmingCharacters(in: .whitespaces).lowercased()
                            if MailMessageParser.wantedHeaders.contains(name) {
                                currentName = name
                                currentValue.append(contentsOf: UnsafeBufferPointer(rebasing: bytes[(colon + 1)..<lineEnd]))
                            }
                        }
                    }
                }
                lineStart = newline + 1
            }
            flush()
            return headers
        }

        func text(of entity: Entity, depth: Int, partBudget: inout Int) -> ExtractedText? {
            guard depth <= MailMessageParser.maximumDepth, partBudget > 0 else { return nil }
            partBudget -= 1
            let contentType = HeaderValue(entity.headers["content-type"] ?? "text/plain")
            let type = contentType.value.isEmpty ? "text/plain" : contentType.value

            if type.hasPrefix("multipart/") {
                guard let boundary = contentType.parameters["boundary"], !boundary.isEmpty else { return nil }
                let children = parts(in: entity.body, boundary: boundary).map { self.entity(in: $0) }
                var texts: [ExtractedText] = []
                for child in children {
                    if let text = text(of: child, depth: depth + 1, partBudget: &partBudget) {
                        texts.append(text)
                    }
                }
                guard !texts.isEmpty else { return nil }
                if type == "multipart/alternative" {
                    // The same content in several forms: take the plain one.
                    return texts.first(where: \.isPlain) ?? texts.last
                }
                return ExtractedText(
                    text: texts.map(\.text).joined(separator: "\n\n"),
                    isPlain: texts.allSatisfy(\.isPlain)
                )
            }

            guard type == "text/plain" || type == "text/html" else { return nil }
            let disposition = HeaderValue(entity.headers["content-disposition"] ?? "")
            guard disposition.value != "attachment" else { return nil }

            let encodedEnd = min(entity.body.upperBound, entity.body.lowerBound + MailMessageParser.maximumPartBytes)
            let encoded = Array(UnsafeBufferPointer(rebasing: bytes[entity.body.lowerBound..<encodedEnd]))
            let decoded: [UInt8]
            switch (entity.headers["content-transfer-encoding"] ?? "").trimmingCharacters(in: .whitespaces).lowercased() {
            case "base64":
                decoded = MailMessageParser.decodeBase64(encoded) ?? []
            case "quoted-printable":
                decoded = MailMessageParser.decodeQuotedPrintable(encoded)
            default:
                decoded = encoded
            }
            let raw = MailMessageParser.string(from: decoded, charset: contentType.parameters["charset"])
            let text = type == "text/html" ? HTMLTextExtractor.text(fromHTML: raw) : raw
            guard text.contains(where: { !$0.isWhitespace }) else { return nil }
            return ExtractedText(text: text, isPlain: type == "text/plain")
        }

        /// Byte ranges of the body parts between `--boundary` delimiter lines.
        /// A message cut off before its closing delimiter keeps its last part.
        private func parts(in range: Range<Int>, boundary: String) -> [Range<Int>] {
            let delimiter = Array("--\(boundary)".utf8)
            var parts: [Range<Int>] = []
            var partStart: Int?
            var lineStart = range.lowerBound
            while lineStart < range.upperBound {
                let newline = ByteSearch.index(of: 0x0A, in: bytes, from: lineStart, to: range.upperBound)
                    ?? range.upperBound
                let nextLine = min(newline + 1, range.upperBound)
                if newline - lineStart >= delimiter.count, bytes[lineStart] == 0x2D,
                   ByteSearch.matches(delimiter, in: bytes, at: lineStart),
                   isDelimiterEnd(at: lineStart + delimiter.count, lineEnd: newline)
                {
                    if let start = partStart {
                        // The line break before a delimiter belongs to the delimiter.
                        var end = lineStart
                        if end > start, bytes[end - 1] == 0x0A { end -= 1 }
                        if end > start, bytes[end - 1] == 0x0D { end -= 1 }
                        parts.append(start..<end)
                    }
                    let afterDelimiter = lineStart + delimiter.count
                    if afterDelimiter + 1 < range.upperBound,
                       bytes[afterDelimiter] == 0x2D, bytes[afterDelimiter + 1] == 0x2D
                    {
                        return parts
                    }
                    partStart = nextLine
                }
                lineStart = nextLine
            }
            if let start = partStart, start < range.upperBound {
                parts.append(start..<range.upperBound)
            }
            return parts
        }

        /// A delimiter line is the boundary followed by nothing, by white
        /// space, or by the closing `--`. Anything else is another boundary
        /// that merely starts with this one (`outer` and `outer-2`).
        private func isDelimiterEnd(at index: Int, lineEnd: Int) -> Bool {
            guard index < lineEnd else { return true }
            let byte = bytes[index]
            if byte == 0x0D || byte == 0x20 || byte == 0x09 { return true }
            return byte == 0x2D && index + 1 < lineEnd && bytes[index + 1] == 0x2D
        }
    }

    /// A structured header value such as `text/plain; charset="utf-8"`.
    private struct HeaderValue {
        /// The part before the first parameter, lowercased.
        let value: String
        /// Parameters with lowercased names and unquoted values.
        let parameters: [String: String]

        init(_ raw: String) {
            var segments: [String] = []
            var current = ""
            var inQuotes = false
            var previousWasEscape = false
            for character in raw {
                if inQuotes {
                    current.append(character)
                    if character == "\"", !previousWasEscape { inQuotes = false }
                    previousWasEscape = character == "\\" && !previousWasEscape
                } else if character == "\"" {
                    inQuotes = true
                    current.append(character)
                } else if character == ";" {
                    segments.append(current)
                    current = ""
                } else {
                    current.append(character)
                }
            }
            segments.append(current)

            value = segments[0].trimmingCharacters(in: .whitespaces).lowercased()
            var parameters: [String: String] = [:]
            for segment in segments.dropFirst() {
                guard let equals = segment.firstIndex(of: "=") else { continue }
                var name = segment[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
                var parameterValue = segment[segment.index(after: equals)...].trimmingCharacters(in: .whitespaces)
                if parameterValue.count >= 2, parameterValue.hasPrefix("\""), parameterValue.hasSuffix("\"") {
                    parameterValue = String(parameterValue.dropFirst().dropLast())
                        .replacingOccurrences(of: "\\\"", with: "\"")
                        .replacingOccurrences(of: "\\\\", with: "\\")
                }
                if name.hasSuffix("*") {
                    // RFC 2231 extended value: charset'language'percent-encoded.
                    name.removeLast()
                    if let lastQuote = parameterValue.lastIndex(of: "'") {
                        let encoded = String(parameterValue[parameterValue.index(after: lastQuote)...])
                        parameterValue = encoded.removingPercentEncoding ?? encoded
                    }
                }
                if parameters[name] == nil { parameters[name] = parameterValue }
            }
            self.parameters = parameters
        }
    }
}

/// Searches backed by libc. The app ships unoptimised builds, where a Swift
/// loop over every byte of a large message is far slower than these.
enum ByteSearch {
    static func index(of byte: UInt8, in buffer: UnsafeBufferPointer<UInt8>, from start: Int, to end: Int) -> Int? {
        guard start < end, let base = buffer.baseAddress,
              let found = memchr(base + start, Int32(byte), end - start)
        else { return nil }
        return base.distance(to: found.assumingMemoryBound(to: UInt8.self))
    }

    static func index(of pattern: [UInt8], in buffer: UnsafeBufferPointer<UInt8>, from start: Int, to end: Int) -> Int? {
        guard start < end, !pattern.isEmpty, let base = buffer.baseAddress,
              let found = memmem(base + start, end - start, pattern, pattern.count)
        else { return nil }
        return base.distance(to: found.assumingMemoryBound(to: UInt8.self))
    }

    static func matches(_ pattern: [UInt8], in buffer: UnsafeBufferPointer<UInt8>, at offset: Int) -> Bool {
        guard offset >= 0, offset + pattern.count <= buffer.count, let base = buffer.baseAddress else { return false }
        return memcmp(base + offset, pattern, pattern.count) == 0
    }
}

/// Reduces an HTML mail body to readable text without rendering it. Nothing
/// is loaded or executed; tags are dropped and block elements become line breaks.
enum HTMLTextExtractor {
    private enum ElementAction {
        /// Content is not text for the reader: script, style and the like.
        /// Carries the lowercased element name to find its closing tag.
        case skipContent([UInt8])
        case singleBreak
        case doubleBreak
        case cell
    }

    /// Element names packed into an integer, so classifying a tag allocates nothing.
    private static let elementActions: [UInt64: ElementAction] = {
        var actions: [UInt64: ElementAction] = [:]
        for name in ["script", "style", "head", "title", "template", "svg"] {
            actions[packedName(Array(name.utf8))] = .skipContent(Array(name.utf8))
        }
        for name in ["br", "div", "tr", "li", "dt", "dd", "section", "article", "header", "footer", "pre", "address"] {
            actions[packedName(Array(name.utf8))] = .singleBreak
        }
        for name in ["p", "h1", "h2", "h3", "h4", "h5", "h6", "table", "blockquote", "ul", "ol", "hr"] {
            actions[packedName(Array(name.utf8))] = .doubleBreak
        }
        for name in ["td", "th"] { actions[packedName(Array(name.utf8))] = .cell }
        return actions
    }()

    /// Lowercased ASCII name as an integer: seven bits per character, up to nine characters,
    /// with the length in the top bits. Longer names never match a known element except
    /// `blockquote`, which is given its own value.
    private static func packedName(_ name: [UInt8]) -> UInt64 {
        var packer = NamePacker()
        for byte in name { packer.add(byte) }
        return packer.value
    }

    private struct NamePacker {
        private var bits: UInt64 = 0
        private var length: UInt64 = 0

        mutating func add(_ byte: UInt8) {
            if length < 9 { bits = bits << 7 | UInt64(byte & 0x7F) }
            length += 1
        }

        var value: UInt64 {
            // Nine characters use 63 bits, so the tenth is distinguished by length alone:
            // "blockquot" + any tenth character. No other ten-letter element is in the table.
            length <= 9 ? bits : (length == 10 ? ~bits : 0)
        }
    }

    /// The HTML Latin-1 entities, which are named in code point order from U+00A0 to U+00FF.
    private static let latin1EntityNames = """
        nbsp iexcl cent pound curren yen brvbar sect uml copy ordf laquo not shy reg macr \
        deg plusmn sup2 sup3 acute micro para middot cedil sup1 ordm raquo frac14 frac12 frac34 iquest \
        Agrave Aacute Acirc Atilde Auml Aring AElig Ccedil Egrave Eacute Ecirc Euml Igrave Iacute Icirc Iuml \
        ETH Ntilde Ograve Oacute Ocirc Otilde Ouml times Oslash Ugrave Uacute Ucirc Uuml Yacute THORN szlig \
        agrave aacute acirc atilde auml aring aelig ccedil egrave eacute ecirc euml igrave iacute icirc iuml \
        eth ntilde ograve oacute ocirc otilde ouml divide oslash ugrave uacute ucirc uuml yacute thorn yuml
        """

    private static let namedEntities: [String: String] = {
        var entities: [String: String] = [
            "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
            // Typographic and symbol entities that mail commonly uses.
            "trade": "\u{2122}", "hellip": "\u{2026}", "mdash": "\u{2014}", "ndash": "\u{2013}",
            "lsquo": "\u{2018}", "rsquo": "\u{2019}", "sbquo": "\u{201A}",
            "ldquo": "\u{201C}", "rdquo": "\u{201D}", "bdquo": "\u{201E}",
            "lsaquo": "\u{2039}", "rsaquo": "\u{203A}", "bull": "\u{2022}", "euro": "\u{20AC}",
            "dagger": "\u{2020}", "Dagger": "\u{2021}", "permil": "\u{2030}",
            "prime": "\u{2032}", "Prime": "\u{2033}", "frasl": "\u{2044}", "minus": "\u{2212}",
            "le": "\u{2264}", "ge": "\u{2265}", "ne": "\u{2260}", "asymp": "\u{2248}", "infin": "\u{221E}",
            "larr": "\u{2190}", "uarr": "\u{2191}", "rarr": "\u{2192}", "darr": "\u{2193}", "harr": "\u{2194}",
            "OElig": "\u{0152}", "oelig": "\u{0153}", "Scaron": "\u{0160}", "scaron": "\u{0161}",
            "Yuml": "\u{0178}", "fnof": "\u{0192}", "circ": "\u{02C6}", "tilde": "\u{02DC}",
            "hearts": "\u{2665}", "check": "\u{2713}", "star": "\u{2606}",
            // Spaces and invisible characters; the writer collapses or drops them.
            "ensp": "\u{2002}", "emsp": "\u{2003}", "thinsp": "\u{2009}",
            "zwnj": "\u{200C}", "zwj": "", "lrm": "", "rlm": "",
        ]
        let names = latin1EntityNames.split(separator: " ")
        for (offset, name) in names.enumerated() {
            if let scalar = Unicode.Scalar(UInt32(0xA0 + offset)) {
                entities[String(name)] = String(Character(scalar))
            }
        }
        return entities
    }()

    /// Bytes at which ordinary text stops: markup, entities, whitespace, and
    /// the lead bytes of the invisible and space characters handled below.
    private static let textStops: [CChar] = ([0x3C, 0x26, 0x20, 0x09, 0x0A, 0x0D, 0x0C, 0xC2, 0xCD, 0xE1, 0xE2, 0xEF] as [UInt8])
        .map { CChar(bitPattern: $0) } + [0]
    /// Bytes that matter while looking for the end of a tag: `>` and both quotes.
    private static let tagStops: [CChar] = [0x3E, 0x22, 0x27, 0]

    static func text(fromHTML html: String) -> String {
        // NUL-terminated for the libc scanners.
        var input = Array(html.utf8)
        input.append(0)
        var writer = Writer()
        writer.reserveCapacity(input.count / 2)
        input.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            let count = buffer.count - 1
            var index = 0
            while index < count {
                // Copy ordinary text up to the next byte that needs a decision.
                let run = base.withMemoryRebound(to: CChar.self, capacity: buffer.count) { strcspn($0 + index, textStops) }
                if run > 0 {
                    writer.appendText(UnsafeBufferPointer(start: base + index, count: min(run, count - index)))
                    index += run
                    continue
                }
                switch buffer[index] {
                case 0x00:
                    index += 1  // a stray NUL inside the document
                case 0x3C:
                    index = consumeMarkup(buffer, count: count, from: index, into: &writer)
                case 0x26:
                    index = consumeEntity(buffer, count: count, from: index, into: &writer)
                case 0x20, 0x09, 0x0A, 0x0D, 0x0C:
                    writer.space()
                    index += 1
                default:
                    index = consumeSpecialCharacter(buffer, count: count, from: index, into: &writer)
                }
            }
        }
        return writer.result
    }

    /// Handles a multi-byte character that may be a space or invisible padding.
    private static func consumeSpecialCharacter(
        _ buffer: UnsafeBufferPointer<UInt8>,
        count: Int,
        from start: Int,
        into writer: inout Writer
    ) -> Int {
        let lead = buffer[start]
        let length = min(lead >= 0xE0 ? 3 : 2, count - start)
        let second = length > 1 ? buffer[start + 1] : 0
        let third = length > 2 ? buffer[start + 2] : 0
        switch (lead, second, third) {
        case (0xC2, 0xA0, _),                      // no-break space
             (0xE2, 0x80, 0x82...0x8A),            // en, em and thin spaces
             (0xE2, 0x80, 0xA8...0xA9),            // line and paragraph separators
             (0xE2, 0x80, 0xAF):                   // narrow no-break space
            writer.space()
        case (0xC2, 0xAD, _),                      // soft hyphen
             (0xCD, 0x8F, _),                      // combining grapheme joiner
             (0xE1, 0xA0, 0x8E),                   // Mongolian vowel separator
             (0xE2, 0x80, 0x8B...0x8C),            // zero-width space and non-joiner
             (0xE2, 0x81, 0xA0),                   // word joiner
             (0xEF, 0xBB, 0xBF):                   // byte-order mark
            break  // padding newsletters use to fill the preview line
        default:
            writer.appendText(UnsafeBufferPointer(rebasing: buffer[start..<(start + length)]))
        }
        return start + length
    }

    /// Handles the markup starting at `<` and returns the index after it.
    private static func consumeMarkup(
        _ buffer: UnsafeBufferPointer<UInt8>,
        count: Int,
        from start: Int,
        into writer: inout Writer
    ) -> Int {
        let next = start + 1
        guard next < count, let base = buffer.baseAddress else {
            writer.appendText([0x3C])
            return next
        }
        if next + 2 < count, buffer[next] == 0x21, buffer[next + 1] == 0x2D, buffer[next + 2] == 0x2D {
            // Comment, including Outlook conditional comments.
            guard let end = ByteSearch.index(of: [0x2D, 0x2D, 0x3E], in: buffer, from: next + 3, to: count) else {
                return count
            }
            return end + 3
        }
        let first = buffer[next]
        guard first == 0x2F || first == 0x21 || first == 0x3F || isASCIILetter(first) else {
            writer.appendText([0x3C])
            return next
        }

        // Find the closing ">" outside quoted attribute values.
        var index = next
        var tagEnd = count
        while index < count {
            index += base.withMemoryRebound(to: CChar.self, capacity: buffer.count) { strcspn($0 + index, tagStops) }
            guard index < count else { break }
            let byte = buffer[index]
            if byte == 0x3E {
                tagEnd = index + 1
                break
            }
            if byte == 0x00 {
                index += 1
            } else {
                // A quoted value runs to its matching quote.
                guard let close = ByteSearch.index(of: byte, in: buffer, from: index + 1, to: count) else { break }
                index = close + 1
            }
        }

        var nameEnd = next
        let isClosing = buffer[nameEnd] == 0x2F
        if isClosing { nameEnd += 1 }
        var name = NamePacker()
        while nameEnd < count, isASCIILetter(buffer[nameEnd]) || isASCIIDigit(buffer[nameEnd]) {
            name.add(buffer[nameEnd] | 0x20)  // lowercases letters, leaves digits
            nameEnd += 1
        }
        guard let action = elementActions[name.value] else { return tagEnd }
        switch action {
        case .skipContent(let elementName):
            return isClosing ? tagEnd : skipElement(named: elementName, in: buffer, count: count, from: tagEnd)
        case .singleBreak:
            writer.lineBreak(count: 1)
        case .doubleBreak:
            writer.lineBreak(count: 2)
        case .cell:
            writer.space()
        }
        return tagEnd
    }

    private static let headName = Array("head".utf8)
    private static let bodyName = Array("body".utf8)

    /// Returns the index after `</name>`, or the end when it is never closed.
    /// A `<head>` that is never closed ends where `<body` starts, so that an
    /// unclosed head does not swallow the whole message.
    private static func skipElement(
        named name: [UInt8],
        in buffer: UnsafeBufferPointer<UInt8>,
        count: Int,
        from start: Int
    ) -> Int {
        let stopsAtBody = name == headName
        var search = start
        while let open = ByteSearch.index(of: 0x3C, in: buffer, from: search, to: count) {
            search = open + 1
            if stopsAtBody, open + 1 + bodyName.count < count {
                var isBody = true
                for offset in bodyName.indices where buffer[open + 1 + offset] | 0x20 != bodyName[offset] {
                    isBody = false
                    break
                }
                let after = buffer[open + 1 + bodyName.count]
                if isBody, !isASCIILetter(after), !isASCIIDigit(after) { return open }
            }
            guard open + 1 + name.count < count, buffer[open + 1] == 0x2F else { continue }
            var matched = true
            for offset in name.indices where buffer[open + 2 + offset] | 0x20 != name[offset] {
                matched = false
                break
            }
            guard matched else { continue }
            guard let close = ByteSearch.index(of: 0x3E, in: buffer, from: open + 2 + name.count, to: count) else {
                return count
            }
            return close + 1
        }
        return count
    }

    /// Handles the character reference starting at `&` and returns the index after it.
    private static func consumeEntity(
        _ buffer: UnsafeBufferPointer<UInt8>,
        count: Int,
        from start: Int,
        into writer: inout Writer
    ) -> Int {
        var end = start + 1
        let limit = min(count, start + 34)
        while end < limit, buffer[end] != 0x3B {
            let byte = buffer[end]
            guard byte == 0x23 || isASCIILetter(byte) || isASCIIDigit(byte) else { break }
            end += 1
        }
        guard end < limit, buffer[end] == 0x3B, end > start + 1 else {
            writer.appendText([0x26])
            return start + 1
        }
        let name = String(decoding: UnsafeBufferPointer(rebasing: buffer[(start + 1)..<end]), as: UTF8.self)

        if name.hasPrefix("#") {
            let digits = name.dropFirst()
            let value: UInt32?
            if digits.hasPrefix("x") || digits.hasPrefix("X") {
                value = UInt32(digits.dropFirst(), radix: 16)
            } else {
                value = UInt32(digits, radix: 10)
            }
            if let value, value != 0, let scalar = Unicode.Scalar(value) {
                // Run the character through the same rules as literal text.
                writer.appendDecoded(String(Character(scalar)))
                return end + 1
            }
        } else if let replacement = namedEntities[name] ?? namedEntities[name.lowercased()] {
            writer.appendDecoded(replacement)
            return end + 1
        }
        writer.appendText([0x26])
        return start + 1
    }

    private static func isASCIILetter(_ byte: UInt8) -> Bool {
        (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
    }

    private static func isASCIIDigit(_ byte: UInt8) -> Bool {
        byte >= 0x30 && byte <= 0x39
    }

    /// Collapses HTML whitespace the way a browser would when laying out text.
    private struct Writer {
        private var output: [UInt8] = []
        private var pendingSpace = false
        private var trailingBreaks = 0

        mutating func reserveCapacity(_ capacity: Int) {
            output.reserveCapacity(capacity)
        }

        var result: String {
            var end = output.count
            while end > 0, output[end - 1] == 0x0A || output[end - 1] == 0x20 { end -= 1 }
            return String(decoding: output[..<end], as: UTF8.self)
        }

        /// Appends visible text. The bytes must be whole UTF-8 characters.
        mutating func appendText(_ bytes: UnsafeBufferPointer<UInt8>) {
            guard !bytes.isEmpty else { return }
            if pendingSpace, trailingBreaks == 0, !output.isEmpty {
                output.append(0x20)
            }
            pendingSpace = false
            trailingBreaks = 0
            output.append(contentsOf: bytes)
        }

        mutating func appendText(_ bytes: [UInt8]) {
            bytes.withUnsafeBufferPointer { appendText($0) }
        }

        /// Appends the text of a character reference, which may itself be a space or invisible.
        mutating func appendDecoded(_ text: String) {
            for scalar in text.unicodeScalars {
                switch scalar.value {
                case 0x20, 0x09, 0x0A, 0x0D, 0x0C, 0xA0, 0x2002...0x200A, 0x2028, 0x2029, 0x202F:
                    space()
                case 0x200B, 0x200C, 0xFEFF, 0xAD, 0x034F, 0x2060, 0x180E:
                    break
                default:
                    appendText(Array(String(scalar).utf8))
                }
            }
        }

        mutating func space() {
            pendingSpace = true
        }

        mutating func lineBreak(count: Int) {
            pendingSpace = false
            guard !output.isEmpty else { return }
            while trailingBreaks < count {
                output.append(0x0A)
                trailingBreaks += 1
            }
        }
    }
}

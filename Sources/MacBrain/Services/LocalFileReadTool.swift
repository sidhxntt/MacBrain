import Foundation

/// Reads current text from a file already indexed under a user-approved local source.
/// It deliberately cannot discover arbitrary paths or modify files.
struct LocalFileReadTool: Sendable {
    private static let maximumResponseCharacters = 12_000

    /// A file answer together with the document it was read from.
    struct Result: Sendable {
        let response: String
        /// The file as cited in `response`.
        let source: RetrievalEvidence
        let document: ConnectorDocument
    }

    let repository: LocalSourceRepository

    func response(for prompt: String) async -> String? {
        await read(for: prompt)?.response
    }

    func read(for prompt: String) async -> Result? {
        guard Self.isFileContentRequest(prompt), let requestedPath = Self.requestedPath(in: prompt) else {
            return nil
        }

        let matches = await repository.search(requestedPath)
        guard let document = matches.first(where: { Self.matches($0, requestedPath: requestedPath) }),
              let record = await repository.record(id: document.connectorID),
              record.kind == .folder || record.kind == .gitRepository,
              record.status.allowsUse,
              !CredentialFiles.isCredentialPath(document.metadata["path"] ?? document.externalID),
              let content = try? readCurrentContent(of: document, in: record)
        else {
            return nil
        }

        let displayPath = document.metadata["relativePath"] ?? URL(fileURLWithPath: document.externalID).lastPathComponent
        let (visibleContent, isCut) = Self.visiblePart(of: content, title: document.title)
        let truncationNotice = isCut
            ? "\n\n_Only the first \(Self.maximumResponseCharacters.formatted()) characters are shown._"
            : ""
        let location = CitationSourceLocation.resolve(
            sourceType: record.kind.rawValue,
            externalID: document.externalID,
            metadata: document.metadata
        )
        let source = RetrievalEvidence(
            citationID: "S1",
            chunkID: UUID(),
            sourceTitle: document.title,
            sourceType: record.kind.rawValue,
            sourcePath: location.reference,
            sourceDate: document.modifiedAt ?? document.createdAt,
            excerpt: visibleContent,
            startOffset: 0,
            endOffset: visibleContent.utf16.count,
            pageNumber: nil,
            score: 1,
            sourceURL: location.url
        )
        let sources = CitationValidator.renderedSources(for: [source])
        return Result(
            response: "## \(displayPath)\n\n\(visibleContent)\(truncationNotice)\n\n\(sources)",
            source: source,
            document: document
        )
    }

    /// The beginning of a file, its secrets masked, and whether more follows.
    /// Only a bounded part is searched for secrets, however large the file.
    /// That part ends at a line break or a space where it can, so that no
    /// secret is cut into something that no longer reads as one.
    static func visiblePart(of content: String, title: String = "") -> (text: String, isCut: Bool) {
        let head = content.prefix(maximumResponseCharacters + maskingMargin)
        guard head.endIndex < content.endIndex else {
            let masked = SecretRedactor.redact(content, recordTitle: title)
            let visible = String(masked.prefix(maximumResponseCharacters))
            return (visible, visible.utf8.count < masked.utf8.count)
        }
        let margin = head.suffix(maskingMargin)
        let end = margin.lastIndex(where: \.isNewline) ?? margin.lastIndex(where: \.isWhitespace) ?? head.endIndex
        return (String(SecretRedactor.redact(String(head[..<end]), recordTitle: title).prefix(maximumResponseCharacters)), true)
    }

    private static let maskingMargin = 4_000

    private func readCurrentContent(of document: ConnectorDocument, in record: ConnectorRecord) throws -> String {
        let access = try SecurityScopedLocalAccess(configuration: record.configuration)
        defer { access.stop() }

        let candidatePath = document.metadata["path"] ?? document.externalID
        let candidate = URL(fileURLWithPath: candidatePath).resolvingSymlinksInPath().standardizedFileURL
        let root = access.url.resolvingSymlinksInPath().standardizedFileURL
        guard candidate.path == root.path || candidate.path.hasPrefix(root.path + "/") else {
            throw ConnectorError.permissionDenied("That file is outside the selected source.")
        }
        guard candidate.pathExtension.lowercased() != "pdf" else {
            throw ConnectorError.sourceUnavailable("Read PDF content from its indexed pages instead.")
        }
        return try String(contentsOf: candidate, encoding: .utf8)
    }

    private static func matches(_ document: ConnectorDocument, requestedPath: String) -> Bool {
        let candidates = [
            document.metadata["relativePath"],
            document.metadata["path"],
            document.externalID,
            URL(fileURLWithPath: document.externalID).lastPathComponent
        ].compactMap { $0?.lowercased() }
        let requested = requestedPath.lowercased()
        return candidates.contains { candidate in
            candidate == requested || candidate.hasSuffix("/" + requested)
        }
    }

    static func isFileContentRequest(_ prompt: String) -> Bool {
        let normalized = prompt.lowercased()
        let asksForContent = normalized.contains("what's there")
            || normalized.contains("what is there")
            || normalized.contains("what is in")
            || normalized.contains("contents of")
            || normalized.contains("content of")
            || normalized.contains("read ")
            || normalized.contains("show ")
        return asksForContent && requestedPath(in: prompt) != nil
    }

    private static func requestedPath(in prompt: String) -> String? {
        let punctuation = CharacterSet(charactersIn: ".,?!:;\\\"'`()[]{}")
        return prompt
            .split(whereSeparator: \.isWhitespace)
            .map { $0.trimmingCharacters(in: punctuation) }
            .last { token in
                token.contains(".") && !token.lowercased().hasPrefix("http")
            }
    }
}

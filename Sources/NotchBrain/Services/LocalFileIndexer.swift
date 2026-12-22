import Foundation
import PDFKit

enum LocalFileIndexer {
    struct ScanResult: Sendable {
        let changedDocuments: [ConnectorDocument]
        let presentExternalIDs: [String]
        let fingerprints: [String: FileFingerprint]
        /// What the scan left out, or kept only in part, by reason. Counts only.
        var exclusions = FolderScanExclusions()
    }

    static let supportedExtensions: Set<String> = [
        "txt", "md", "markdown", "pdf", "srt", "vtt",
        "swift", "m", "mm", "c", "h", "cpp", "hpp", "cc",
        "js", "jsx", "ts", "tsx", "json", "yaml", "yml", "toml", "xml",
        "py", "rb", "go", "rs", "java", "kt", "kts", "cs", "php",
        "html", "css", "scss", "sql", "sh", "zsh", "fish", "makefile"
    ]
    private static let supportedSecretExtensions: Set<String> = [
        "pem", "key", "crt", "cer", "p12", "pfx"
    ]
    /// Dependency, build, tool-cache and generated-output directories of the
    /// standard rules. See `FolderIndexingRules`.
    static var excludedDirectoryNames: Set<String> { FolderIndexingRules.standard.excludedDirectoryNames }
    private static let textSniffLength = 8 * 1_024
    /// Every chunk advances the chunker by at least 320 UTF-16 units (a 480
    /// minimum fill less a 160 overlap). Half of that is a safe lower bound,
    /// so a text shorter than `limit * 160` cannot reach `limit` chunks and is
    /// never chunked here.
    private static let minimumChunkAdvanceBound = 160

    static func documents(
        rootURL: URL,
        connectorID: UUID,
        sourceLabel: String,
        allowedRelativePaths: Set<String>? = nil,
        excludedRelativePaths: [String] = [],
        rules: FolderIndexingRules = .standard
    ) throws -> [ConnectorDocument] {
        try scan(
            rootURL: rootURL,
            connectorID: connectorID,
            sourceLabel: sourceLabel,
            allowedRelativePaths: allowedRelativePaths,
            excludedRelativePaths: excludedRelativePaths,
            rules: rules
        ).changedDocuments
    }

    static func scan(
        rootURL: URL,
        connectorID: UUID,
        sourceLabel: String,
        knownFingerprints: [String: FileFingerprint] = [:],
        allowedRelativePaths: Set<String>? = nil,
        excludedRelativePaths: [String] = [],
        rules: FolderIndexingRules = .standard
    ) throws -> ScanResult {
        // A large tree scans for minutes. Each loop reports liveness to the
        // sync watchdog and stops as soon as the sync is cancelled; without the
        // check a timed-out scan kept reading the whole tree in the background.
        let heartbeat = SyncHeartbeat.current
        try Task.checkCancellation()
        let values = try rootURL.resourceValues(forKeys: [.isDirectoryKey])
        let fileURLs: [URL]
        var exclusions = FolderScanExclusions()
        if values.isDirectory == true {
            try verifyDirectoryIsReadable(rootURL)
            fileURLs = try recursiveFiles(
                in: rootURL,
                allowedRelativePaths: allowedRelativePaths,
                excludedRelativePaths: excludedRelativePaths,
                knownFingerprints: knownFingerprints,
                rules: rules,
                exclusions: &exclusions,
                heartbeat: heartbeat
            )
        } else {
            fileURLs = [rootURL]
        }

        var changedDocuments: [ConnectorDocument] = []
        var presentExternalIDs: [String] = []
        var fingerprints: [String: FileFingerprint] = [:]
        for (index, url) in fileURLs.enumerated() {
            try Task.checkCancellation()
            heartbeat?.beat(SyncProgress(activity: "Reading files", completed: index, total: fileURLs.count))
            // Foundation file reads leave autoreleased temporaries. Nothing
            // drains them while this loop holds its thread, so drain per file.
            var readFailure: Error?
            autoreleasepool {
                let relativePath = relativePath(for: url, rootURL: rootURL)
                guard allowedRelativePaths == nil || allowedRelativePaths?.contains(relativePath) == true else { return }
                let key = url.standardizedFileURL.path
                let currentFingerprint = fingerprint(for: url, documentExternalIDs: knownFingerprints[key]?.documentExternalIDs ?? [])
                if let existing = knownFingerprints[key], existing.byteCount == currentFingerprint.byteCount, existing.modifiedAt == currentFingerprint.modifiedAt {
                    fingerprints[key] = existing
                    presentExternalIDs.append(contentsOf: existing.documentExternalIDs)
                    if let reason = existing.scanNote.flatMap(FolderScanExclusionReason.init(rawValue:)) {
                        exclusions.add(reason)
                    }
                    return
                }
                let read: FileRead
                do {
                    read = try self.documents(for: url, relativePath: relativePath, connectorID: connectorID, sourceLabel: sourceLabel, rules: rules)
                } catch {
                    // Leaving an indexed file out of the result removes it from
                    // the index. That is right for a file deleted since it was
                    // listed, and wrong for one that merely could not be read.
                    if knownFingerprints[key] != nil, !LocalFolderAccess.isMissingFile(error) {
                        readFailure = error
                    }
                    return
                }
                if let note = read.note { exclusions.add(note) }
                if read.documents.isEmpty {
                    // A file left out for its content is remembered with no
                    // documents, so it is not read again until it changes.
                    // Other empty results (blank, not UTF-8) are not, as before.
                    if let note = read.note {
                        fingerprints[key] = fingerprint(for: url, documentExternalIDs: [], scanNote: note.rawValue)
                    }
                    return
                }
                let updatedFingerprint = fingerprint(
                    for: url,
                    documentExternalIDs: read.documents.map(\.externalID),
                    scanNote: read.note?.rawValue
                )
                fingerprints[key] = updatedFingerprint
                presentExternalIDs.append(contentsOf: updatedFingerprint.documentExternalIDs)
                changedDocuments.append(contentsOf: read.documents)
            }
            if let readFailure {
                throw LocalFolderAccess.incompleteScanError(readFailure)
            }
        }
        if values.isDirectory == true {
            // A volume that went away during the scan makes every file after
            // that point look deleted. The root can still be listed only if it
            // is still there.
            try verifyDirectoryIsReadable(rootURL)
        }
        return ScanResult(
            changedDocuments: changedDocuments.sorted { $0.externalID < $1.externalID },
            presentExternalIDs: presentExternalIDs.sorted(),
            fingerprints: fingerprints,
            exclusions: exclusions
        )
    }

    private static func recursiveFiles(
        in rootURL: URL,
        allowedRelativePaths: Set<String>?,
        excludedRelativePaths: [String],
        knownFingerprints: [String: FileFingerprint],
        rules: FolderIndexingRules,
        exclusions: inout FolderScanExclusions,
        heartbeat: SyncHeartbeat?
    ) throws -> [URL] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey]
        // Without a handler the enumerator skips whatever it cannot read, and
        // the files beneath it then look deleted. A failure is fatal to the
        // scan when the index holds anything under the failing path, because
        // committing the scan would remove it. A folder the index never held
        // anything from is skipped: it has nothing to lose, and failing on it
        // would keep the whole source from ever indexing.
        var enumerationFailure: Error?
        guard let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: Array(keys),
            options: [],
            errorHandler: { url, error in
                let path = url.standardizedFileURL.path
                let prefix = path.hasSuffix("/") ? path : path + "/"
                guard knownFingerprints.keys.contains(where: { $0 == path || $0.hasPrefix(prefix) }) else {
                    return true
                }
                enumerationFailure = error
                return false
            }
        ) else {
            throw ConnectorError.sourceUnavailable("The selected folder could not be read.")
        }

        var files: [URL] = []
        var reachedEnd = false
        while !reachedEnd {
            try Task.checkCancellation()
            heartbeat?.beat(SyncProgress(activity: "Finding files", completed: files.count))
            autoreleasepool {
                guard let url = enumerator.nextObject() as? URL else {
                    reachedEnd = true
                    return
                }
                let relativePath = relativePath(for: url, rootURL: rootURL)
                let values = try? url.resourceValues(forKeys: keys)
                if let exclusion = exclusion(relativePath: relativePath, excludedRelativePaths: excludedRelativePaths, rules: rules) {
                    if values?.isDirectory == true {
                        enumerator.skipDescendants()
                        if exclusion == .rule { exclusions.add(.excludedFolder) }
                    }
                    return
                }
                if rules.excludesDuplicateGitWorktrees, values?.isDirectory == true,
                   isDuplicateWorktree(url, insideRoot: rootURL) {
                    enumerator.skipDescendants()
                    exclusions.add(.duplicateWorktree)
                    return
                }
                if let allowedRelativePaths, values?.isDirectory == true,
                   !allowedRelativePaths.contains(where: { $0.hasPrefix(relativePath + "/") }) {
                    enumerator.skipDescendants()
                    return
                }
                guard allowedRelativePaths == nil || allowedRelativePaths?.contains(relativePath) == true,
                      let values, values.isRegularFile == true,
                      isSupported(url) else { return }
                if let reason = rules.exclusion(
                    forFileNamed: url.lastPathComponent,
                    byteCount: values.fileSize ?? 0,
                    isPDF: url.pathExtension.lowercased() == "pdf"
                ) {
                    exclusions.add(reason)
                    return
                }
                files.append(url)
            }
            if let enumerationFailure {
                throw LocalFolderAccess.incompleteScanError(enumerationFailure)
            }
        }
        return files.sorted { $0.path < $1.path }
    }

    private enum PathExclusion { case rule, user }

    /// Why a path is left out: a component names an excluded directory, or
    /// the source's own exclusions name it. A user exclusion is a relative
    /// path (the item and everything under it) or, when it holds `*`, `?` or
    /// `[`, a pattern matched against the relative path and the item's name.
    private static func exclusion(
        relativePath: String,
        excludedRelativePaths: [String],
        rules: FolderIndexingRules
    ) -> PathExclusion? {
        if relativePath.split(separator: "/").contains(where: { rules.isExcludedDirectoryName(String($0)) }) {
            return .rule
        }
        let normalizedPath = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let name = normalizedPath.split(separator: "/").last.map(String.init) ?? normalizedPath
        let isUserExcluded = excludedRelativePaths.contains { exclusion in
            let normalizedExclusion = exclusion.trimmingCharacters(in: CharacterSet(charactersIn: "/").union(.whitespaces))
            guard !normalizedExclusion.isEmpty else { return false }
            if normalizedExclusion.contains(where: { "*?[".contains($0) }) {
                return matchesPattern(normalizedPath, normalizedExclusion) || matchesPattern(name, normalizedExclusion)
            }
            return normalizedPath == normalizedExclusion || normalizedPath.hasPrefix(normalizedExclusion + "/")
        }
        return isUserExcluded ? .user : nil
    }

    private static func matchesPattern(_ value: String, _ pattern: String) -> Bool {
        value.lowercased().withCString { valueBytes in
            pattern.lowercased().withCString { patternBytes in
                fnmatch(patternBytes, valueBytes, 0) == 0
            }
        }
    }

    /// True for a linked Git worktree whose repository's main working tree is
    /// also under `rootURL`. A linked worktree has a `.git` file reading
    /// `gitdir: <main>/.git/worktrees/<name>`; a submodule's points into
    /// `.git/modules` instead and is kept. Only that one-line file is read.
    static func isDuplicateWorktree(_ directoryURL: URL, insideRoot rootURL: URL) -> Bool {
        let marker = directoryURL.appendingPathComponent(".git")
        guard let values = try? marker.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, (values.fileSize ?? 0) <= 4_096,
              let handle = try? FileHandle(forReadingFrom: marker) else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4_096),
              let line = String(data: data, encoding: .utf8)?
                .split(whereSeparator: \.isNewline).first,
              line.hasPrefix("gitdir:") else { return false }
        let gitdir = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        let gitdirURL = gitdir.hasPrefix("/")
            ? URL(fileURLWithPath: gitdir)
            : directoryURL.appendingPathComponent(gitdir)
        let path = gitdirURL.standardizedFileURL.path
        guard let range = path.range(of: "/.git/worktrees/") else { return false }
        // Resolved once it is known to name a directory that exists, so
        // `/var` and `/private/var` compare equal.
        let mainWorkingTree = URL(fileURLWithPath: String(path[..<range.lowerBound]))
            .resolvingSymlinksInPath().path
        let root = rootURL.standardizedFileURL.resolvingSymlinksInPath().path
        let rootPrefix = root.hasSuffix("/") ? root : root + "/"
        return mainWorkingTree == root || mainWorkingTree.hasPrefix(rootPrefix)
    }

    /// The enumerator skips a directory it may not read without reporting it.
    /// For the root that would look like an empty folder, and committing that
    /// scan would delete every indexed document of the source. Fail instead.
    private static func verifyDirectoryIsReadable(_ rootURL: URL) throws {
        do {
            _ = try FileManager.default.contentsOfDirectory(atPath: rootURL.path)
        } catch {
            throw LocalFolderAccess.isPermissionDenied(error)
                ? ConnectorError.permissionDenied(LocalFolderAccess.permissionMessage)
                : ConnectorError.sourceUnavailable("The selected folder could not be read.")
        }
    }

    /// A file without an extension may be a script or a compiled binary. It is
    /// text when its first 8 KiB hold no NUL byte and decode as UTF-8.
    static func looksLikeText(_ url: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let prefix = try handle.read(upToCount: textSniffLength) ?? Data()
        return looksLikeText(prefix: prefix, isTruncated: prefix.count == textSniffLength)
    }

    static func looksLikeText(prefix: Data, isTruncated: Bool) -> Bool {
        guard !prefix.contains(0) else { return false }
        if String(data: prefix, encoding: .utf8) != nil { return true }
        guard isTruncated else { return false }
        // The cut may fall inside a multi-byte scalar, which is at most four bytes.
        return (1...3).contains { String(data: prefix.dropLast($0), encoding: .utf8) != nil }
    }

    private static func isSupported(_ url: URL) -> Bool {
        let fileName = url.lastPathComponent.lowercased()
        let extensionName = url.pathExtension.lowercased()
        return fileName == ".env"
            || fileName.hasPrefix(".env.")
            || extensionName.isEmpty
            || supportedExtensions.contains(extensionName)
            || supportedSecretExtensions.contains(extensionName)
    }

    /// The documents read from one file, and what the rules did to it: left
    /// out for its content (no documents) or cut at the chunk cap.
    private struct FileRead {
        var documents: [ConnectorDocument] = []
        var note: FolderScanExclusionReason?
    }

    private static func documents(
        for url: URL,
        relativePath: String,
        connectorID: UUID,
        sourceLabel: String,
        rules: FolderIndexingRules
    ) throws -> FileRead {
        let extensionName = url.pathExtension.lowercased()
        let resourceValues = try? url.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
        if extensionName == "pdf" {
            guard let document = PDFDocument(url: url) else {
                // PDFKit does not say why. Opening the file tells an
                // unreadable one, which throws, from one that is not a PDF.
                try FileHandle(forReadingFrom: url).close()
                return FileRead()
            }
            let pages = pdfDocuments(
                pageTexts: (0..<document.pageCount).compactMap { document.page(at: $0)?.string },
                url: url,
                relativePath: relativePath,
                connectorID: connectorID,
                sourceLabel: sourceLabel,
                createdAt: resourceValues?.creationDate,
                modifiedAt: resourceValues?.contentModificationDate
            )
            let capped = capChunks(of: pages, limit: rules.maximumChunksPerPDF)
            return FileRead(documents: capped.documents, note: capped.truncated ? .truncatedFile : nil)
        }
        if extensionName.isEmpty, try !looksLikeText(url) { return FileRead() }
        // Reading and decoding are separate steps: a file that cannot be read
        // throws, a file that is not UTF-8 is simply not indexed.
        let data = try Data(contentsOf: url)
        if let reason = rules.exclusion(forText: data, extensionName: extensionName) {
            return FileRead(note: reason)
        }
        guard let rawText = String(data: data, encoding: .utf8) else { return FileRead() }
        let text = extensionName == "srt" || extensionName == "vtt" ? cleanCaptions(rawText) : rawText
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return FileRead() }
        var completeMetadata = ["format": extensionName]
        completeMetadata["path"] = url.path
        completeMetadata["relativePath"] = relativePath
        let document = ConnectorDocument(
            connectorID: connectorID,
            externalID: url.standardizedFileURL.path,
            title: title(for: trimmedText, fallback: url.deletingPathExtension().lastPathComponent),
            text: trimmedText,
            sourceLabel: sourceLabel,
            createdAt: resourceValues?.creationDate,
            modifiedAt: resourceValues?.contentModificationDate,
            metadata: completeMetadata
        )
        let capped = capChunks(of: [document], limit: rules.maximumChunksPerFile)
        return FileRead(documents: capped.documents, note: capped.truncated ? .truncatedFile : nil)
    }

    /// Keeps the documents of one file (one, or a PDF's pages in order) up to
    /// `limit` chunks in all, as `DocumentChunker` will split them. The
    /// document holding the last chunk kept is cut after that chunk; any after
    /// it are dropped. A file that cannot reach the limit is not chunked here.
    static func capChunks(
        of documents: [ConnectorDocument],
        limit: Int
    ) -> (documents: [ConnectorDocument], truncated: Bool) {
        let limit = max(1, limit)
        let totalLength = documents.reduce(0) { $0 + $1.text.utf16.count }
        guard totalLength > limit * minimumChunkAdvanceBound else { return (documents, false) }

        let chunker = DocumentChunker()
        var kept: [ConnectorDocument] = []
        var remaining = limit
        for document in documents {
            guard remaining > 0 else { return (kept, true) }
            let chunks = chunker.chunks(for: StoredDocument(capping: document))
            if chunks.count <= remaining {
                kept.append(document)
                remaining -= chunks.count
                continue
            }
            kept.append(truncated(document, toChunks: remaining, chunker: chunker, chunks: chunks))
            return (kept, true)
        }
        return (kept, false)
    }

    /// `document` cut right after its `count`-th chunk. The chunker splits
    /// from the start, so the cut text splits into the same leading chunks and
    /// at most `count` in all; the loop only guards that.
    private static func truncated(
        _ document: ConnectorDocument,
        toChunks count: Int,
        chunker: DocumentChunker,
        chunks initialChunks: [StoredChunk]
    ) -> ConnectorDocument {
        var text = document.text
        var chunks = initialChunks
        for _ in 0..<4 where chunks.count > count {
            let end = chunks[count - 1].endOffset
            let utf16 = Array(text.utf16)
            text = String(decoding: utf16[0..<min(end, utf16.count)], as: UTF16.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            chunks = chunker.chunks(for: StoredDocument(capping: document, text: text))
        }
        return ConnectorDocument(
            id: document.id,
            connectorID: document.connectorID,
            externalID: document.externalID,
            title: document.title,
            text: text,
            sourceLabel: document.sourceLabel,
            createdAt: document.createdAt,
            modifiedAt: document.modifiedAt,
            metadata: document.metadata
        )
    }

    static func pdfDocuments(
        pageTexts: [String],
        url: URL,
        relativePath: String,
        connectorID: UUID,
        sourceLabel: String,
        createdAt: Date?,
        modifiedAt: Date?
    ) -> [ConnectorDocument] {
        pageTexts.enumerated().compactMap { index, rawText in
            let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let pageNumber = index + 1
            return ConnectorDocument(
                connectorID: connectorID,
                externalID: "\(url.standardizedFileURL.path)#page-\(pageNumber)",
                title: "\(url.deletingPathExtension().lastPathComponent) · page \(pageNumber)",
                text: text,
                sourceLabel: sourceLabel,
                createdAt: createdAt,
                modifiedAt: modifiedAt,
                metadata: [
                    "format": "pdf",
                    "path": url.path,
                    "relativePath": relativePath,
                    "pageNumber": String(pageNumber)
                ]
            )
        }
    }

    private static func relativePath(for url: URL, rootURL: URL) -> String {
        guard (try? rootURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            return rootURL.lastPathComponent
        }
        let prefix = rootURL.standardizedFileURL.path + "/"
        return url.standardizedFileURL.path.replacingOccurrences(of: prefix, with: "")
    }

    private static func title(for text: String, fallback: String) -> String {
        text.split(whereSeparator: \.isNewline)
            .first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("#") })
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "# ")) }
            .flatMap { $0.isEmpty ? nil : $0 } ?? fallback
    }

    private static func cleanCaptions(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline)
            .filter { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                return !trimmed.isEmpty && !trimmed.contains("-->") && Int(trimmed) == nil && trimmed != "WEBVTT"
            }
            .joined(separator: "\n")
    }

    private static func fingerprint(for url: URL, documentExternalIDs: [String], scanNote: String? = nil) -> FileFingerprint {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return FileFingerprint(
            byteCount: Int64(values?.fileSize ?? 0),
            modifiedAt: values?.contentModificationDate,
            documentExternalIDs: documentExternalIDs.sorted(),
            scanNote: scanNote
        )
    }
}

private extension StoredDocument {
    /// The document as the commit will chunk it, for counting chunks.
    init(capping document: ConnectorDocument, text: String? = nil) {
        self.init(
            id: document.id,
            sourceID: document.connectorID,
            externalID: document.externalID,
            title: document.title,
            text: text ?? document.text,
            sourceLabel: document.sourceLabel,
            createdAt: document.createdAt,
            modifiedAt: document.modifiedAt,
            metadata: document.metadata
        )
    }
}

enum LocalFolderAccess {
    static let permissionMessage =
        "NotchBrain needs permission to read this folder. Allow access in System Settings › Privacy & Security, then reauthorize."

    /// True for a macOS privacy (TCC) or file-permission denial, as opposed to a missing or damaged folder.
    static func isPermissionDenied(_ error: Error) -> Bool {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain, error.code == NSFileReadNoPermissionError { return true }
        if error.domain == NSPOSIXErrorDomain, error.code == Int(EPERM) || error.code == Int(EACCES) { return true }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isPermissionDenied(underlying)
        }
        return false
    }

    /// True when the error says the file is no longer there.
    static func isMissingFile(_ error: Error) -> Bool {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain,
           error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError {
            return true
        }
        if error.domain == NSPOSIXErrorDomain, error.code == Int(ENOENT) { return true }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isMissingFile(underlying)
        }
        return false
    }

    static let incompleteScanMessage =
        "Part of this folder could not be read, so its index was left as it was."

    /// The error for a scan that must not be committed because it could not
    /// read something the index already holds.
    static func incompleteScanError(_ error: Error) -> ConnectorError {
        isPermissionDenied(error)
            ? .permissionDenied(permissionMessage)
            : .sourceUnavailable(incompleteScanMessage)
    }
}

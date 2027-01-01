import Foundation
import PDFKit

enum LocalFileIndexer {
    struct ScanResult: Sendable {
        let changedDocuments: [ConnectorDocument]
        let presentExternalIDs: [String]
        let fingerprints: [String: FileFingerprint]
        /// What the scan left out, or kept only in part, by reason. Counts only.
        var exclusions = FolderScanExclusions()
        /// Work trees whose ignored paths Git could not list; their files
        /// were kept. Reason codes only.
        var gitIgnoreFailures: [GitIgnoreFailure] = []
    }

    static let supportedExtensions: Set<String> = [
        "txt", "md", "markdown", "pdf", "srt", "vtt",
        "swift", "m", "mm", "c", "h", "cpp", "hpp", "cc",
        "js", "jsx", "ts", "tsx", "json", "yaml", "yml", "toml", "xml",
        "py", "rb", "go", "rs", "java", "kt", "kts", "cs", "php",
        "html", "css", "scss", "sql", "sh", "zsh", "fish", "makefile"
    ]
    /// Public certificates; one that carries a private key is left out when
    /// it is read (`CredentialFiles.holdsCredentials`).
    private static let certificateExtensions: Set<String> = ["crt", "cer"]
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
        rules: FolderIndexingRules = .standard,
        gitIgnore: any GitIgnoreListing = GitIgnoreLister()
    ) throws -> [ConnectorDocument] {
        try scan(
            rootURL: rootURL,
            connectorID: connectorID,
            sourceLabel: sourceLabel,
            allowedRelativePaths: allowedRelativePaths,
            excludedRelativePaths: excludedRelativePaths,
            rules: rules,
            gitIgnore: gitIgnore
        ).changedDocuments
    }

    static func scan(
        rootURL: URL,
        connectorID: UUID,
        sourceLabel: String,
        knownFingerprints: [String: FileFingerprint] = [:],
        allowedRelativePaths: Set<String>? = nil,
        excludedRelativePaths: [String] = [],
        rules: FolderIndexingRules = .standard,
        gitIgnore: any GitIgnoreListing = GitIgnoreLister()
    ) throws -> ScanResult {
        // A large tree scans for minutes. Each loop reports liveness to the
        // sync watchdog and stops as soon as the sync is cancelled; without the
        // check a timed-out scan kept reading the whole tree in the background.
        let heartbeat = SyncHeartbeat.current
        try Task.checkCancellation()
        let values = try rootURL.resourceValues(forKeys: [.isDirectoryKey])
        let fileURLs: [URL]
        var exclusions = FolderScanExclusions()
        // An explicit list of paths (a Git source's tracked files) already
        // leaves out everything Git ignores.
        let gitIgnored = values.isDirectory == true && rules.respectGitIgnore && allowedRelativePaths == nil
            ? GitIgnoredPaths(rootURL: rootURL, lister: gitIgnore)
            : nil
        if values.isDirectory == true {
            try verifyDirectoryIsReadable(rootURL)
            fileURLs = try recursiveFiles(
                in: rootURL,
                allowedRelativePaths: allowedRelativePaths,
                excludedRelativePaths: excludedRelativePaths,
                knownFingerprints: knownFingerprints,
                rules: rules,
                gitIgnored: gitIgnored,
                exclusions: &exclusions,
                heartbeat: heartbeat
            )
        } else if CredentialFiles.isCredentialPath(rootURL.standardizedFileURL.path) {
            exclusions.add(.credential)
            fileURLs = []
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
            exclusions: exclusions,
            gitIgnoreFailures: gitIgnored?.failures ?? []
        )
    }

    private static func recursiveFiles(
        in rootURL: URL,
        allowedRelativePaths: Set<String>?,
        excludedRelativePaths: [String],
        knownFingerprints: [String: FileFingerprint],
        rules: FolderIndexingRules,
        gitIgnored: GitIgnoredPaths?,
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

        let paths = PathRules(rootURL: rootURL, excludedRelativePaths: excludedRelativePaths, rules: rules, gitIgnored: gitIgnored)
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
                let isDirectory = values?.isDirectory == true
                if let exclusion = paths.exclusion(relativePath: relativePath, isDirectory: isDirectory) {
                    if isDirectory {
                        enumerator.skipDescendants()
                        if exclusion == .credential { exclusions.add(.credential) }
                        if exclusion == .rule { exclusions.add(.excludedFolder) }
                        if exclusion == .gitIgnored { exclusions.add(.gitIgnored) }
                    } else if exclusion == .gitIgnored, values?.isRegularFile == true, isSupported(url) {
                        // Counted only when the scan would otherwise have
                        // considered it, as for the other file rules.
                        exclusions.add(.gitIgnored)
                    }
                    return
                }
                if rules.excludesDuplicateGitWorktrees, isDirectory, paths.isDuplicateWorktree(url) {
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
                    extensionName: url.pathExtension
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

    enum PathExclusion { case credential, rule, user, gitIgnored }

    /// What a scan leaves out by path, for one root: excluded directory names,
    /// build-output names next to a project marker, the source's own
    /// exclusions, and what Git ignores. Remembers which directories hold a
    /// project marker.
    final class PathRules {
        let rootURL: URL
        let excludedRelativePaths: [String]
        let rules: FolderIndexingRules
        let gitIgnored: GitIgnoredPaths?
        private let resolvedRoot: String
        /// The source is a credential folder, or sits inside one.
        private let rootIsCredentialFolder: Bool
        /// The root's own name: a source rooted at `.config` holds `gh`.
        private let rootName: [String]
        private var markerByDirectory: [String: Bool] = [:]

        init(rootURL: URL, excludedRelativePaths: [String], rules: FolderIndexingRules, gitIgnored: GitIgnoredPaths? = nil) {
            self.rootURL = rootURL
            self.excludedRelativePaths = excludedRelativePaths
            self.rules = rules
            self.gitIgnored = gitIgnored
            resolvedRoot = rootURL.standardizedFileURL.resolvingSymlinksInPath().path
            let rootComponents = resolvedRoot.split(separator: "/").map(String.init)
            rootIsCredentialFolder = CredentialFiles.liesInCredentialDirectory(rootComponents)
            rootName = rootComponents.suffix(1)
        }

        /// Why a path is left out: a component names an excluded directory, a
        /// build-output directory sits in a project, or the source's own
        /// exclusions name it. A user exclusion matches literally first (the
        /// item and everything under it), so an entry such as `Archive [2019]`
        /// keeps meaning that folder; an entry holding `*`, `?` or `[` then
        /// also matches as a pattern against the relative path or the name.
        /// Git is asked last, so a path the cheaper rules leave out never
        /// starts a Git process.
        func exclusion(relativePath: String, isDirectory: Bool) -> PathExclusion? {
            let components = relativePath.split(separator: "/").map(String.init)
            if rootIsCredentialFolder || CredentialFiles.liesInCredentialDirectory(rootName + components) {
                return .credential
            }
            if components.contains(where: rules.isExcludedDirectoryName) {
                return .rule
            }
            if isDirectory, let name = components.last, rules.isBuildOutputDirectoryName(name) {
                let parent = components.dropLast().joined(separator: "/")
                if directoryHoldsBuildMarker(relativePath: parent) { return .rule }
            }
            let normalizedPath = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let name = components.last ?? normalizedPath
            let isUserExcluded = excludedRelativePaths.contains { exclusion in
                let normalizedExclusion = exclusion.trimmingCharacters(in: CharacterSet(charactersIn: "/").union(.whitespaces))
                guard !normalizedExclusion.isEmpty else { return false }
                if normalizedPath == normalizedExclusion || normalizedPath.hasPrefix(normalizedExclusion + "/") {
                    return true
                }
                guard normalizedExclusion.contains(where: { "*?[".contains($0) }) else { return false }
                return LocalFileIndexer.matchesPattern(normalizedPath, normalizedExclusion)
                    || LocalFileIndexer.matchesPattern(name, normalizedExclusion)
            }
            if isUserExcluded { return .user }
            if let gitIgnored, gitIgnored.isIgnored(relativePath: normalizedPath, isDirectory: isDirectory) {
                return .gitIgnored
            }
            return nil
        }

        /// True when the directory at `relativePath`, or one above it, is
        /// left out by these rules.
        func isDirectoryOrAncestorExcluded(relativePath: String) -> Bool {
            let components = relativePath.split(separator: "/").map(String.init)
            for count in stride(from: 1, through: components.count, by: 1) {
                let prefix = components.prefix(count).joined(separator: "/")
                if exclusion(relativePath: prefix, isDirectory: true) != nil { return true }
            }
            return false
        }

        private func directoryHoldsBuildMarker(relativePath: String) -> Bool {
            if let known = markerByDirectory[relativePath] { return known }
            let url = relativePath.isEmpty ? rootURL : rootURL.appendingPathComponent(relativePath)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
            let holds = names.contains(where: rules.isBuildMarker(fileNamed:))
            markerByDirectory[relativePath] = holds
            return holds
        }

        /// True for a linked Git worktree that is verifiably another copy of
        /// a repository this scan also reads. All of these must hold:
        /// - its `.git` is a file reading `gitdir: <main>/.git/worktrees/<name>`
        ///   (a submodule's points into `.git/modules` and is kept);
        /// - `<main>/.git` is a directory and the admin directory
        ///   `<main>/.git/worktrees/<name>` exists, and its `gitdir` file
        ///   points back at this worktree's `.git` (a pruned or moved worktree,
        ///   or one whose main checkout is gone, is the only copy and is kept);
        /// - `<main>` is inside the scanned folder and is not itself left out
        ///   by these rules (Git ignoring it included), so the files are
        ///   indexed once from there.
        /// Only the two one-line pointer files are read.
        func isDuplicateWorktree(_ directoryURL: URL) -> Bool {
            let marker = directoryURL.appendingPathComponent(".git")
            guard let gitdir = Self.pointer(in: marker, prefix: "gitdir:") else { return false }
            let gitdirURL = gitdir.hasPrefix("/")
                ? URL(fileURLWithPath: gitdir)
                : directoryURL.appendingPathComponent(gitdir)
            let adminPath = gitdirURL.standardizedFileURL.path
            guard let range = adminPath.range(of: "/.git/worktrees/"),
                  !adminPath[range.upperBound...].isEmpty,
                  !adminPath[range.upperBound...].contains("/") else { return false }
            let mainPath = String(adminPath[..<range.lowerBound])
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: mainPath + "/.git", isDirectory: &isDirectory),
                  isDirectory.boolValue,
                  FileManager.default.fileExists(atPath: adminPath, isDirectory: &isDirectory),
                  isDirectory.boolValue else { return false }
            // The admin directory's `gitdir` names the worktree's `.git` file.
            let adminURL = URL(fileURLWithPath: adminPath, isDirectory: true)
            guard let backPointer = Self.pointer(in: adminURL.appendingPathComponent("gitdir"), prefix: nil) else { return false }
            let backURL = backPointer.hasPrefix("/")
                ? URL(fileURLWithPath: backPointer)
                : adminURL.appendingPathComponent(backPointer)
            guard Self.resolved(backURL) == Self.resolved(marker) else { return false }

            let main = Self.resolved(URL(fileURLWithPath: mainPath, isDirectory: true))
            guard main != Self.resolved(directoryURL) else { return false }
            if main == resolvedRoot { return true }
            let rootPrefix = resolvedRoot.hasSuffix("/") ? resolvedRoot : resolvedRoot + "/"
            guard main.hasPrefix(rootPrefix) else { return false }
            return !isDirectoryOrAncestorExcluded(relativePath: String(main.dropFirst(rootPrefix.count)))
        }

        private static func resolved(_ url: URL) -> String {
            url.standardizedFileURL.resolvingSymlinksInPath().path
        }

        /// The first line of a small pointer file, after `prefix` if given.
        private static func pointer(in url: URL, prefix: String?) -> String? {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true, (values.fileSize ?? 0) <= 4_096,
                  let handle = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? handle.close() }
            guard let data = try? handle.read(upToCount: 4_096),
                  let line = String(data: data, encoding: .utf8)?.split(whereSeparator: \.isNewline).first else { return nil }
            var value = Substring(line)
            if let prefix {
                guard value.hasPrefix(prefix) else { return nil }
                value = value.dropFirst(prefix.count)
            }
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    static func matchesPattern(_ value: String, _ pattern: String) -> Bool {
        value.lowercased().withCString { valueBytes in
            pattern.lowercased().withCString { patternBytes in
                fnmatch(patternBytes, valueBytes, 0) == 0
            }
        }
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
        return fileName.hasPrefix(".env.")
            // Never read: listed so that `rules.exclusion` counts them.
            || CredentialFiles.isCredentialFile(named: fileName)
            || extensionName.isEmpty
            || supportedExtensions.contains(extensionName)
            || certificateExtensions.contains(extensionName)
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
            let capped = capChunks(of: pages, limit: rules.chunkLimit(extensionName: extensionName))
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
        let capped = capChunks(of: [document], limit: rules.chunkLimit(extensionName: extensionName))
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
            guard remaining > 0 else { return (kept.map(markedIndexedInPart), true) }
            let chunks = chunker.chunks(for: StoredDocument(capping: document))
            if chunks.count <= remaining {
                kept.append(document)
                remaining -= chunks.count
                continue
            }
            kept.append(truncated(document, toChunks: remaining, chunker: chunker, chunks: chunks))
            return (kept.map(markedIndexedInPart), true)
        }
        return (kept, false)
    }

    /// Metadata `truncated` and a note on the title, which is what the
    /// model sees with each passage and what the embedding header carries, so
    /// an answer can say the file was only partly indexed.
    static let indexedInPartTitleSuffix = " (indexed in part)"

    private static func markedIndexedInPart(_ document: ConnectorDocument) -> ConnectorDocument {
        var metadata = document.metadata
        metadata["truncated"] = "true"
        return ConnectorDocument(
            id: document.id,
            connectorID: document.connectorID,
            externalID: document.externalID,
            title: document.title + indexedInPartTitleSuffix,
            text: document.text,
            sourceLabel: document.sourceLabel,
            createdAt: document.createdAt,
            modifiedAt: document.modifiedAt,
            metadata: metadata
        )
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
        "MacBrain needs permission to read this folder. Allow access in System Settings › Privacy & Security, then reauthorize."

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

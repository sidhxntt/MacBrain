import Foundation
import PDFKit

enum LocalFileIndexer {
    struct ScanResult: Sendable {
        let changedDocuments: [ConnectorDocument]
        let presentExternalIDs: [String]
        let fingerprints: [String: FileFingerprint]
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
    /// Dependency, build and tool-cache directories. Matched case-insensitively
    /// against every path component, so a virtual environment or build output
    /// nested anywhere in the tree is skipped without being enumerated.
    static let excludedDirectoryNames: Set<String> = [
        ".git", "node_modules", "build", ".build", "deriveddata", "dist", "vendor", "pods",
        ".venv", "venv", "__pycache__", "site-packages", "target", ".next", ".nuxt",
        ".turbo", ".cache", "coverage", ".gradle", ".idea"
    ]
    private static let maximumFileSize = 10 * 1_024 * 1_024
    private static let textSniffLength = 8 * 1_024

    static func documents(
        rootURL: URL,
        connectorID: UUID,
        sourceLabel: String,
        allowedRelativePaths: Set<String>? = nil,
        excludedRelativePaths: [String] = []
    ) throws -> [ConnectorDocument] {
        try scan(
            rootURL: rootURL,
            connectorID: connectorID,
            sourceLabel: sourceLabel,
            allowedRelativePaths: allowedRelativePaths,
            excludedRelativePaths: excludedRelativePaths
        ).changedDocuments
    }

    static func scan(
        rootURL: URL,
        connectorID: UUID,
        sourceLabel: String,
        knownFingerprints: [String: FileFingerprint] = [:],
        allowedRelativePaths: Set<String>? = nil,
        excludedRelativePaths: [String] = []
    ) throws -> ScanResult {
        // A large tree scans for minutes. Each loop reports liveness to the
        // sync watchdog and stops as soon as the sync is cancelled; without the
        // check a timed-out scan kept reading the whole tree in the background.
        let heartbeat = SyncHeartbeat.current
        try Task.checkCancellation()
        let values = try rootURL.resourceValues(forKeys: [.isDirectoryKey])
        let fileURLs: [URL]
        if values.isDirectory == true {
            try verifyDirectoryIsReadable(rootURL)
            fileURLs = try recursiveFiles(
                in: rootURL,
                allowedRelativePaths: allowedRelativePaths,
                excludedRelativePaths: excludedRelativePaths,
                knownFingerprints: knownFingerprints,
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
                    return
                }
                let documents: [ConnectorDocument]
                do {
                    documents = try self.documents(for: url, relativePath: relativePath, connectorID: connectorID, sourceLabel: sourceLabel)
                } catch {
                    // Leaving an indexed file out of the result removes it from
                    // the index. That is right for a file deleted since it was
                    // listed, and wrong for one that merely could not be read.
                    if knownFingerprints[key] != nil, !LocalFolderAccess.isMissingFile(error) {
                        readFailure = error
                    }
                    return
                }
                guard !documents.isEmpty else { return }
                let updatedFingerprint = fingerprint(for: url, documentExternalIDs: documents.map(\.externalID))
                fingerprints[key] = updatedFingerprint
                presentExternalIDs.append(contentsOf: updatedFingerprint.documentExternalIDs)
                changedDocuments.append(contentsOf: documents)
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
            fingerprints: fingerprints
        )
    }

    private static func recursiveFiles(
        in rootURL: URL,
        allowedRelativePaths: Set<String>?,
        excludedRelativePaths: [String],
        knownFingerprints: [String: FileFingerprint],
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
                if shouldExclude(relativePath: relativePath, excludedRelativePaths: excludedRelativePaths) {
                    if values?.isDirectory == true {
                        enumerator.skipDescendants()
                    }
                    return
                }
                if let allowedRelativePaths, values?.isDirectory == true,
                   !allowedRelativePaths.contains(where: { $0.hasPrefix(relativePath + "/") }) {
                    enumerator.skipDescendants()
                    return
                }
                guard allowedRelativePaths == nil || allowedRelativePaths?.contains(relativePath) == true,
                      let values, values.isRegularFile == true,
                      (values.fileSize ?? 0) <= maximumFileSize,
                      isSupported(url) else { return }
                files.append(url)
            }
            if let enumerationFailure {
                throw LocalFolderAccess.incompleteScanError(enumerationFailure)
            }
        }
        return files.sorted { $0.path < $1.path }
    }

    private static func shouldExclude(relativePath: String, excludedRelativePaths: [String]) -> Bool {
        let components = relativePath.split(separator: "/").map { $0.lowercased() }
        if components.contains(where: { excludedDirectoryNames.contains($0) }) { return true }
        let normalizedPath = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return excludedRelativePaths.contains { exclusion in
            let normalizedExclusion = exclusion.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return normalizedPath == normalizedExclusion || normalizedPath.hasPrefix(normalizedExclusion + "/")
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
        return fileName == ".env"
            || fileName.hasPrefix(".env.")
            || extensionName.isEmpty
            || supportedExtensions.contains(extensionName)
            || supportedSecretExtensions.contains(extensionName)
    }

    private static func documents(
        for url: URL,
        relativePath: String,
        connectorID: UUID,
        sourceLabel: String
    ) throws -> [ConnectorDocument] {
        let extensionName = url.pathExtension.lowercased()
        let resourceValues = try? url.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
        if extensionName == "pdf" {
            guard let document = PDFDocument(url: url) else {
                // PDFKit does not say why. Opening the file tells an
                // unreadable one, which throws, from one that is not a PDF.
                try FileHandle(forReadingFrom: url).close()
                return []
            }
            return pdfDocuments(
                pageTexts: (0..<document.pageCount).compactMap { document.page(at: $0)?.string },
                url: url,
                relativePath: relativePath,
                connectorID: connectorID,
                sourceLabel: sourceLabel,
                createdAt: resourceValues?.creationDate,
                modifiedAt: resourceValues?.contentModificationDate
            )
        }
        if extensionName.isEmpty, try !looksLikeText(url) { return [] }
        // Reading and decoding are separate steps: a file that cannot be read
        // throws, a file that is not UTF-8 is simply not indexed.
        guard let rawText = String(data: try Data(contentsOf: url), encoding: .utf8) else { return [] }
        let text = extensionName == "srt" || extensionName == "vtt" ? cleanCaptions(rawText) : rawText
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return [] }
        var completeMetadata = ["format": extensionName]
        completeMetadata["path"] = url.path
        completeMetadata["relativePath"] = relativePath
        return [ConnectorDocument(
            connectorID: connectorID,
            externalID: url.standardizedFileURL.path,
            title: title(for: trimmedText, fallback: url.deletingPathExtension().lastPathComponent),
            text: trimmedText,
            sourceLabel: sourceLabel,
            createdAt: resourceValues?.creationDate,
            modifiedAt: resourceValues?.contentModificationDate,
            metadata: completeMetadata
        )]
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

    private static func fingerprint(for url: URL, documentExternalIDs: [String]) -> FileFingerprint {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return FileFingerprint(
            byteCount: Int64(values?.fileSize ?? 0),
            modifiedAt: values?.contentModificationDate,
            documentExternalIDs: documentExternalIDs.sorted()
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

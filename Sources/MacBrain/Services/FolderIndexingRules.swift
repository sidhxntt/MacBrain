import Darwin
import Foundation

/// What a folder scan leaves out of the index, and how much of a file it keeps.
///
/// Most of a developer's folder is output nobody asks about: lock files,
/// minified bundles, generated code, data dumps. Indexing it multiplied the
/// first index by several times and filled the semantic budget with noise.
///
/// Rules work at two levels:
/// - by name and size, decided while the tree is listed, without opening the
///   file. A rule change shows up as files entering or leaving the scan's
///   fingerprints, which is the normal re-scan path: the next commit adds or
///   removes their documents.
/// - by content (line-length heuristics, the per-file chunk cap), decided when
///   a file is read. `contentRulesVersion` names them; when it changes, the
///   coordinator invalidates the source so every file is read again.
struct FolderIndexingRules: Sendable, Equatable {
    /// A file-name pattern (`fnmatch`, matched against the lowercased file
    /// name) and the reason it is left out. With `maximumBytes`, only files
    /// larger than that are left out.
    struct FileNameRule: Sendable, Equatable {
        let pattern: String
        let reason: FolderScanExclusionReason
        var maximumBytes: Int?
    }

    /// Dependency, build and tool-cache directories. Matched case-insensitively
    /// against every path component, so one nested anywhere in the tree is
    /// skipped without being listed.
    var excludedDirectoryNames: Set<String>
    /// Names that are build output only when their parent directory is a
    /// project (holds one of `buildMarkerPatterns`), such as `out/` next to a
    /// `package.json`. Anywhere else they are ordinary folders and indexed.
    var buildOutputDirectoryNames: Set<String>
    /// `fnmatch` patterns for the lowercased names of files that make a
    /// directory a project.
    var buildMarkerPatterns: [String]
    /// Checked in order; the first match decides the reason.
    var fileNameRules: [FileNameRule]
    /// Code, markup and data files larger than this are not read at all.
    var maximumTextFileBytes: Int
    /// Documents people read (PDFs and `documentExtensions`) keep a larger
    /// limit: a long manual or a book-length note is still a document.
    var maximumDocumentBytes: Int
    /// Prose formats given the document limits instead of the code ones.
    var documentExtensions: Set<String>
    /// A line longer than this (in characters) is machine-written.
    var longLineCharacters: Int
    /// A file is minified when at least this share of its bytes sits in long
    /// lines and it has fewer than `minifiedOrdinaryLineLimit` other lines.
    /// Judging by the share, not the mean line length, keeps a source file
    /// that embeds one large literal among its ordinary lines.
    var minifiedLongLineShare: Double
    var minifiedOrdinaryLineLimit: Int
    /// Files smaller than this are never judged by the line heuristic: a
    /// short one-line note is not minified output.
    var lineHeuristicMinimumBytes: Int
    /// Prose formats are exempt from the line heuristic, because a file that
    /// keeps each paragraph on one line has long lines and is exactly what
    /// people ask about. Minified output is code or data.
    var lineHeuristicExemptExtensions: Set<String>
    /// Chunks kept per code, markup or data file; the rest is not indexed.
    var maximumChunksPerFile: Int
    /// Chunks kept per document (a PDF across its pages, a long note).
    var maximumChunksPerDocument: Int
    /// Skips a linked Git worktree (`git worktree add`, which is how coding
    /// agents keep their checkouts) that is verifiably another copy of a
    /// repository the scan also reads. See `LocalFileIndexer.isDuplicateWorktree`.
    var excludesDuplicateGitWorktrees = true
    /// Skips every path Git reports as ignored in a work tree the scan enters
    /// (`.gitignore` at every level, `.git/info/exclude` and the global
    /// `core.excludesfile`). Ignored files are build output, local data and,
    /// often, secrets such as `.env`. When Git is missing or fails, the scan
    /// keeps every file, as without this rule. See `GitIgnoredPaths`.
    var respectGitIgnore = true

    static let standard = FolderIndexingRules(
        excludedDirectoryNames: [
            ".git", "node_modules", "build", ".build", "deriveddata", "dist", "vendor", "pods",
            ".venv", "venv", "__pycache__", "site-packages", "target", ".next", ".nuxt",
            ".turbo", ".cache", "coverage", ".gradle", ".idea",
            "__generated__", ".svelte-kit", ".parcel-cache", ".expo",
            ".output", ".vercel", ".netlify"
        ],
        buildOutputDirectoryNames: ["out", "generated"],
        buildMarkerPatterns: [
            "package.json", "makefile", "package.swift", "cargo.toml", "pyproject.toml",
            "build.gradle*", "pom.xml", "go.mod", "*.csproj", "tsconfig.json",
            "vite.config.*", "next.config.*"
        ],
        fileNameRules: [
            FileNameRule(pattern: "package-lock.json", reason: .lockFile),
            FileNameRule(pattern: "yarn.lock", reason: .lockFile),
            FileNameRule(pattern: "pnpm-lock.yaml", reason: .lockFile),
            FileNameRule(pattern: "podfile.lock", reason: .lockFile),
            FileNameRule(pattern: "cargo.lock", reason: .lockFile),
            FileNameRule(pattern: "poetry.lock", reason: .lockFile),
            FileNameRule(pattern: "gemfile.lock", reason: .lockFile),
            FileNameRule(pattern: "composer.lock", reason: .lockFile),
            FileNameRule(pattern: "*.lock", reason: .lockFile),
            FileNameRule(pattern: "*.min.js", reason: .generatedFile),
            FileNameRule(pattern: "*.min.css", reason: .generatedFile),
            FileNameRule(pattern: "*.map", reason: .generatedFile),
            FileNameRule(pattern: "*.bundle.js", reason: .generatedFile),
            FileNameRule(pattern: "*.chunk.js", reason: .generatedFile),
            FileNameRule(pattern: "*.csv", reason: .dataDump, maximumBytes: 256 * 1_024),
            FileNameRule(pattern: "*.tsv", reason: .dataDump, maximumBytes: 256 * 1_024),
            FileNameRule(pattern: "*.jsonl", reason: .dataDump, maximumBytes: 256 * 1_024),
            FileNameRule(pattern: "*.ndjson", reason: .dataDump, maximumBytes: 256 * 1_024),
            FileNameRule(pattern: "*.parquet", reason: .dataDump, maximumBytes: 256 * 1_024),
            FileNameRule(pattern: "*.sqlite*", reason: .dataDump, maximumBytes: 256 * 1_024),
            FileNameRule(pattern: "*.db", reason: .dataDump, maximumBytes: 256 * 1_024),
            FileNameRule(pattern: "*.json", reason: .dataDump, maximumBytes: 512 * 1_024)
        ],
        maximumTextFileBytes: 1 * 1_024 * 1_024,
        maximumDocumentBytes: 10 * 1_024 * 1_024,
        documentExtensions: ["md", "markdown", "txt"],
        longLineCharacters: 1_000,
        minifiedLongLineShare: 0.8,
        minifiedOrdinaryLineLimit: 50,
        lineHeuristicMinimumBytes: 4 * 1_024,
        lineHeuristicExemptExtensions: ["md", "markdown", "txt"],
        maximumChunksPerFile: 200,
        maximumChunksPerDocument: 1_000
    )

    /// Names the rules that are applied while a file is read. Name and size
    /// rules are not part of it: their effect is visible in the fingerprints.
    var contentRulesVersion: String {
        [
            "folder-content-v3",
            "long\(longLineCharacters)",
            "share\(Int((minifiedLongLineShare * 100).rounded()))",
            "ordinary\(minifiedOrdinaryLineLimit)",
            "min\(lineHeuristicMinimumBytes)",
            "exempt:\(lineHeuristicExemptExtensions.sorted().joined(separator: ","))",
            "documents:\(documentExtensions.sorted().joined(separator: ","))",
            "chunks\(maximumChunksPerFile)",
            "documentchunks\(maximumChunksPerDocument)",
            "chunker\(DocumentChunker.version)"
        ].joined(separator: "|")
    }

    func isExcludedDirectoryName(_ name: String) -> Bool {
        excludedDirectoryNames.contains(name.lowercased())
    }

    func isBuildOutputDirectoryName(_ name: String) -> Bool {
        buildOutputDirectoryNames.contains(name.lowercased())
    }

    func isBuildMarker(fileNamed name: String) -> Bool {
        let lowered = name.lowercased()
        return buildMarkerPatterns.contains { Self.matches(lowered, pattern: $0) }
    }

    /// Whether a file of this extension is read under the document limits.
    func isDocument(extensionName: String) -> Bool {
        let lowered = extensionName.lowercased()
        return lowered == "pdf" || documentExtensions.contains(lowered)
    }

    func chunkLimit(extensionName: String) -> Int {
        isDocument(extensionName: extensionName) ? maximumChunksPerDocument : maximumChunksPerFile
    }

    /// The reason a file is left out by its name and size, or nil to keep it.
    func exclusion(forFileNamed fileName: String, byteCount: Int, extensionName: String) -> FolderScanExclusionReason? {
        let name = fileName.lowercased()
        if CredentialFiles.isCredentialFile(named: name) { return .credential }
        for rule in fileNameRules where Self.matches(name, pattern: rule.pattern) {
            if let maximumBytes = rule.maximumBytes {
                if byteCount > maximumBytes { return rule.reason }
                // A small file of a size-limited kind is judged by the rest.
                break
            }
            return rule.reason
        }
        let limit = isDocument(extensionName: extensionName) ? maximumDocumentBytes : maximumTextFileBytes
        if byteCount > limit { return .tooLarge }
        return nil
    }

    /// The reason a text file is left out by its content, or nil to keep it.
    /// Reads the bytes once; nothing is decoded.
    func exclusion(forText data: Data, extensionName: String) -> FolderScanExclusionReason? {
        if CredentialFiles.holdsCredentials(data, extensionName: extensionName) { return .credential }
        guard data.count >= lineHeuristicMinimumBytes,
              !lineHeuristicExemptExtensions.contains(extensionName.lowercased()) else { return nil }
        var longLineBytes = 0
        var ordinaryLines = 0
        var lineBytes = 0
        var lineCharacters = 0
        func endLine() {
            if lineCharacters > longLineCharacters {
                longLineBytes += lineBytes
            } else if lineBytes > 0 {
                ordinaryLines += 1
            }
            lineBytes = 0
            lineCharacters = 0
        }
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for byte in bytes {
                lineBytes += 1
                if byte == 0x0A {
                    endLine()
                } else if byte & 0xC0 != 0x80 {
                    // Count scalars, not bytes: a UTF-8 continuation byte is 10xxxxxx.
                    lineCharacters += 1
                }
            }
        }
        endLine()
        let share = Double(longLineBytes) / Double(max(1, data.count))
        if share >= minifiedLongLineShare, ordinaryLines < minifiedOrdinaryLineLimit { return .minifiedText }
        return nil
    }

    private static func matches(_ name: String, pattern: String) -> Bool {
        name.withCString { nameBytes in
            pattern.withCString { patternBytes in
                fnmatch(patternBytes, nameBytes, 0) == 0
            }
        }
    }
}

/// Why a folder scan left something out of the index, or kept only part of it.
enum FolderScanExclusionReason: String, Codable, CaseIterable, Sendable {
    /// A dependency, build or generated-output directory, skipped unlisted.
    /// Counted per directory: what is inside is never enumerated.
    case excludedFolder
    case lockFile
    case generatedFile
    case dataDump
    case tooLarge
    case minifiedText
    /// A linked Git worktree of a repository inside the same folder, skipped
    /// unlisted. Counted per worktree.
    case duplicateWorktree
    /// A file or folder Git ignores in its work tree. A folder is skipped
    /// unlisted and counted once.
    case gitIgnored
    /// A credential file, or a folder of them, never indexed. A folder is
    /// skipped unlisted and counted once. See `CredentialFiles`.
    case credential
    /// Not left out: indexed up to the per-file chunk cap.
    case truncatedFile

    /// Counts-only label for the scan log.
    var logLabel: String {
        switch self {
        case .excludedFolder: "excluded_folders"
        case .duplicateWorktree: "duplicate_worktrees"
        case .gitIgnored: "git_ignored"
        case .credential: "credentials"
        case .lockFile: "lock_files"
        case .generatedFile: "generated_files"
        case .dataDump: "data_dumps"
        case .tooLarge: "too_large"
        case .minifiedText: "minified"
        case .truncatedFile: "truncated"
        }
    }
}

/// Per-reason counts from one folder scan. Counts only, never names.
struct FolderScanExclusions: Codable, Equatable, Sendable {
    private(set) var counts: [String: Int] = [:]

    init() {}

    subscript(reason: FolderScanExclusionReason) -> Int {
        counts[reason.rawValue] ?? 0
    }

    mutating func add(_ reason: FolderScanExclusionReason, count: Int = 1) {
        guard count > 0 else { return }
        counts[reason.rawValue, default: 0] += count
    }

    /// Low-value files left out (lock files, generated, data dumps, minified).
    /// Files too large to read are counted apart: they may be worth having.
    var skippedFileCount: Int {
        FolderScanExclusionReason.allCases
            .filter { ![.excludedFolder, .duplicateWorktree, .gitIgnored, .credential, .truncatedFile, .tooLarge].contains($0) }
            .reduce(0) { $0 + self[$1] }
    }

    var isEmpty: Bool { counts.values.allSatisfy { $0 == 0 } }

    /// "excluded_folders 3, lock_files 2, …" with every reason, for the log.
    var logDescription: String {
        FolderScanExclusionReason.allCases
            .map { "\($0.logLabel) \(self[$0])" }
            .joined(separator: ", ")
    }

    /// One line for the source card.
    var summary: String? {
        var parts: [String] = []
        let skipped = skippedFileCount
        if skipped > 0 {
            parts.append("\(skipped.formatted()) low-value \(skipped == 1 ? "file" : "files") skipped")
        }
        let tooLarge = self[.tooLarge]
        if tooLarge > 0 {
            parts.append("\(tooLarge.formatted()) \(tooLarge == 1 ? "file" : "files") too large to index")
        }
        let folders = self[.excludedFolder]
        if folders > 0 {
            parts.append("\(folders.formatted()) dependency, build or tool \(folders == 1 ? "folder" : "folders") skipped")
        }
        let worktrees = self[.duplicateWorktree]
        if worktrees > 0 {
            parts.append("\(worktrees.formatted()) duplicate Git \(worktrees == 1 ? "worktree" : "worktrees") skipped")
        }
        let ignored = self[.gitIgnored]
        if ignored > 0 {
            parts.append(ignored == 1 ? "1 Git-ignored file or folder skipped" : "\(ignored.formatted()) Git-ignored files and folders skipped")
        }
        let credentials = self[.credential]
        if credentials > 0 {
            parts.append("\(credentials.formatted()) credential \(credentials == 1 ? "file or folder" : "files and folders") never indexed")
        }
        let truncated = self[.truncatedFile]
        if truncated > 0 {
            parts.append("\(truncated.formatted()) long \(truncated == 1 ? "file" : "files") indexed in part")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

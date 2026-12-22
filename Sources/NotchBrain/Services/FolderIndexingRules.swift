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

    /// Dependency, build, tool-cache and generated-output directories. Matched
    /// case-insensitively against every path component, so one nested anywhere
    /// in the tree is skipped without being listed.
    var excludedDirectoryNames: Set<String>
    /// Checked in order; the first match decides the reason.
    var fileNameRules: [FileNameRule]
    /// Code and text files larger than this are not read at all.
    var maximumTextFileBytes: Int
    /// PDFs keep their own, larger limit: a long manual is still a document.
    var maximumPDFBytes: Int
    /// A text file whose average line is longer than this (in characters) is
    /// minified or machine-written.
    var maximumAverageLineLength: Int
    /// A text file with fewer line breaks than this per 4 KiB is one blob.
    var minimumLineBreaksPer4KiB: Int
    /// Files smaller than this are never judged by the line heuristics: a
    /// short one-line note is not minified output.
    var lineHeuristicMinimumBytes: Int
    /// Prose formats are exempt from the line heuristics, because a file that
    /// keeps each paragraph on one line has long lines and is exactly what
    /// people ask about. Minified output is code or data.
    var lineHeuristicExemptExtensions: Set<String>
    /// Chunks kept per code or text file; the rest of the file is not indexed.
    var maximumChunksPerFile: Int
    /// Chunks kept per PDF, across its pages.
    var maximumChunksPerPDF: Int
    /// Skips a linked Git worktree (`git worktree add`, which is how coding
    /// agents keep their checkouts) when the repository it belongs to is also
    /// inside the scanned folder: it is another copy of files the scan
    /// already reads. Submodules and worktrees of repositories elsewhere are
    /// kept.
    var excludesDuplicateGitWorktrees = true

    static let standard = FolderIndexingRules(
        excludedDirectoryNames: [
            ".git", "node_modules", "build", ".build", "deriveddata", "dist", "vendor", "pods",
            ".venv", "venv", "__pycache__", "site-packages", "target", ".next", ".nuxt",
            ".turbo", ".cache", "coverage", ".gradle", ".idea",
            "generated", "__generated__", ".svelte-kit", ".parcel-cache", ".expo", "out",
            ".output", ".vercel", ".netlify"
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
        maximumPDFBytes: 10 * 1_024 * 1_024,
        maximumAverageLineLength: 500,
        minimumLineBreaksPer4KiB: 2,
        lineHeuristicMinimumBytes: 4 * 1_024,
        lineHeuristicExemptExtensions: ["md", "markdown", "txt"],
        maximumChunksPerFile: 200,
        maximumChunksPerPDF: 1_000
    )

    /// Names the rules that are applied while a file is read. Name and size
    /// rules are not part of it: their effect is visible in the fingerprints.
    var contentRulesVersion: String {
        [
            "folder-content-v1",
            "line\(maximumAverageLineLength)",
            "breaks\(minimumLineBreaksPer4KiB)",
            "min\(lineHeuristicMinimumBytes)",
            "exempt:\(lineHeuristicExemptExtensions.sorted().joined(separator: ","))",
            "chunks\(maximumChunksPerFile)",
            "pdfchunks\(maximumChunksPerPDF)",
            "chunker\(DocumentChunker.version)"
        ].joined(separator: "|")
    }

    func isExcludedDirectoryName(_ name: String) -> Bool {
        excludedDirectoryNames.contains(name.lowercased())
    }

    /// The reason a file is left out by its name and size, or nil to keep it.
    func exclusion(forFileNamed fileName: String, byteCount: Int, isPDF: Bool) -> FolderScanExclusionReason? {
        let name = fileName.lowercased()
        for rule in fileNameRules where Self.matches(name, pattern: rule.pattern) {
            if let maximumBytes = rule.maximumBytes {
                if byteCount > maximumBytes { return rule.reason }
                // A small file of a size-limited kind is judged by the rest.
                break
            }
            return rule.reason
        }
        if byteCount > (isPDF ? maximumPDFBytes : maximumTextFileBytes) { return .tooLarge }
        return nil
    }

    /// The reason a text file is left out by its content, or nil to keep it.
    /// Reads the bytes once; nothing is decoded.
    func exclusion(forText data: Data, extensionName: String) -> FolderScanExclusionReason? {
        guard data.count >= lineHeuristicMinimumBytes,
              !lineHeuristicExemptExtensions.contains(extensionName.lowercased()) else { return nil }
        var lineBreaks = 0
        var characters = 0
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for byte in bytes {
                if byte == 0x0A { lineBreaks += 1 }
                // Count scalars, not bytes: a UTF-8 continuation byte is 10xxxxxx.
                if byte & 0xC0 != 0x80 { characters += 1 }
            }
        }
        let lines = lineBreaks + 1
        if characters / lines > maximumAverageLineLength { return .minifiedText }
        // Fewer than `minimumLineBreaksPer4KiB` per 4 KiB, without rounding.
        if lineBreaks * 4_096 < minimumLineBreaksPer4KiB * data.count { return .fewLineBreaks }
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
    case fewLineBreaks
    /// A linked Git worktree of a repository inside the same folder, skipped
    /// unlisted. Counted per worktree.
    case duplicateWorktree
    /// Not left out: indexed up to the per-file chunk cap.
    case truncatedFile

    /// Counts-only label for the scan log.
    var logLabel: String {
        switch self {
        case .excludedFolder: "excluded_folders"
        case .duplicateWorktree: "duplicate_worktrees"
        case .lockFile: "lock_files"
        case .generatedFile: "generated_files"
        case .dataDump: "data_dumps"
        case .tooLarge: "too_large"
        case .minifiedText: "minified"
        case .fewLineBreaks: "few_line_breaks"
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

    /// Files left out entirely, for any reason.
    var skippedFileCount: Int {
        FolderScanExclusionReason.allCases
            .filter { $0 != .excludedFolder && $0 != .duplicateWorktree && $0 != .truncatedFile }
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
        let folders = self[.excludedFolder]
        if folders > 0 {
            parts.append("\(folders.formatted()) dependency, build or tool \(folders == 1 ? "folder" : "folders") skipped")
        }
        let worktrees = self[.duplicateWorktree]
        if worktrees > 0 {
            parts.append("\(worktrees.formatted()) duplicate Git \(worktrees == 1 ? "worktree" : "worktrees") skipped")
        }
        let truncated = self[.truncatedFile]
        if truncated > 0 {
            parts.append("\(truncated.formatted()) long \(truncated == 1 ? "file" : "files") indexed in part")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

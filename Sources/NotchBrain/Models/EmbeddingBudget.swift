import Foundation

/// The semantic-index budget of a folder source.
///
/// A large folder can hold far more passages than are worth a vector each.
/// Its documents are ranked (`EmbeddingPriority`), embedded in that order, and
/// only the leading ones up to `chunkLimit` passages are embedded at all. The
/// rest stay searchable by keyword. The ranking is stored per document
/// (`embedding_priority`) and refreshed whenever the source's verified content
/// changes (`NotchBrainDatabase.refreshEmbeddingBudgets`).
struct EmbeddingBudgetSummary: Equatable, Sendable {
    var chunkLimit: Int
    /// Live chunks of the source when it was last ranked.
    var liveChunkCount: Int
    /// Of those, the chunks of documents that fit in the budget.
    var budgetedChunkCount: Int

    var isLimited: Bool { liveChunkCount > chunkLimit }
}

enum EmbeddingBudget {
    /// Source kinds whose chunks are ranked and capped.
    static let budgetedKinds: Set<SourceConnectorKind> = [.folder]
    static let defaultFolderChunkLimit = 150_000
    /// `defaults write com.macbrain.app MacBrain.Indexing.folderEmbeddingChunkLimit <n>`
    /// changes the cap without a rebuild; values below 1 are ignored.
    static let folderChunkLimitDefaultsKey = "MacBrain.Indexing.folderEmbeddingChunkLimit"

    static func folderChunkLimit(defaults: UserDefaults) -> Int {
        let configured = defaults.integer(forKey: folderChunkLimitDefaultsKey)
        return configured > 0 ? configured : defaultFolderChunkLimit
    }
}

/// The order folder documents are embedded in: READMEs, documentation and
/// prose first, then source code, then everything else (configuration, data,
/// markup); within each group the most recently modified first.
enum EmbeddingPriority {
    enum Tier: Int, Sendable {
        case documentation = 0
        case sourceCode = 1
        case other = 2
    }

    static let documentationExtensions: Set<String> = [
        "md", "markdown", "txt", "rst", "adoc", "org", "pdf", "srt", "vtt"
    ]
    static let documentationDirectoryNames: Set<String> = ["docs", "doc", "documentation"]
    static let sourceCodeExtensions: Set<String> = [
        "swift", "m", "mm", "c", "h", "cpp", "hpp", "cc", "js", "jsx", "ts", "tsx",
        "py", "rb", "go", "rs", "java", "kt", "kts", "cs", "php", "sh", "zsh", "fish", "sql"
    ]

    /// A folder document's external ID is its file path, with `#page-N` for a
    /// PDF page.
    static func tier(forExternalID externalID: String) -> Tier {
        let path = externalID.split(separator: "#", maxSplits: 1).first.map(String.init) ?? externalID
        let components = path.split(separator: "/").map { $0.lowercased() }
        let fileName = components.last ?? ""
        let extensionName = fileName.contains(".")
            ? String(fileName.split(separator: ".").last ?? "")
            : ""
        if fileName.hasPrefix("readme")
            || documentationExtensions.contains(extensionName)
            || components.dropLast().contains(where: documentationDirectoryNames.contains) {
            return .documentation
        }
        if sourceCodeExtensions.contains(extensionName) || fileName == "makefile" {
            return .sourceCode
        }
        return .other
    }

    /// Smaller sorts first. The tier decides; within a tier, a later
    /// modification date sorts earlier. A document with no date sorts last in
    /// its tier.
    static func key(externalID: String, modifiedAt: Date?) -> Int {
        let span = 10_000_000_000
        let seconds = Int((modifiedAt?.timeIntervalSince1970 ?? 0).rounded(.down))
        let clamped = min(max(seconds, 0), span - 1)
        return tier(forExternalID: externalID).rawValue * span + (span - 1 - clamped)
    }
}

/// Where an embedding pass over a ranked source has got to.
struct EmbeddingPriorityPosition: Equatable, Sendable {
    let priority: Int
    let documentID: String
}

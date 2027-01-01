import Foundation

/// What MacBrain's database takes on the disk.
struct StorageUsage: Equatable, Sendable {
    let totalBytes: Int64
    /// Left behind by deleted and replaced content. SQLite reuses it but does
    /// not give it back by itself.
    let unusedBytes: Int64
    let savedAnswerCount: Int

    /// Little enough to leave alone.
    static let worthFreeing: Int64 = 100_000_000

    var canFreeSpace: Bool { unusedBytes >= Self.worthFreeing }
}

enum StorageError: LocalizedError {
    case notEnoughFreeSpace(Int64)

    var errorDescription: String? {
        switch self {
        case .notEnoughFreeSpace(let bytes):
            "this needs \(bytes.formatted(.byteCount(style: .file))) free on your Mac for a moment."
        }
    }
}

import Foundation

/// The space MacBrain takes, and the two ways to get some of it back.
@MainActor
final class StorageStore: ObservableObject {
    @Published private(set) var usage: StorageUsage?
    @Published private(set) var isFreeingSpace = false
    @Published private(set) var message: String?

    private let database: MacBrainDatabase?

    init(database: MacBrainDatabase?) {
        self.database = database
    }

    func reload() async {
        usage = try? await database?.storageUsage()
    }

    func removeSavedAnswers() async {
        try? await database?.removeCachedResponses()
        await reload()
    }

    func freeSpace() async {
        guard let database, !isFreeingSpace else { return }
        isFreeingSpace = true
        defer { isFreeingSpace = false }
        let before = usage?.totalBytes ?? 0
        do {
            try await database.releaseUnusedSpace()
            await reload()
            let freed = max(0, before - (usage?.totalBytes ?? before))
            message = "Freed \(freed.formatted(.byteCount(style: .file)))."
        } catch {
            message = "The space could not be freed: \(error.localizedDescription)"
        }
    }
}

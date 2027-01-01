import Combine
import Foundation

/// What the chat shows around an answer besides its text: contact names, the
/// passages behind its sources, and the user's ratings.
@MainActor
final class AnswerSupportStore: ObservableObject {
    @Published private(set) var names = ContactDirectory.empty
    @Published private(set) var feedback: [UUID: AnswerFeedback] = [:]

    private let sources: LocalSourceRepository?
    private let feedbackRepository: (any AnswerFeedbackPersisting)?
    private var saving: Task<Void, Never>?
    private var hasLoadedFeedback = false

    init(sources: LocalSourceRepository? = nil, feedbackRepository: (any AnswerFeedbackPersisting)? = nil) {
        self.sources = sources
        self.feedbackRepository = feedbackRepository
        // Without a file to read there is nothing a save could overwrite.
        hasLoadedFeedback = feedbackRepository == nil
    }

    // MARK: Names and passages

    /// Reads the connected Contacts again. Contacts that are not connected,
    /// or whose access was withdrawn, give no names.
    func refreshNames() async {
        guard let sources else { return }
        let contacts = await sources.eligibleContacts()
        showNames(await Task.detached(priority: .utility) { ContactDirectory(contacts: contacts) }.value)
    }

    func showNames(_ directory: ContactDirectory) {
        if directory != names { names = directory }
    }

    /// The cited passage for a source without a place to open, or `nil` when
    /// it is no longer indexed or its source is not accessible any more.
    /// Fallbacks of earlier versions stored their chunks in another order
    /// than their sources, so a passage of another record is not shown.
    func excerpt(for source: AnswerSource) async -> String? {
        guard let sources, !source.chunkIDs.isEmpty else { return nil }
        let evidence = await sources.citedEvidence(chunkIDs: Array(source.chunkIDs.prefix(1))).evidence
        guard let cited = evidence.first, source.isTitled(cited.sourceTitle) else { return nil }
        let excerpt = ExcerptText.shortened(cited.excerpt, limit: 420)
        guard !excerpt.isEmpty else { return nil }
        return source.kind == .messages ? names.replacingHandles(in: excerpt) : excerpt
    }

    // MARK: Ratings

    func loadFeedback() async {
        guard let feedbackRepository, let stored = try? await feedbackRepository.load() else { return }
        // A rating given before the file was read is newer than the file.
        feedback = Dictionary(stored.map { ($0.messageID, $0) }, uniquingKeysWith: { first, _ in first })
            .merging(feedback) { _, current in current }
        hasLoadedFeedback = true
    }

    /// Rates an answer; the rating it already has takes it back.
    func toggle(_ rating: AnswerFeedback.Rating, for messageID: UUID) {
        if feedback[messageID]?.rating == rating {
            feedback[messageID] = nil
        } else {
            feedback[messageID] = AnswerFeedback(
                messageID: messageID, rating: rating, note: feedback[messageID]?.note ?? ""
            )
        }
        save()
    }

    func setNote(_ note: String, for messageID: UUID) {
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var rated = feedback[messageID], rated.note != note else { return }
        rated.note = note
        rated.updatedAt = .now
        feedback[messageID] = rated
        save()
    }

    /// Drops the ratings of messages that are being deleted.
    func forget(_ messageIDs: some Sequence<UUID>) {
        let forgotten = Set(messageIDs)
        let kept = feedback.filter { !forgotten.contains($0.key) }
        guard kept.count != feedback.count else { return }
        feedback = kept
        save()
    }

    func removeAllFeedback() {
        feedback = [:]
        save()
    }

    /// Returns once every rating so far is on disk.
    func waitForSaves() async { await saving?.value }

    private func save() {
        guard let feedbackRepository else { return }
        let previous = saving
        saving = Task {
            await previous?.value
            // Never replace a file that has not been read yet.
            if !hasLoadedFeedback { await loadFeedback() }
            guard hasLoadedFeedback else { return }
            try? await feedbackRepository.save(feedback.values.sorted { $0.updatedAt < $1.updatedAt })
        }
    }
}

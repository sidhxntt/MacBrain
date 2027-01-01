import Foundation

protocol AnswerFeedbackPersisting: Sendable {
    func load() async throws -> [AnswerFeedback]
    func save(_ feedback: [AnswerFeedback]) async throws
}

/// Keeps answer ratings in one file next to the database, readable by the
/// user only. Nothing sends it anywhere.
actor AnswerFeedbackRepository: AnswerFeedbackPersisting {
    private let fileURL: URL

    init(fileURL: URL = AnswerFeedbackRepository.defaultFileURL) {
        self.fileURL = fileURL
    }

    static var defaultFileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacBrain", isDirectory: true)
            .appendingPathComponent("answer-feedback.json")
    }

    func load() throws -> [AnswerFeedback] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        return try JSONDecoder().decode([AnswerFeedback].self, from: Data(contentsOf: fileURL))
    }

    func save(_ feedback: [AnswerFeedback]) throws {
        guard !feedback.isEmpty else {
            if FileManager.default.fileExists(atPath: fileURL.path) { try FileManager.default.removeItem(at: fileURL) }
            return
        }
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(feedback).write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}

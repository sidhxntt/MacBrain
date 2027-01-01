import Foundation

struct OnboardingReadySummary: Equatable, Sendable {
    /// A connected source was read to its end, also when it held nothing.
    let hasSearchableSource: Bool
    /// Questions about the sources that can be searched now, at most four; none
    /// without a source.
    let exampleQuestions: [String]
}

enum OnboardingPresentation {
    private static let maximumQuestions = 4

    static func readySummary(
        records: [ConnectorRecord],
        healthBySourceID: [UUID: ConnectorIndexHealth]
    ) -> OnboardingReadySummary {
        let readable = Set(records.compactMap { record -> SourceConnectorKind? in
            switch ConnectorPresentationState(record: record, health: healthBySourceID[record.id]) {
            case .ready, .refreshing, .empty: record.kind
            default: nil
            }
        })
        // One about each source, then a second one where there is room.
        let questions = SourceConnectorKind.allCases.filter(readable.contains).map(exampleQuestions)
        let ordered = questions.compactMap(\.first) + questions.flatMap { $0.dropFirst() }
        return OnboardingReadySummary(
            hasSearchableSource: !readable.isEmpty,
            exampleQuestions: Array(ordered.prefix(maximumQuestions))
        )
    }

    /// Ones that were tried and answered well on a real index.
    private static func exampleQuestions(for kind: SourceConnectorKind) -> [String] {
        switch kind {
        case .appleNotes: ["Which notes did I edit this week?", "How many notes do I have?"]
        case .appleMail: ["How many emails did I get today?", "Which emails did I get yesterday?"]
        case .calendar: ["What’s on my calendar this week?", "What’s on my calendar today?"]
        case .reminders: ["What reminders are due this week?", "How many reminders do I have?"]
        case .contacts: ["How many contacts do I have?"]
        case .browserProfile: ["Which pages did I visit today?"]
        case .messages: ["How many messages did I get this week?", "What messages did I get today?"]
        case .photos: ["How many photos do I have?"]
        case .books: ["How many books do I have?"]
        case .folder: ["How many files do I have?"]
        case .gitRepository: []
        }
    }
}

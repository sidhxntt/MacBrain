import XCTest
@testable import MacBrain

/// How accepted evidence is laid out in the model prompt (scale diagnosis 3,
/// RC2): own small records before bulk ones, long bulk excerpts cut around
/// the question's words, and the conflict rule in the instructions.
/// Synthetic data only.
final class EvidencePresentationTests: XCTestCase {
    private var directory: URL?

    override func tearDown() {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        directory = nil
        super.tearDown()
    }

    // MARK: Order

    func testOwnRecordsComeBeforeBulkBlocksEachGroupInItsOrder() {
        let items = [
            Self.item(1, kind: .appleMail, excerpt: "Mail one."),
            Self.item(2, kind: .reminders, excerpt: "Reminder."),
            Self.item(3, kind: .folder, excerpt: "File."),
            Self.item(4, kind: .appleNotes, excerpt: "Note."),
            Self.item(5, kind: .browserProfile, excerpt: "Page."),
        ]
        let result = EvidencePresentation.arranged(Self.result(items), query: "anything")

        XCTAssertEqual(
            result.evidence.map(\.chunkID),
            [items[1], items[3], items[0], items[2], items[4]].map(\.chunkID)
        )
        XCTAssertEqual(result.evidence.map(\.citationID), ["S1", "S2", "S3", "S4", "S5"], "IDs follow the new order.")
        XCTAssertEqual(result.evidence.map(\.excerpt), ["Reminder.", "Note.", "Mail one.", "File.", "Page."])
        XCTAssertEqual(result.rankedCandidates, Self.result(items).rankedCandidates, "The candidates are the search's.")
    }

    /// A dated question's records of its dates, which the gate put first,
    /// stay first though they are mail (`DatedRecordKindsTests` end to end).
    func testLeadingRecordsStayFirstWhateverTheirKind() {
        let items = [
            Self.item(1, kind: .appleMail, excerpt: "Dated mail."),
            Self.item(2, kind: .folder, excerpt: "Dated file."),
            Self.item(3, kind: .appleMail, excerpt: "Other mail."),
            Self.item(4, kind: .reminders, excerpt: "Reminder."),
        ]
        let result = EvidencePresentation.arranged(Self.result(items), query: "parcel", leadingCount: 2)
        XCTAssertEqual(result.evidence.map(\.chunkID), [items[0], items[1], items[3], items[2]].map(\.chunkID))
        XCTAssertEqual(result.evidence.map(\.citationID), ["S1", "S2", "S3", "S4"])
    }

    func testEvidenceAlreadyInOrderKeepsItsCitationIDs() {
        let items = [
            Self.item(1, kind: .appleNotes, excerpt: "Note."),
            Self.item(3, kind: .appleMail, excerpt: "Mail."),
        ]
        let input = Self.result(items)
        XCTAssertEqual(EvidencePresentation.arranged(input, query: "note"), input)
        XCTAssertEqual(EvidencePresentation.arranged(.empty, query: "note"), .empty)
    }

    // MARK: Bulk excerpts

    func testLongBulkExcerptIsCutAroundTheQuestionsWords() throws {
        let excerpt = Self.longMail(fact: "The preview server staging gateway port moved to 9443 on Monday.")
        let mail = Self.item(1, kind: .appleMail, excerpt: excerpt, startOffset: 40)
        let note = Self.item(2, kind: .appleNotes, excerpt: "Unrelated note.")
        let result = EvidencePresentation.arranged(
            Self.result([mail, note]),
            query: "What staging gateway port does my preview server use?"
        )

        let cut = try XCTUnwrap(result.evidence.first { $0.chunkID == mail.chunkID })
        XCTAssertTrue(cut.excerpt.contains("9443"), "The fact next to the question's words stays.")
        XCTAssertTrue(cut.excerpt.hasPrefix(EvidencePresentation.leadingCutMarker))
        XCTAssertTrue(cut.excerpt.hasSuffix(EvidencePresentation.trailingCutMarker))
        XCTAssertFalse(cut.excerpt.contains("Opening"), "The far start of the mail is cut.")
        XCTAssertFalse(cut.excerpt.contains("Closing"), "The far end of the mail is cut.")
        let kept = cut.excerpt
            .dropFirst(EvidencePresentation.leadingCutMarker.count)
            .dropLast(EvidencePresentation.trailingCutMarker.count)
        XCTAssertLessThanOrEqual(kept.count, EvidencePresentation.bulkWindowCharacters + 2 * EvidencePresentation.boundarySearchCharacters)
        XCTAssertGreaterThanOrEqual(kept.count, EvidencePresentation.bulkWindowCharacters - 2)
        XCTAssertFalse(kept.first?.isWhitespace ?? true)
        XCTAssertFalse(kept.last?.isWhitespace ?? true)

        // The offsets are those of the kept text inside the chunk.
        let chunk = String(repeating: "x", count: 40) + excerpt
        let utf16 = Array(chunk.utf16)
        let range = utf16[cut.startOffset..<cut.endOffset]
        XCTAssertEqual(String(decoding: range, as: UTF16.self), String(kept))
        XCTAssertEqual(result.evidence.first?.chunkID, note.chunkID, "The note still leads.")
    }

    func testBulkExcerptWithoutTheQuestionsWordsShortOrAloneStaysWhole() {
        let long = Self.longMail(fact: "Nothing that was asked about is written here.")
        let note = Self.item(9, kind: .appleNotes, excerpt: "Note.")
        let query = "staging gateway port"
        // None of the question's words: there is no telling where its fact is.
        let unmatched = Self.item(1, kind: .appleMail, excerpt: long)
        XCTAssertEqual(
            EvidencePresentation.arranged(Self.result([note, unmatched]), query: query).evidence.last?.excerpt,
            long
        )
        // Short enough already.
        let short = String(long.prefix(EvidencePresentation.bulkWindowCharacters + EvidencePresentation.minimumTrimSavingCharacters - 9)) + " gateway"
        let shortItem = Self.item(2, kind: .folder, excerpt: short)
        XCTAssertEqual(
            EvidencePresentation.arranged(Self.result([note, shortItem]), query: query).evidence.last?.excerpt,
            short
        )
        // The only block.
        let matched = Self.longMail(fact: "The staging gateway port is 9443.")
        let alone = Self.item(3, kind: .appleMail, excerpt: matched)
        XCTAssertEqual(EvidencePresentation.arranged(Self.result([alone]), query: query).evidence.first?.excerpt, matched)
        // Asked not to cut.
        XCTAssertEqual(
            EvidencePresentation.arranged(
                Self.result([note, alone]), query: query, trimsBulkExcerpts: false
            ).evidence.last?.excerpt,
            matched
        )
        // Not a bulk kind.
        let longNote = Self.item(4, kind: .appleNotes, excerpt: matched)
        XCTAssertEqual(
            EvidencePresentation.arranged(Self.result([longNote, alone]), query: query).evidence.first?.excerpt,
            matched
        )
    }

    func testWindowHoldsTheRunWithTheMostDistinctTerms() throws {
        // "gateway" alone early on, all three words together near the end.
        let text = "gateway " + Self.filler(110) + " The staging gateway port is 9443. " + Self.filler(40)
        let terms = EvidencePresentation.matchTerms(in: "staging gateway port")
        let range = try XCTUnwrap(EvidencePresentation.window(in: text, terms: terms))
        XCTAssertTrue(text[range].contains("The staging gateway port is 9443."))
        XCTAssertFalse(text[range].hasPrefix("gateway "))
        XCTAssertNil(EvidencePresentation.window(in: text, terms: ["absent"]))
    }

    func testMatchKeysFoldCaseAccentsAndCommonEndings() {
        let key = EvidencePresentation.matchKey
        XCTAssertEqual(key("Deadlines"), key("deadline"))
        XCTAssertEqual(key("meetings"), key("meeting"))
        XCTAssertEqual(key("meeting"), key("meet"))
        XCTAssertEqual(key("Café"), key("cafe"))
        XCTAssertEqual(key("addresses"), key("address"))
        XCTAssertEqual(key("deliveries"), key("delivery"))
        XCTAssertEqual(key("shipped"), "shipp")
        XCTAssertNotEqual(key("status"), "statu")
        XCTAssertEqual(key("9443"), "9443")
    }

    // MARK: Prompt

    func testPromptPartsShowTheArrangedEvidenceAndKeepEveryFieldWhenAsked() throws {
        let excerpt = Self.longMail(fact: "Marker: The staging gateway port is 9443.")
        let mail = Self.item(1, kind: .appleMail, excerpt: excerpt)
        let note = Self.item(2, kind: .appleNotes, excerpt: "Preview server: staging gateway port 8443.")
        let retrieval = Self.result([mail, note])

        let parts = StreamingChatResponder.promptParts(
            request: ChatRequest(question: "And the port?"),
            retrieval: retrieval,
            systemProfile: Self.profile,
            searchQuery: "What staging gateway port does my preview server use? And the port?"
        )
        XCTAssertEqual(parts.evidence.map(\.chunkID), [note.chunkID, mail.chunkID])
        XCTAssertEqual(parts.evidence.map(\.citationID), ["S1", "S2"])
        XCTAssertTrue(parts.evidence[1].excerpt.hasPrefix(EvidencePresentation.leadingCutMarker))
        let system = parts.systemMessage(parts.evidence)
        let noteBlock = try XCTUnwrap(system.range(of: "BEGIN SOURCE [S1]"))
        let mailBlock = try XCTUnwrap(system.range(of: "BEGIN SOURCE [S2]"))
        XCTAssertLessThan(noteBlock.lowerBound, mailBlock.lowerBound)
        XCTAssertTrue(system.contains("staging gateway port 8443"))
        XCTAssertFalse(system.contains("Opening"), "The prompt shows the cut excerpt.")

        let everyField = StreamingChatResponder.promptParts(
            request: ChatRequest(question: "Give every labeled fact of the staging gateway mail."),
            retrieval: retrieval,
            systemProfile: Self.profile
        )
        XCTAssertEqual(everyField.evidence.map(\.chunkID), [note.chunkID, mail.chunkID])
        XCTAssertEqual(everyField.evidence[1].excerpt, excerpt, "Every field is asked for: the record stays whole.")
    }

    func testGroundedInstructionAsksForEachConflictingValueWithItsBlock() {
        let instruction = StreamingChatResponder.groundedInstruction
        XCTAssertTrue(instruction.contains(
            "When blocks give different values for what is asked, give each value with its block's title, date and citation ID"
        ))
    }

    /// Through the responder: the model is shown the note first and the
    /// mail cut around the question's words, and the trace names the blocks
    /// in the order the model saw them.
    func testModelSeesOwnRecordFirstAndTheMailCutAroundTheQuestion() async throws {
        let mailText = Self.longMail(fact: "The preview server staging gateway port moved to 9443 on Monday.")
        let noteText = "Preview server setup: the staging gateway port is 8443."
        let repository = try await makeRepository(mail: mailText, note: noteText)
        let provider = PromptProbeProvider()
        let traces = EvalTraceBox()
        let responder = StreamingChatResponder(
            provider: provider,
            repository: repository,
            selectedModel: { "qwen3:8b" },
            fallback: LocalMockChatResponder(),
            systemProfileProvider: ProfileProvider(profile: Self.profile),
            retrievalTrace: { traces.record($0) }
        )

        for try await _ in responder.stream(ChatRequest(question: "What staging gateway port does my preview server use?")) {}

        let messages = try XCTUnwrap(provider.requests.first)
        let system = try XCTUnwrap(messages.first { $0.role == .system }?.content)
        let trace = try XCTUnwrap(traces.last)
        XCTAssertEqual(trace.evidence.map(\.citationID), ["S1", "S2"])
        XCTAssertEqual(trace.evidence.map(\.item.connectorKind), [SourceConnectorKind.appleNotes.rawValue, SourceConnectorKind.appleMail.rawValue])
        let noteBlock = try XCTUnwrap(system.components(separatedBy: "BEGIN SOURCE [S1]").last)
        XCTAssertTrue(noteBlock.hasPrefix(" | Title: Preview server setup"))
        let mailBlock = try XCTUnwrap(system.components(separatedBy: "BEGIN SOURCE [S2]").last)
        XCTAssertTrue(mailBlock.contains("CONTENT\n" + EvidencePresentation.leadingCutMarker))
        XCTAssertTrue(mailBlock.contains("moved to 9443"))
        XCTAssertFalse(system.contains("Opening"))
        XCTAssertFalse(system.contains("Closing"))
    }

    // MARK: Fixtures

    private static let profile = SystemProfile(
        userDisplayName: "Test User",
        computerName: "Test Mac",
        hardwareModel: "Mac16,7",
        processor: "Apple M4",
        memoryBytes: 24_000_000_000,
        operatingSystem: "macOS 26.0",
        totalDiskBytes: 1_000_000_000_000,
        availableDiskBytes: 512_000_000_000,
        localeIdentifier: "en_US",
        timeZoneIdentifier: "UTC",
        currentDate: Date(timeIntervalSince1970: 1_797_800_000)
    )

    /// A mail of about 1,130 characters (one chunk): an opening, filler, `fact` about
    /// two thirds in, more filler and a closing line.
    /// The words a follow-up is searched with stand where the first answer
    /// was; what it asks for now is elsewhere in the same mail.
    func testMailTheLastAnswerCitedIsNotCutForItsFollowUp() {
        let cases: [(asked: String, followUp: String, near: String, far: String)] = [
            ("Why did I write to Norda about the fridge?", "Which model is that?", "I write to Norda about the fridge: the seal is loose.", "Model FR-220."),
            ("When does the ferry to Hvar leave?", "How many bags can I bring?", "The ferry to Hvar will leave at 08:40.", "Allowance: 2 cases each."),
            ("What did the kiln repair cost?", "Who did it?", "Kiln repair cost: 310 in total.", "Regards, Ilse Brandt, workshop."),
            ("Where is the choir rehearsal?", "Is there parking?", "Choir rehearsal in the old chapel.", "Cars can stand behind the mill."),
            ("What does the boiler warranty cover?", "How long is it valid?", "The boiler warranty covers parts.", "It runs out after 5 years."),
        ]
        for item in cases {
            let text = item.near + " " + Self.filler(190) + " " + item.far
            let cited = Self.item(1, kind: .appleMail, excerpt: text)
            let also = Self.item(2, kind: .appleMail, excerpt: text + " Second.")
            let third = Self.item(3, kind: .appleMail, excerpt: text + " Third.")
            let other = Self.item(4, kind: .appleMail, excerpt: text + " Other.")
            let query = item.asked + "\n" + item.followUp
            let parts = StreamingChatResponder.promptParts(
                request: ChatRequest(question: item.followUp),
                retrieval: Self.result([other, cited, also, third]),
                systemProfile: Self.profile,
                searchQuery: query,
                followUp: FollowUpContext(earlierQuestions: [item.asked], retrievalQuery: query, citedChunkIDs: [cited.chunkID]),
                pointedAt: [cited, also, third]
            )
            XCTAssertEqual(parts.evidence.map(\.chunkID), [cited, also, third, other].map(\.chunkID), item.followUp)
            XCTAssertEqual(parts.evidence[0].excerpt, text, item.followUp)
            XCTAssertTrue(parts.evidence[1].excerpt.contains(item.far), item.followUp)
            XCTAssertFalse(parts.evidence[2].excerpt.contains(item.far), "Two at most.")
            XCTAssertFalse(parts.evidence[3].excerpt.contains(item.far), "One the answer did not cite is cut.")
        }
    }

    private static func longMail(fact: String) -> String {
        "Opening line of the message. " + filler(100) + " " + fact + " " + filler(70) + " Closing line."
    }

    /// `count` words that match no question in these tests.
    private static func filler(_ count: Int) -> String {
        let words = ["Filler", "lorem", "ipsum", "dolor", "amet", "velit", "nulla", "magna"]
        return (0..<count).map { words[$0 % words.count] }.joined(separator: " ")
    }

    private static func item(
        _ index: Int,
        kind: SourceConnectorKind,
        excerpt: String,
        startOffset: Int = 0
    ) -> RetrievalEvidence {
        RetrievalEvidence(
            citationID: "S\(index)",
            chunkID: UUID(),
            sourceTitle: "Record \(index)",
            sourceType: kind.rawValue,
            sourcePath: "record-\(index)",
            sourceDate: Date(timeIntervalSince1970: 1_797_800_000),
            excerpt: excerpt,
            startOffset: startOffset,
            endOffset: startOffset + excerpt.utf16.count,
            pageNumber: nil,
            score: 1 / Double(index)
        )
    }

    private static func result(_ evidence: [RetrievalEvidence]) -> EvidenceSearchResult {
        EvidenceSearchResult(
            evidence: evidence,
            isLowConfidence: false,
            rankedCandidates: evidence.map {
                RetrievalTraceItem(
                    chunkID: $0.chunkID, documentID: $0.chunkID, sourceID: $0.chunkID,
                    connectorKind: $0.sourceType, documentTitle: $0.sourceTitle
                )
            }
        )
    }

    private func makeRepository(mail: String, note: String) async throws -> LocalSourceRepository {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("macbrain-presentation-" + UUID().uuidString, isDirectory: true)
        self.directory = directory
        let database = try MacBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("local-sources.json"),
            database: database
        )
        try await repository.bootstrap()
        let date = Date(timeIntervalSince1970: 1_797_700_000)
        let mailbox = ConnectorRecord(
            kind: .appleMail, displayName: "Inbox",
            configuration: .init(initialSyncCompleted: true), status: .ready, lastSuccessfulSync: .now
        )
        _ = try await repository.commitSourceGeneration(record: mailbox, documents: [
            ConnectorDocument(
                connectorID: mailbox.id, externalID: "message-1",
                title: "Preview server staging gateway", text: mail, sourceLabel: "Inbox",
                modifiedAt: date, metadata: ["sender": "ops@example.org"]
            ),
        ])
        let notes = ConnectorRecord(
            kind: .appleNotes, displayName: "Notes",
            configuration: .init(initialSyncCompleted: true), status: .ready, lastSuccessfulSync: .now
        )
        _ = try await repository.commitSourceGeneration(record: notes, documents: [
            ConnectorDocument(
                connectorID: notes.id, externalID: "note-1",
                title: "Preview server setup", text: note, sourceLabel: "Notes", modifiedAt: date
            ),
        ])
        return repository
    }
}

private struct ProfileProvider: SystemProfileProviding {
    let profile: SystemProfile
    func currentProfile() -> SystemProfile { profile }
}

/// Records the messages of every request and answers with one cited sentence.
private final class PromptProbeProvider: InferenceProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded = [[InferenceChatMessage]]()

    var requests: [[InferenceChatMessage]] { lock.withLock { recorded } }

    func status() async -> InferenceProviderStatus {
        .ready(models: [.init(name: "qwen3:8b", size: nil, parameterSize: "8B", quantization: "Q4_K_M")])
    }

    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish(throwing: OllamaClientError.malformedResponse) }
    }

    func streamChatEvents(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        lock.withLock { recorded.append(messages) }
        return AsyncThrowingStream { continuation in
            continuation.yield(.token("The staging gateway port is 8443. [S1]"))
            continuation.yield(.finished(ChatCompletion(doneReason: "stop", promptTokens: 2_000, answerTokens: 12)))
            continuation.finish()
        }
    }

    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] {
        input.map { _ in InferenceEmbedding(values: [1, 0]) }
    }

    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

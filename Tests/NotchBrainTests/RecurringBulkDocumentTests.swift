import XCTest
@testable import NotchBrain

/// Evidence selection when one mail recurs under the same subject from the
/// same sender (a weekly digest sent a hundred times): its copies match the
/// question's words and sit close in meaning, and without a limit they take
/// every slot while only one or two hold the fact. Synthetic data only.
final class RecurringBulkDocumentTests: XCTestCase {
    private static let embeddingModel = "test-embed"
    private static let digestTitle = "Preview weekly digest"
    private static let digestSender = "news@acme-mailer.example"

    /// 112 copies of a digest among 3,000 other mails. The ten closest in
    /// meaning are also the best keyword matches, so they lead both lists
    /// and fill all six slots. Limited to two, the digest keeps its two
    /// strongest copies and the other four slots go to other mails.
    func testRecurringDigestKeepsTwoSlotsAmongThousandsOfMails() async throws {
        let fixture = try await makeFixture()
        var random = SeededWords(seed: 11)
        for index in 0..<3_000 {
            try await fixture.store(
                title: "Thread \(index)", sender: "person\(index % 300)@example.org",
                text: random.words(120), cosine: 0.50, externalID: "filler-\(index)"
            )
        }
        var copies = [StoredChunk]()
        for index in 0..<112 {
            // Shorter copies score higher by keyword, so the ten closest in
            // meaning are also the first ten keyword matches.
            let close = index < 10
            copies += try await fixture.store(
                title: Self.digestTitle, sender: Self.digestSender,
                text: "Preview weekly digest. " + random.words(close ? 60 : 120),
                cosine: close ? 0.75 - 0.01 * Double(index) : 0.50,
                daysAgo: index, externalID: "digest-\(index)"
            )
        }
        var related = [StoredChunk]()
        for index in 0..<20 {
            related += try await fixture.store(
                title: "Planning notes \(index)", sender: "colleague\(index)@example.org",
                text: random.words(90), cosine: 0.65 - 0.002 * Double(index), externalID: "related-\(index)"
            )
        }
        let query = "preview weekly digest"

        let unlimited = try await fixture.retriever(.init(maximumEvidencePerRecurringTitle: .max)).search(query)
        XCTAssertEqual(unlimited.evidence.count, 6)
        XCTAssertTrue(
            unlimited.evidence.allSatisfy { $0.sourceTitle == Self.digestTitle },
            "Without the limit the digest copies take every slot: the failure this guards against."
        )

        let result = try await fixture.retriever().search(query)

        XCTAssertEqual(result.evidence.count, 6)
        let digest = result.evidence.filter { $0.sourceTitle == Self.digestTitle }.map(\.chunkID)
        XCTAssertEqual(digest, [copies[0].id, copies[1].id], "The two copies closest in meaning stay, in their places.")
        XCTAssertEqual(Array(result.evidence.prefix(2).map(\.chunkID)), digest)
        XCTAssertEqual(
            Array(result.evidence.dropFirst(2).map(\.chunkID)), Array(related.prefix(4).map(\.id)),
            "The freed slots go to the next other mails, in fused order."
        )
        XCTAssertEqual(
            result.rankedCandidates.map(\.chunkID), unlimited.rankedCandidates.map(\.chunkID),
            "The trace still lists every fused candidate."
        )
        XCTAssertFalse(result.isLowConfidence)

        let keyword = try await fixture.retriever().searchLexical(query)
        XCTAssertLessThanOrEqual(
            keyword.evidence.filter { $0.sourceTitle == Self.digestTitle }.count, 2,
            "The keyword stage collapses the copies too."
        )
    }

    /// Within the group the strongest raw match is kept, though fusion ranks
    /// it last (it matches every keyword but is not close in meaning); then,
    /// among copies that match equally, the newest. The kept copies are shown
    /// newest first. Titles are compared folded, so case and punctuation do
    /// not split the group.
    func testStrongestRawMatchThenNewestCopyIsKept() async throws {
        let fixture = try await makeFixture()
        var random = SeededWords(seed: 23)
        var copies = [StoredChunk]()
        // Equal matches: two of the three words, the same cosine. Copy 0 is
        // the oldest and copy 3 the newest.
        for (index, daysAgo) in [30, 20, 10, 1].enumerated() {
            copies += try await fixture.store(
                title: index == 2 ? "PREVIEW  weekly digest!" : Self.digestTitle, sender: Self.digestSender,
                text: "Preview weekly digest. " + random.words(60), cosine: 0.70,
                daysAgo: daysAgo, externalID: "copy-\(index)"
            )
        }
        let fact = try await fixture.store(
            title: Self.digestTitle, sender: Self.digestSender,
            text: "Preview weekly digest. Archive exports now land in the Shared folder. " + random.words(50),
            cosine: 0.30, daysAgo: 40, externalID: "fact"
        )[0]
        let query = "preview digest archive"

        let unlimited = try await fixture.retriever(.init(maximumEvidencePerRecurringTitle: .max)).search(query)
        let fused = unlimited.rankedCandidates.map(\.chunkID)
        XCTAssertEqual(fused.last, fact.id, "Fusion ranks the copy holding the fact last.")
        XCTAssertNotEqual(fused.first, copies[3].id, "The newest copy is not fused first.")

        let result = try await fixture.retriever().search(query)

        XCTAssertEqual(result.evidence.map(\.chunkID), [copies[3].id, fact.id], "The two kept, newest first.")
        XCTAssertFalse(result.isLowConfidence)
    }

    /// Two copies of one notice give different values; the older one is
    /// the closer match and fusion ranks it first. Both are kept, and the
    /// newer one, which holds the current value, is shown first
    /// (scale diagnosis 3, RC2: mail-preview-ip).
    func testKeptCopiesAreShownNewestFirst() async throws {
        let fixture = try await makeFixture()
        var random = SeededWords(seed: 41)
        let older = try await fixture.store(
            title: "Preview environment ready", sender: Self.digestSender,
            text: "Preview environment ready. The preview address is 10.0.0.4. " + random.words(40),
            cosine: 0.80, daysAgo: 30, externalID: "older"
        )[0]
        let newer = try await fixture.store(
            title: "Preview environment ready", sender: Self.digestSender,
            text: "Preview environment ready. The preview address is 10.0.0.9. " + random.words(40),
            cosine: 0.70, daysAgo: 2, externalID: "newer"
        )[0]
        let query = "preview environment address"

        let uncollapsed = try await fixture.retriever(.init(maximumEvidencePerRecurringTitle: 0)).search(query)
        XCTAssertEqual(uncollapsed.evidence.map(\.chunkID), [older.id, newer.id], "Fusion ranks the older copy first.")

        let result = try await fixture.retriever().search(query)
        XCTAssertEqual(result.evidence.map(\.chunkID), [newer.id, older.id])
        XCTAssertEqual(result.evidence.map(\.citationID), ["S1", "S2"])
        XCTAssertEqual(
            result.rankedCandidates.map(\.chunkID), uncollapsed.rankedCandidates.map(\.chunkID),
            "The trace lists the fused candidates as they were."
        )
    }

    /// Only bulk documents with the same title and sender collapse: a
    /// subject of its own, another sender, a note or a file of the same
    /// name each keep their slot.
    func testDistinctTitlesSendersAndKindsAreNotCollapsed() async throws {
        let fixture = try await makeFixture()
        var random = SeededWords(seed: 31)
        var expected = Set<UUID>()
        // Same sender, distinct subjects (digits count).
        for index in 0..<3 {
            expected.formUnion(try await fixture.store(
                title: "Invoice 104\(index)", sender: Self.digestSender,
                text: "Invoice payment " + random.words(40), cosine: 0.70, externalID: "invoice-\(index)"
            ).map(\.id))
        }
        // Same subject, distinct senders.
        for index in 0..<3 {
            expected.formUnion(try await fixture.store(
                title: "Invoice", sender: "billing\(index)@example.org",
                text: "Invoice payment " + random.words(40), cosine: 0.70, externalID: "billing-\(index)"
            ).map(\.id))
        }
        let invoices = try await fixture.retriever().search("invoice payment")
        XCTAssertEqual(Set(invoices.evidence.map(\.chunkID)), expected)

        // Notes are not bulk, even with a sender; files have no sender.
        for kind in [SourceConnectorKind.appleNotes, .folder] {
            let source = StoredSource(kind: kind.rawValue, displayName: kind.displayName)
            try await fixture.database.save(source: source)
            var ids = Set<UUID>()
            for index in 0..<6 {
                ids.formUnion(try await fixture.store(
                    source: source, title: "README", sender: kind == .appleNotes ? Self.digestSender : nil,
                    text: "Setup steps " + random.words(40), cosine: 0.70, externalID: "\(kind.rawValue)-\(index)"
                ).map(\.id))
            }
            let result = try await fixture.retriever().search("setup steps", sourceIDs: [source.id])
            XCTAssertEqual(Set(result.evidence.map(\.chunkID)), ids, "\(kind.rawValue) documents are not collapsed.")
        }
    }

    func testRecurrenceTitlesFoldCaseAccentsAndPunctuationButKeepDigits() {
        XCTAssertEqual(HybridEvidenceRetriever.normalizedRecurrenceText("Your  Weekly DIGEST!"), "your weekly digest")
        XCTAssertEqual(
            HybridEvidenceRetriever.normalizedRecurrenceText("Café — menu"),
            HybridEvidenceRetriever.normalizedRecurrenceText("cafe menu")
        )
        XCTAssertNotEqual(
            HybridEvidenceRetriever.normalizedRecurrenceText("Invoice 1041"),
            HybridEvidenceRetriever.normalizedRecurrenceText("Invoice 1042")
        )
        XCTAssertEqual(HybridEvidenceRetriever.normalizedRecurrenceText(" -- "), "")
    }

    // MARK: Fixture

    private func makeFixture() async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let database = try NotchBrainDatabase(url: directory.appendingPathComponent("recurring.sqlite"))
        let mail = StoredSource(kind: SourceConnectorKind.appleMail.rawValue, displayName: "Inbox")
        try await database.save(source: mail)
        return Fixture(database: database, mail: mail)
    }

    private struct Fixture {
        let database: NotchBrainDatabase
        let mail: StoredSource
        private static let now = Date(timeIntervalSince1970: 1_790_000_000)

        func retriever(_ configuration: RetrievalConfiguration = .init()) -> HybridEvidenceRetriever {
            HybridEvidenceRetriever(
                database: database,
                provider: AxisEmbeddingProvider(),
                embeddingModel: RecurringBulkDocumentTests.embeddingModel,
                configuration: configuration
            )
        }

        /// One single-chunk document, in the mailbox unless `source` is given.
        @discardableResult
        func store(
            source: StoredSource? = nil,
            title: String,
            sender: String?,
            text: String,
            cosine: Double,
            daysAgo: Int = 0,
            externalID: String
        ) async throws -> [StoredChunk] {
            let source = source ?? mail
            let document = StoredDocument(
                sourceID: source.id, externalID: externalID, title: title, text: text,
                sourceLabel: source.displayName,
                modifiedAt: Self.now.addingTimeInterval(-86_400 * Double(daysAgo)),
                metadata: sender.map { ["sender": $0] } ?? [:]
            )
            let chunk = StoredChunk(
                documentID: document.id, sourceID: source.id, text: text,
                startOffset: 0, endOffset: text.utf16.count
            )
            let embedding = StoredEmbedding(
                chunkID: chunk.id,
                vector: AxisEmbeddingProvider.vector(cosine: cosine),
                indexIdentifier: EmbeddingIndex.currentIdentifier(embeddingModel: RecurringBulkDocumentTests.embeddingModel)
            )
            try await database.replace(document: document, chunks: [chunk], embeddings: [embedding])
            return [chunk]
        }
    }
}

/// The question is the first axis; a stored vector at `cosine` to it lies
/// in the plane of the first two axes.
private struct AxisEmbeddingProvider: InferenceProvider {
    static func vector(cosine: Double) -> [Float] {
        [Float(cosine), Float((1 - cosine * cosine).squareRoot()), 0]
    }

    func status() async -> InferenceProviderStatus { .runtimeMissing }
    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] {
        input.map { _ in .init(values: [1, 0, 0]) }
    }
    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> { AsyncThrowingStream { $0.finish() } }
    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

/// Deterministic filler, so no two documents are near duplicates.
private struct SeededWords {
    private static let vocabulary: [String] = {
        let syllables = ["ka", "lo", "mi", "ren", "to", "sa", "vel", "dor", "pi", "nu", "gra", "fen", "ost", "lu", "ber", "chi"]
        return syllables.flatMap { first in syllables.map { first + $0 } }
    }()
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func words(_ count: Int) -> String {
        (0..<count).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Self.vocabulary[Int((state >> 33) % UInt64(Self.vocabulary.count))]
        }.joined(separator: " ")
    }
}

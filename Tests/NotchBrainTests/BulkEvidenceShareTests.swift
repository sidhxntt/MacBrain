import XCTest
@testable import NotchBrain

/// Evidence selection when a bulk archive (thousands of long mails) outranks
/// the one small record that answers: the full-index failure where the note
/// reached the fused list but not the six blocks, or reached them with the
/// wrong one of its chunks. Synthetic data at realistic scale only.
final class BulkEvidenceShareTests: XCTestCase {
    private static let mailCount = 3_000
    private static let embeddingModel = "test-embed"

    /// 3,000 mails match every keyword and the closest ten are nearer in
    /// meaning than the note; the note still gets a slot, and the mails keep
    /// the rest.
    func testCompetitiveNoteGetsASlotAmongThousandsOfMatchingMails() async throws {
        let fixture = try await Fixture.make(
            mailCount: Self.mailCount,
            mailText: { index, random in
                "Garden party venue thread \(index). " + random.words(130)
            }
        )
        let note = try await fixture.insert(
            kind: .appleNotes, title: "Saturday plan",
            chunks: [("The celebration is at the boathouse on Lake Merritt; Priya has the keys.", 0.68)]
        )[0]

        let crowded = try await fixture.retriever(.init(bulkEvidenceShare: 1)).search("garden party venue")
        XCTAssertTrue(crowded.rankedCandidates.contains { $0.chunkID == note.id }, "The note is a fused candidate.")
        XCTAssertFalse(
            crowded.evidence.contains { $0.chunkID == note.id },
            "Without a bulk share the mails take all six slots: the failure this guards against."
        )

        let result = try await fixture.retriever().search("garden party venue")
        XCTAssertEqual(result.evidence.count, 6)
        XCTAssertTrue(result.evidence.contains { $0.chunkID == note.id })
        XCTAssertEqual(result.evidence.filter { $0.sourceType == SourceConnectorKind.appleMail.rawValue }.count, 5)
        XCTAssertEqual(
            Array(result.evidence.prefix(3).map(\.chunkID)), Array(crowded.evidence.prefix(3).map(\.chunkID)),
            "The best mails keep their places; only the lowest gives way."
        )
        XCTAssertEqual(result.evidence.map(\.citationID), ["S1", "S2", "S3", "S4", "S5", "S6"])

        let mailOnly = try await fixture.retriever().search("garden party venue", sourceIDs: [fixture.mail.id])
        XCTAssertEqual(mailOnly.evidence.count, 6)
        XCTAssertTrue(mailOnly.evidence.allSatisfy { $0.sourceType == SourceConnectorKind.appleMail.rawValue })
    }

    /// A question answered by mail keeps every slot for mail when the other
    /// kinds only come near it.
    func testMailKeepsEverySlotWhenNothingElseIsCompetitive() async throws {
        let fixture = try await Fixture.make(
            mailCount: Self.mailCount,
            mailText: { index, random in
                "Garden party venue thread \(index). " + random.words(130)
            }
        )
        let weak = try await fixture.insert(
            kind: .appleNotes, title: "Groceries",
            chunks: [("Buy oat milk and lemons on the way home.", 0.55)]
        )[0]

        let result = try await fixture.retriever().search("garden party venue")

        XCTAssertTrue(result.rankedCandidates.contains { $0.chunkID == weak.id })
        XCTAssertEqual(result.evidence.count, 6)
        XCTAssertTrue(result.evidence.allSatisfy { $0.sourceType == SourceConnectorKind.appleMail.rawValue })
    }

    /// A slot held for a note that then does not fit the budget goes back to
    /// the next mail.
    func testHeldSlotReturnsToMailWhenTheNoteDoesNotFit() async throws {
        let fixture = try await Fixture.make(
            mailCount: 400,
            mailText: { index, random in
                "Garden party venue thread \(index). " + random.words(110)
            }
        )
        let long = try await fixture.insert(
            kind: .appleNotes, title: "Long plan",
            chunks: [(String(repeating: "The celebration plan in detail. ", count: 80), 0.70)]
        )[0]
        let configuration = RetrievalConfiguration(contextCharacterBudget: 5_000)

        let result = try await fixture.retriever(configuration).search("garden party venue")

        XCTAssertFalse(result.evidence.contains { $0.chunkID == long.id })
        XCTAssertEqual(result.evidence.count, 6, "The mail held back for the note takes the slot it could not.")
        XCTAssertLessThanOrEqual(result.evidence.reduce(0) { $0 + $1.excerpt.count }, 5_000)
    }

    /// The chunk of a note that holds the answer leads it, even when another
    /// chunk of the note ranks higher by fusion (it shares one rare keyword
    /// and is in both lists), so it is the one that fits in the six.
    func testStrongestChunkOfADocumentTakesItsPlace() async throws {
        let fixture = try await Fixture.make(
            mailCount: Self.mailCount,
            mailText: { index, random in
                // The mails nearest in meaning share no keyword; the rest
                // share one.
                (index < 10 ? "Lake weekend thread \(index). " : "Deposit reminder \(index). ") + random.words(130)
            }
        )
        let chunks = try await fixture.insert(
            kind: .appleNotes, title: "Weekend",
            chunks: [
                ("Ideas: maybe the boathouse? Ask around first.", 0.55),
                ("Paid the hire fee for the lake hall; keys from Priya on Saturday.", 0.74),
            ]
        )
        let (mentionsKeyword, holdsAnswer) = (chunks[0], chunks[1])

        let result = try await fixture.retriever(.init(bulkEvidenceShare: 1)).search("boathouse deposit")

        let fused = result.rankedCandidates.map(\.chunkID)
        let keywordPlace = try XCTUnwrap(fused.firstIndex(of: mentionsKeyword.id))
        let answerPlace = try XCTUnwrap(fused.firstIndex(of: holdsAnswer.id))
        XCTAssertLessThan(keywordPlace, answerPlace, "Fusion ranks the keyword chunk first.")
        XCTAssertGreaterThanOrEqual(answerPlace, 6, "The answer chunk alone would not reach the six.")
        let noteEvidence = result.evidence.filter { $0.sourceTitle == "Weekend" }.map(\.chunkID)
        XCTAssertEqual(noteEvidence, [holdsAnswer.id], "The chunk that holds the answer takes the note's place.")
    }

    // MARK: Fixture

    private struct Fixture {
        let database: NotchBrainDatabase
        let mail: StoredSource
        var others = [SourceConnectorKind: StoredSource]()

        /// `mailCount` single-chunk mails. The first ten are close in
        /// meaning (cosine 0.80 down to 0.71), every other one is broadly
        /// related (0.50).
        static func make(
            mailCount: Int,
            mailText: (Int, inout SeededWords) -> String
        ) async throws -> Fixture {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let database = try NotchBrainDatabase(url: directory.appendingPathComponent("bulk.sqlite"))
            let mail = StoredSource(kind: SourceConnectorKind.appleMail.rawValue, displayName: "Inbox")
            try await database.save(source: mail)
            var random = SeededWords(seed: 42)
            for index in 0..<mailCount {
                let text = mailText(index, &random)
                let cosine = index < 10 ? 0.80 - 0.01 * Double(index) : 0.50
                try await store(
                    database, source: mail, title: "Thread \(index)",
                    chunks: [(text, cosine)], externalID: "message-\(index)"
                )
            }
            return Fixture(database: database, mail: mail)
        }

        func retriever(_ configuration: RetrievalConfiguration = .init()) -> HybridEvidenceRetriever {
            HybridEvidenceRetriever(
                database: database,
                provider: AxisEmbeddingProvider(),
                embeddingModel: BulkEvidenceShareTests.embeddingModel,
                configuration: configuration
            )
        }

        /// One document of `kind` with the given chunks and their cosines.
        func insert(
            kind: SourceConnectorKind,
            title: String,
            chunks: [(text: String, cosine: Double)]
        ) async throws -> [StoredChunk] {
            let source = StoredSource(kind: kind.rawValue, displayName: kind.displayName)
            try await database.save(source: source)
            return try await Self.store(database, source: source, title: title, chunks: chunks, externalID: title)
        }

        @discardableResult
        static func store(
            _ database: NotchBrainDatabase,
            source: StoredSource,
            title: String,
            chunks: [(text: String, cosine: Double)],
            externalID: String
        ) async throws -> [StoredChunk] {
            let document = StoredDocument(
                sourceID: source.id, externalID: externalID, title: title,
                text: chunks.map(\.text).joined(separator: "\n"),
                sourceLabel: source.displayName, modifiedAt: .now
            )
            var offset = 0
            var stored = [StoredChunk]()
            var embeddings = [StoredEmbedding]()
            for chunk in chunks {
                let item = StoredChunk(
                    documentID: document.id, sourceID: source.id, text: chunk.text,
                    startOffset: offset, endOffset: offset + chunk.text.utf16.count
                )
                offset += chunk.text.utf16.count + 400
                stored.append(item)
                embeddings.append(StoredEmbedding(
                    chunkID: item.id,
                    vector: AxisEmbeddingProvider.vector(cosine: chunk.cosine),
                    indexIdentifier: EmbeddingIndex.currentIdentifier(embeddingModel: BulkEvidenceShareTests.embeddingModel)
                ))
            }
            try await database.replace(document: document, chunks: stored, embeddings: embeddings)
            return stored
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

/// Deterministic filler, so no two mails are near duplicates of each other.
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

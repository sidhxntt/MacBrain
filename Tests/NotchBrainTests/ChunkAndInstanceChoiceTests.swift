import XCTest
@testable import NotchBrain

/// Which chunk of a document, and which copy of a recurring mail, reaches
/// the evidence (scale diagnosis 3, RC5): the note's fact sits in a chunk
/// that ranks below its first, or in one of a hundred copies of a
/// notification that is not a candidate at all. Synthetic data only.
final class ChunkAndInstanceChoiceTests: XCTestCase {
    private static let embeddingModel = "test-embed"

    // MARK: The leading record's second chunk

    /// The note leads the candidates, but its answer is in its second
    /// chunk, which ranks below eight other notes' first chunks. Offered at
    /// the note's own place, it takes a slot; with the rule off, it does not.
    /// The note is short enough to be shown whole, which is turned off here
    /// so that the chunks a longer record offers are what is tested.
    func testLeadingNoteOffersItsSecondChunk() async throws {
        let fixture = try await makeFixture()
        var random = SeededWords(seed: 5)
        let notes = try await fixture.source(.appleNotes)
        let plan = try await fixture.store(
            source: notes, title: "Garden plan",
            chunks: [
                ("Garden plan: tomatoes and beans along the south fence. " + random.words(30), 0.80),
                ("Order forty seedlings from the nursery before March. " + random.words(30), 0.66),
            ]
        )
        for index in 0..<8 {
            try await fixture.store(
                source: notes, title: "Garden note \(index)",
                chunks: [("Garden " + random.words(30), 0.70 - 0.01 * Double(index))]
            )
        }
        for index in 0..<4 {
            try await fixture.store(source: fixture.mail, title: "Thread \(index)", chunks: [(random.words(40), 0.50)])
        }
        let question = "how many plants do I need for the garden plan"

        let off = try await fixture.retriever(.init(leadingRecordChunks: 1, wholeLeadingRecordCharacters: 0)).search(question)
        XCTAssertEqual(off.evidence.first?.chunkID, plan[0].id, "The note leads.")
        XCTAssertFalse(
            off.evidence.contains { $0.chunkID == plan[1].id },
            "Without the rule the second chunk waits behind every other document: the failure this guards against."
        )

        let result = try await fixture.retriever(.init(wholeLeadingRecordCharacters: 0)).search(question)
        XCTAssertEqual(result.evidence.count, 6)
        XCTAssertEqual(
            result.evidence.filter { $0.sourceTitle == "Garden plan" }.map(\.chunkID), [plan[0].id, plan[1].id],
            "The leading note offers its second chunk at once."
        )
        XCTAssertEqual(result.evidence.map(\.citationID), (1...6).map { "S\($0)" })
        XCTAssertEqual(
            result.rankedCandidates.map(\.chunkID), off.rankedCandidates.map(\.chunkID),
            "The trace lists the fused candidates as they were."
        )
    }

    /// The rule is for the user's own records: a long file that leads
    /// still offers its second chunk only once every document had a slot.
    func testLeadingBulkDocumentStillWaitsForOtherDocuments() async throws {
        let fixture = try await makeFixture()
        var random = SeededWords(seed: 7)
        let folder = try await fixture.source(.folder)
        let handbook = try await fixture.store(
            source: folder, title: "Garden handbook",
            chunks: [
                ("Garden handbook chapter one. " + random.words(30), 0.80),
                ("Garden handbook chapter two. " + random.words(30), 0.66),
            ]
        )
        let notes = try await fixture.source(.appleNotes)
        for index in 0..<8 {
            try await fixture.store(
                source: notes, title: "Garden note \(index)",
                chunks: [("Garden " + random.words(30), 0.70 - 0.01 * Double(index))]
            )
        }

        let result = try await fixture.retriever().search("garden handbook")
        XCTAssertTrue(result.evidence.contains { $0.chunkID == handbook[0].id })
        XCTAssertFalse(result.evidence.contains { $0.chunkID == handbook[1].id })
        XCTAssertEqual(
            result.evidence.first { $0.chunkID == handbook[0].id }?.excerpt,
            handbook[0].text.trimmingCharacters(in: .whitespacesAndNewlines),
            "A bulk document is never shown whole."
        )
    }

    // MARK: The leading record shown whole

    /// A six-chunk note leads. The question is a paraphrase ("second" for a
    /// numbered line), so the chunk holding the fact holds none of its words
    /// and is not even a candidate; the two chunks the note offers by
    /// coverage miss it (final diagnosis, RC-A). Shown whole, as one block
    /// at the note's place, the note holds it, and the slot its second
    /// chunk took goes to another document. The trace's candidates and the
    /// block's chunk ID stay those of the note's strongest chunk, its
    /// signals are the best of the note's chunks, and the keyword stage
    /// still shows chunks.
    func testShortLeadingNoteIsShownWholeInPlaceOfItsChunks() async throws {
        let fixture = try await makeFixture()
        var random = SeededWords(seed: 21)
        let notes = try await fixture.source(.appleNotes)
        let fact = "2. Headlamp with spare batteries in the red pouch. "
        let list = try await fixture.store(
            source: notes, title: "Packing list",
            chunks: [
                ("Camping trip packing list, first item: tent and poles. " + random.words(25), 0.80),
                (fact + random.words(25), 0.30),
                ("Camping trip stove item and gas canister. " + random.words(25), 0.66),
                ("Camping trip item: rain jackets. " + random.words(25), 0.65),
                ("Snacks for the drive. " + random.words(25), 0.64),
                ("Camping trip item to borrow: a cooler. " + random.words(25), 0.63),
            ]
        )
        for index in 0..<8 {
            try await fixture.store(
                source: notes, title: "Camping note \(index)",
                chunks: [("Camping " + random.words(30), 0.70 - 0.01 * Double(index))]
            )
        }
        for index in 0..<4 {
            try await fixture.store(source: fixture.mail, title: "Thread \(index)", chunks: [(random.words(40), 0.50)])
        }
        let question = "what is the second item on my camping trip packing list"
        let wholeText = try await fixture.database.storedDocuments(ids: [list[0].documentID])[list[0].documentID]?.text
        let noteText = try XCTUnwrap(wholeText)

        let chunks = try await fixture.retriever(.init(wholeLeadingRecordCharacters: 0)).search(question)
        XCTAssertEqual(chunks.evidence.first?.chunkID, list[0].id, "The note leads.")
        XCTAssertEqual(chunks.evidence.filter { $0.sourceTitle == "Packing list" }.count, 2)
        XCTAssertFalse(
            chunks.evidence.contains { $0.excerpt.contains("Headlamp") },
            "Two chunks by coverage miss the fact: the failure this guards against."
        )

        let result = try await fixture.retriever().search(question)
        let note = result.evidence.filter { $0.sourceTitle == "Packing list" }
        XCTAssertEqual(note.count, 1, "One block in place of the note's chunks.")
        let block = try XCTUnwrap(note.first)
        XCTAssertEqual(result.evidence.first?.citationID, block.citationID, "At the note's place.")
        XCTAssertEqual(block.chunkID, list[0].id)
        XCTAssertEqual(block.excerpt, noteText.trimmingCharacters(in: .whitespacesAndNewlines))
        XCTAssertTrue(block.excerpt.contains("Headlamp"))
        XCTAssertEqual(block.startOffset, 0)
        XCTAssertEqual(block.endOffset, noteText.utf16.count)
        // The block holds every chunk's text, so it carries their best
        // signals: none weaker than the leading chunk's.
        let leadingSignals = try XCTUnwrap(chunks.evidence.first?.signals)
        let shownSignals = chunks.evidence.filter { $0.sourceTitle == "Packing list" }.map(\.signals)
        XCTAssertEqual(
            try XCTUnwrap(block.signals.cosineSimilarity), 0.80, accuracy: 0.001,
            "The note's closest chunk is its leading one."
        )
        XCTAssertGreaterThanOrEqual(
            block.signals.lexicalCoverage ?? 0, shownSignals.compactMap(\.lexicalCoverage).max() ?? 0
        )
        XCTAssertGreaterThanOrEqual(
            block.signals.lexicalScore ?? 0, shownSignals.compactMap(\.lexicalScore).max() ?? 0
        )
        XCTAssertTrue(block.signals.matchedAllTerms || !leadingSignals.matchedAllTerms)
        XCTAssertEqual(result.evidence.count, 6)
        XCTAssertEqual(
            result.evidence.filter { $0.sourceTitle != "Packing list" }.count,
            chunks.evidence.filter { $0.sourceTitle != "Packing list" }.count + 1,
            "The second chunk's slot goes to another document."
        )
        XCTAssertEqual(result.evidence.map(\.citationID), (1...6).map { "S\($0)" })
        XCTAssertEqual(result.isLowConfidence, chunks.isLowConfidence)
        XCTAssertEqual(
            result.rankedCandidates.map(\.chunkID), chunks.rankedCandidates.map(\.chunkID),
            "The trace lists the fused candidates as they were."
        )
        XCTAssertEqual(result.fitting().evidence, result.evidence, "Within the prompt's evidence budget.")

        let keyword = try await fixture.retriever().searchLexical(question)
        XCTAssertFalse(
            keyword.evidence.contains { $0.excerpt.count > list.map(\.text.count).max() ?? 0 },
            "The keyword stage, which the relevance gate reads, shows chunks."
        )
    }

    /// A note longer than `wholeLeadingRecordCharacters` offers its two
    /// strongest chunks, as before.
    func testLongLeadingNoteOffersChunks() async throws {
        let fixture = try await makeFixture()
        var random = SeededWords(seed: 23)
        let notes = try await fixture.source(.appleNotes)
        let journal = try await fixture.store(
            source: notes, title: "Trip journal",
            chunks: (0..<6).map { index in
                ("Trip journal day \(index + 1). " + random.words(180), index == 0 ? 0.80 : 0.66 - 0.01 * Double(index))
            }
        )
        let text = try await fixture.database.storedDocuments(ids: [journal[0].documentID])[journal[0].documentID]?.text
        XCTAssertGreaterThan(try XCTUnwrap(text).count, RetrievalConfiguration.standard.wholeLeadingRecordCharacters)
        for index in 0..<4 {
            try await fixture.store(
                source: notes, title: "Trip note \(index)",
                chunks: [("Trip " + random.words(30), 0.70 - 0.01 * Double(index))]
            )
        }

        let result = try await fixture.retriever().search("trip journal")
        let note = result.evidence.filter { $0.sourceTitle == "Trip journal" }
        XCTAssertEqual(note.count, 2)
        XCTAssertEqual(note.first?.chunkID, journal[0].id)
        for block in note {
            XCTAssertEqual(block.excerpt, journal.first { $0.id == block.chunkID }?.text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    /// The leading record is a note behind two long mails that take most
    /// of the budget: its whole text no longer fits, so it offers its
    /// chunks instead of losing its place.
    func testWholeRecordThatNoLongerFitsOffersItsChunks() async throws {
        let fixture = try await makeFixture()
        var random = SeededWords(seed: 25)
        for index in 0..<2 {
            try await fixture.store(
                source: fixture.mail, title: "Harbour mail \(index)",
                chunks: [("Harbour ferry " + random.words(220), 0.85 - 0.01 * Double(index))]
            )
        }
        let notes = try await fixture.source(.appleNotes)
        let ferry = try await fixture.store(
            source: notes, title: "Ferry plans",
            chunks: (0..<6).map { index in
                ("Ferry plans part \(index + 1). " + random.words(150), index == 0 ? 0.80 : 0.62 - 0.01 * Double(index))
            }
        )
        let text = try await fixture.database.storedDocuments(ids: [ferry[0].documentID])[ferry[0].documentID]?.text
        let length = try XCTUnwrap(text).count
        XCTAssertLessThanOrEqual(length, RetrievalConfiguration.standard.wholeLeadingRecordCharacters)

        let result = try await fixture.retriever().search("harbour ferry plans")
        XCTAssertEqual(result.evidence.prefix(2).map(\.sourceType), Array(repeating: SourceConnectorKind.appleMail.rawValue, count: 2))
        let mails = result.evidence.prefix(2).reduce(0) { $0 + $1.excerpt.count }
        XCTAssertGreaterThan(mails + length, RetrievalConfiguration.standard.contextCharacterBudget, "The whole note would not fit.")
        let note = result.evidence.filter { $0.sourceTitle == "Ferry plans" }
        XCTAssertEqual(note.count, 2, "The note offers its chunks.")
        XCTAssertEqual(note.first?.chunkID, ferry[0].id)
        XCTAssertTrue(note.allSatisfy { $0.excerpt.count < length })
    }

    // MARK: Which chunk leads a document

    /// Neither chunk matches strongly. Fusion ranks first the one closer in
    /// meaning, which holds one word of the question; the other holds three
    /// and is no vector candidate. The one holding more of the question's
    /// words leads the note.
    func testChunkHoldingMoreOfTheQuestionsWordsLeadsItsDocument() async throws {
        let fixture = try await makeFixture()
        var random = SeededWords(seed: 9)
        let notes = try await fixture.source(.appleNotes)
        let trip = try await fixture.store(
            source: notes, title: "Trip",
            chunks: [
                ("Trip ideas: maybe the lake. " + random.words(20), 0.66),
                ("Ferry tickets booked; the ferry leaves from pier three. " + random.words(20), 0.30),
            ]
        )
        let question = "trip ferry pier luggage allowance deadline"

        let result = try await fixture.retriever().search(question, limit: 1)
        XCTAssertEqual(result.rankedCandidates.first?.chunkID, trip[0].id, "Fusion ranks the closer chunk first.")
        XCTAssertEqual(result.evidence.map(\.chunkID), [trip[1].id])

        let keyword = try await fixture.retriever().searchLexical(question, limit: 1)
        XCTAssertEqual(keyword.evidence.map(\.chunkID), [trip[1].id], "The keyword stage chooses alike.")
    }

    func testRawCoverageCountsTitleMetadataAndTextFolded() {
        let terms = EvidencePresentation.matchTerms(in: "Which seedlings did Priya order for the garden?")
        XCTAssertEqual(terms.count, 4)
        XCTAssertEqual(
            HybridEvidenceRetriever.rawCoverage(of: terms, title: "Garden", metadata: [:], text: "Ordered a seedling."),
            0.75
        )
        XCTAssertEqual(
            HybridEvidenceRetriever.rawCoverage(of: terms, title: "Garden", metadata: ["sender": "priya@example.org"], text: "Ordered seedlings."),
            1
        )
        XCTAssertNil(HybridEvidenceRetriever.rawCoverage(of: [], title: "Garden", metadata: [:], text: ""))
    }

    // MARK: Which copy of a recurring mail

    /// Thirty copies of one build notice are candidates by meaning; the
    /// copy that names the app is neither close in meaning nor a keyword
    /// candidate, since three other mails hold every word of the question
    /// (so keyword search adds no partial matches).
    /// The probe reads it among the copies, and it takes one of the
    /// notice's two places. Another mailbox's copy is never read when the
    /// search is scoped, and the keyword stage reads no copy it did not rank.
    func testCopyHoldingTheQuestionsWordsReplacesACandidateCopy() async throws {
        let fixture = try await makeFixture()
        var random = SeededWords(seed: 13)
        let title = "Preview build ready"
        let sender = "builds@ci.example"
        var copies = [StoredChunk]()
        for index in 0..<30 {
            copies += try await fixture.store(
                source: fixture.mail, title: title, sender: sender,
                chunks: [("Preview build ready. Your build finished and is waiting. " + random.words(40), 0.70 - 0.005 * Double(index))],
                daysAgo: index
            )
        }
        let fact = try await fixture.store(
            source: fixture.mail, title: title, sender: sender,
            chunks: [("Preview build ready. Install the Lighthouse app on your phone to try it. " + random.words(40), 0.40)],
            daysAgo: 50
        )[0]
        for index in 0..<3 {
            try await fixture.store(
                source: fixture.mail, title: "Release notes \(index)", sender: "team\(index)@example.org",
                chunks: [("The app launches the preview build. " + random.words(20), 0.50)]
            )
        }
        let archive = try await fixture.source(.appleMail, name: "Archive")
        let archived = try await fixture.store(
            source: archive, title: title, sender: sender,
            chunks: [("Preview build ready. The app is on the shared tablet. " + random.words(40), 0.40)],
            daysAgo: 60
        )[0]
        let question = "which app launches the preview build"

        let off = try await fixture.retriever(.init(recurringInstanceProbeLimit: 0)).search(question, sourceIDs: [fixture.mail.id])
        XCTAssertFalse(off.rankedCandidates.contains { $0.chunkID == fact.id }, "The copy holding the fact is no candidate.")
        XCTAssertFalse(off.evidence.contains { $0.chunkID == fact.id })

        let result = try await fixture.retriever().search(question, sourceIDs: [fixture.mail.id])
        let notice = result.evidence.filter { $0.sourceTitle == title }.map(\.chunkID)
        XCTAssertEqual(notice, [copies[0].id, fact.id], "The copy holding the fact takes a place; the kept copies show newest first.")
        XCTAssertFalse(result.evidence.contains { $0.chunkID == archived.id }, "The scope holds for the probe.")
        XCTAssertEqual(result.evidence.count, off.evidence.count)
        XCTAssertEqual(
            Set(result.evidence.filter { $0.sourceTitle != title }.map(\.chunkID)),
            Set(off.evidence.filter { $0.sourceTitle != title }.map(\.chunkID)),
            "No other document loses its slot."
        )
        XCTAssertEqual(result.rankedCandidates.last?.chunkID, fact.id, "The trace lists the probed copy after the fused candidates.")
        XCTAssertEqual(Array(result.rankedCandidates.dropLast().map(\.chunkID)), off.rankedCandidates.map(\.chunkID))
        let signals = try XCTUnwrap(result.evidence.first { $0.chunkID == fact.id }?.signals)
        XCTAssertNotNil(signals.lexicalScore)
        XCTAssertEqual(signals.lexicalCoverage, 0.75)
        XCTAssertNil(signals.cosineSimilarity)

        let keyword = try await fixture.retriever().searchLexical(question, sourceIDs: [fixture.mail.id])
        XCTAssertFalse(keyword.evidence.contains { $0.chunkID == fact.id }, "The keyword stage does not probe.")
    }

    // MARK: Fixture

    private func makeFixture() async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let database = try NotchBrainDatabase(url: directory.appendingPathComponent("choice.sqlite"))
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
                embeddingModel: ChunkAndInstanceChoiceTests.embeddingModel,
                configuration: configuration
            )
        }

        func source(_ kind: SourceConnectorKind, name: String? = nil) async throws -> StoredSource {
            let source = StoredSource(kind: kind.rawValue, displayName: name ?? kind.displayName)
            try await database.save(source: source)
            return source
        }

        /// One document with the given chunks and their cosines, 400
        /// characters apart.
        @discardableResult
        func store(
            source: StoredSource,
            title: String,
            sender: String? = nil,
            chunks: [(text: String, cosine: Double)],
            daysAgo: Int = 0
        ) async throws -> [StoredChunk] {
            let document = StoredDocument(
                sourceID: source.id, externalID: UUID().uuidString, title: title,
                text: chunks.map(\.text).joined(separator: "\n"),
                sourceLabel: source.displayName,
                modifiedAt: Self.now.addingTimeInterval(-86_400 * Double(daysAgo)),
                metadata: sender.map { ["sender": $0] } ?? [:]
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
                    indexIdentifier: EmbeddingIndex.currentIdentifier(embeddingModel: ChunkAndInstanceChoiceTests.embeddingModel)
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

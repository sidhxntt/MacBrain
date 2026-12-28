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
        let fixture = try await makeFixture(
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
        let fixture = try await makeFixture(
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
    /// the very mail held back for it. With room for the note the same
    /// fixture gives it the slot, so the mail was held, not merely taken.
    func testHeldSlotReturnsToMailWhenTheNoteDoesNotFit() async throws {
        let fixture = try await makeFixture(
            mailCount: 400,
            mailText: { index, random in
                "Garden party venue thread \(index). " + random.words(110)
            }
        )
        let long = try await fixture.insert(
            kind: .appleNotes, title: "Long plan",
            chunks: [(String(repeating: "The celebration plan in detail. ", count: 80), 0.70)]
        )[0]
        let tight = RetrievalConfiguration(contextCharacterBudget: 5_000)
        var unshared = tight
        unshared.bulkEvidenceShare = 1

        let roomy = try await fixture.retriever(.init(contextCharacterBudget: 20_000)).search("garden party venue")
        XCTAssertTrue(roomy.evidence.contains { $0.chunkID == long.id }, "With room, the held slot is the note's.")
        XCTAssertEqual(roomy.evidence.count, 6)

        let baseline = try await fixture.retriever(unshared).search("garden party venue")
        let result = try await fixture.retriever(tight).search("garden party venue")

        XCTAssertFalse(result.evidence.contains { $0.chunkID == long.id })
        XCTAssertEqual(result.evidence.count, 6, "The mail held back for the note takes the slot it could not.")
        XCTAssertEqual(
            result.evidence.map(\.chunkID), baseline.evidence.map(\.chunkID),
            "The sixth mail is the one held back, not a lower-ranked one."
        )
        XCTAssertEqual(
            Array(result.evidence.prefix(5).map(\.chunkID)), Array(roomy.evidence.prefix(5).map(\.chunkID)),
            "The five mails taken before the hold are the same in both."
        )
        XCTAssertLessThanOrEqual(result.evidence.reduce(0) { $0 + $1.excerpt.count }, 5_000)
    }

    /// A weak note fused between the held mail and a competitive note does
    /// not take the slot held for the competitive one: the competitive note
    /// gets it, and the weak note never displaces a mail.
    func testWeakChunkNeverTakesTheSlotHeldBackFromMail() async throws {
        let fixture = try await makeFixture(
            mailCount: 12,
            mailText: { index, random in
                "Garden party venue thread \(index). " + random.words(130)
            }
        )
        let weak = try await fixture.insert(
            kind: .appleNotes, title: "Groceries",
            chunks: [("Saturday: buy oat milk and lemons on the way home.", 0.58)]
        )[0]
        let competitive = try await fixture.insert(
            kind: .appleNotes, title: "Lake plan",
            chunks: [("The celebration is at the boathouse on Lake Merritt; Priya has the keys.", 0.65)]
        )[0]
        let query = "garden party venue saturday"

        let baseline = try await fixture.retriever(.init(bulkEvidenceShare: 1)).search(query)
        let fused = baseline.rankedCandidates.map(\.chunkID)
        let weakPlace = try XCTUnwrap(fused.firstIndex(of: weak.id))
        let competitivePlace = try XCTUnwrap(fused.firstIndex(of: competitive.id))
        XCTAssertGreaterThanOrEqual(weakPlace, 6, "The weak note ranks below the sixth mail.")
        XCTAssertLessThan(weakPlace, competitivePlace, "The weak note ranks above the competitive one.")
        XCTAssertTrue(baseline.evidence.allSatisfy { $0.sourceType == SourceConnectorKind.appleMail.rawValue })

        let result = try await fixture.retriever().search(query)

        XCTAssertEqual(result.evidence.count, 6)
        XCTAssertFalse(result.evidence.contains { $0.chunkID == weak.id }, "The weak note takes no held slot.")
        XCTAssertTrue(result.evidence.contains { $0.chunkID == competitive.id })
        XCTAssertEqual(
            Array(result.evidence.prefix(5).map(\.chunkID)), Array(baseline.evidence.prefix(5).map(\.chunkID)),
            "Five mails keep their places; only the sixth gives way, to the competitive note."
        )
        XCTAssertFalse(result.isLowConfidence)
    }

    /// Review trace (limit 6, share 3): mails M1-M4 are not confident, M5
    /// is, and notes C1-C3 are competitive but not confident. M4 is held
    /// back for the notes; M5, the only confident chunk, must not wait
    /// behind it, or the six would be M1-M3 and C1-C3 and low confidence.
    func testOnlyConfidentMailIsNotHeldBehindAWaitingMail() async throws {
        let fixture = try await makeFixture(mailCount: 0, mailText: { _, _ in "" })
        var random = SeededWords(seed: 7)
        var mails = [StoredChunk]()
        // One question word and a cosine below the confident 0.72: M1-M4
        // rank first, in both lists.
        for (index, cosine) in [0.70, 0.69, 0.68, 0.67].enumerated() {
            mails += try await Fixture.store(
                fixture.database, source: fixture.mail, title: "Thread M\(index + 1)",
                chunks: [("Garden " + random.words(60), cosine)], externalID: "m\(index + 1)"
            )
        }
        // Meaning only, at a confident cosine.
        mails += try await Fixture.store(
            fixture.database, source: fixture.mail, title: "Thread M5",
            chunks: [(random.words(60), 0.74)], externalID: "m5"
        )
        var notes = [StoredChunk]()
        for (index, cosine) in [0.66, 0.65, 0.64].enumerated() {
            notes += try await fixture.insert(
                kind: .appleNotes, title: "Note C\(index + 1)",
                chunks: [(random.words(40), cosine)]
            )
        }
        let query = "garden party venue"

        let unshared = try await fixture.retriever(.init(bulkEvidenceShare: 1)).search(query)
        XCTAssertEqual(
            unshared.rankedCandidates.map(\.chunkID), (mails + notes).map(\.id),
            "Fused order is M1-M5, then C1-C3."
        )
        XCTAssertFalse(unshared.isLowConfidence)

        let result = try await fixture.retriever().search(query)

        XCTAssertEqual(
            result.evidence.map(\.chunkID),
            [mails[0], mails[1], mails[2], mails[4], notes[0], notes[1]].map(\.id),
            "M4 waits for the notes; M5 does not wait behind it."
        )
        XCTAssertFalse(result.isLowConfidence, "The share never costs the evidence its only confident chunk.")
    }

    /// A mail held back is still compared with the chunks ranked below it:
    /// a note that repeats part of it gives way, so the mail and its copy
    /// never both take a slot.
    func testCopyOfAHeldMailGivesWay() async throws {
        let fixture = try await makeFixture(
            mailCount: 12,
            mailText: { index, random in
                "Garden party venue thread \(index). " + random.words(110)
            }
        )
        let unshared = try await fixture.retriever(.init(bulkEvidenceShare: 1)).search("garden party venue")
        XCTAssertEqual(unshared.evidence.count, 6)
        // With two competitive notes waiting, the fifth mail is the first
        // one held back.
        let heldMail = unshared.evidence[4]
        let mailLength = unshared.evidence.map(\.excerpt.count).max() ?? 0
        XCTAssertGreaterThan(mailLength, 400)
        // The last 45 of its words: a copy of the mail, though the mail,
        // which says more than twice as much, is no copy of it.
        let quoted = heldMail.excerpt.split(separator: " ").suffix(45).joined(separator: " ")
        let copy = try await fixture.insert(
            kind: .appleNotes, title: "Pasted thread",
            chunks: [(quoted, 0.68)]
        )[0]
        // Competitive, but too long for the budget once four mails are in.
        let budget = 6 * mailLength + 200
        let long = try await fixture.insert(
            kind: .appleNotes, title: "Long plan",
            chunks: [(String(repeating: "The celebration plan in detail. ", count: (budget - 4 * mailLength) / 30 + 10), 0.66)]
        )[0]

        let result = try await fixture.retriever(.init(contextCharacterBudget: budget)).search("garden party venue")

        let ids = result.evidence.map(\.chunkID)
        XCTAssertTrue(result.rankedCandidates.contains { $0.chunkID == copy.id })
        XCTAssertFalse(ids.contains(long.id))
        XCTAssertFalse(ids.contains(heldMail.chunkID) && ids.contains(copy.id), "The mail and its copy are not both chosen.")
        XCTAssertEqual(ids, unshared.evidence.map(\.chunkID), "Neither note can take a slot, so the six mails stand.")
    }

    /// The chunk of a note that holds the answer leads it, even when another
    /// chunk of the note ranks higher by fusion (it shares one rare keyword
    /// and is in both lists), so it is the one that fits in the six.
    func testStrongestChunkOfADocumentTakesItsPlace() async throws {
        let fixture = try await makeFixture(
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

        // Federation off: the mails' own vector list (it differs from the
        // global one only by which of the tied 0.50 mails it keeps) would
        // count the mails twice and push the note out of the six before
        // its chunks are compared. This test is about that comparison.
        let result = try await fixture.retriever(.init(federatedRetrievalEnabled: false, bulkEvidenceShare: 1)).search("boathouse deposit")

        let fused = result.rankedCandidates.map(\.chunkID)
        let keywordPlace = try XCTUnwrap(fused.firstIndex(of: mentionsKeyword.id))
        let answerPlace = try XCTUnwrap(fused.firstIndex(of: holdsAnswer.id))
        XCTAssertLessThan(keywordPlace, answerPlace, "Fusion ranks the keyword chunk first.")
        XCTAssertGreaterThanOrEqual(answerPlace, 6, "The answer chunk alone would not reach the six.")
        let noteEvidence = result.evidence.filter { $0.sourceTitle == "Weekend" }.map(\.chunkID)
        XCTAssertEqual(noteEvidence, [holdsAnswer.id], "The chunk that holds the answer takes the note's place.")

        let standard = try await fixture.retriever().search("boathouse deposit")
        XCTAssertEqual(
            standard.evidence.filter { $0.sourceTitle == "Weekend" }.first?.chunkID, holdsAnswer.id,
            "With federation and the bulk share, the answer chunk still leads the note."
        )
    }

    /// Within a document, a chunk holding most of the question's words
    /// leads one only close in meaning, even when the close one is nearer
    /// (cosine 0.90 against none) and fusion ranks it first. The note is
    /// short enough to be shown whole, which is turned off for the chunk
    /// order and checked last.
    func testKeywordCoverageLeadsCosineWithinADocument() async throws {
        let fixture = try await makeFixture(mailCount: 0, mailText: { _, _ in "" })
        let chunks = try await fixture.insert(
            kind: .appleNotes, title: "Weekend",
            chunks: [
                ("We should book something by the lake soon.", 0.90),
                ("Boathouse deposit paid in full on Monday.", 0.30),
            ]
        )
        let (close, covering) = (chunks[0], chunks[1])

        let result = try await fixture.retriever(.init(wholeLeadingRecordCharacters: 0)).search("boathouse deposit lake")

        XCTAssertEqual(result.rankedCandidates.map(\.chunkID), [close.id, covering.id], "Fusion ranks the close chunk first.")
        XCTAssertEqual(result.evidence.map(\.chunkID), [covering.id, close.id], "Coverage leads within the document.")

        let whole = try await fixture.retriever().search("boathouse deposit lake")
        XCTAssertEqual(whole.evidence.map(\.chunkID), [covering.id], "Shown whole, the note keeps the leading chunk's identity.")
        XCTAssertTrue(whole.evidence.first?.excerpt.contains(close.text) == true)
        XCTAssertTrue(whole.evidence.first?.excerpt.contains(covering.text) == true)
        let block = try XCTUnwrap(whole.evidence.first)
        XCTAssertEqual(
            try XCTUnwrap(block.signals.cosineSimilarity), 0.90, accuracy: 0.001,
            "The block holds the close chunk's text, so it carries its cosine, not the covering chunk's 0.30."
        )
        let strict = EvidenceAcceptancePolicy().evaluateStrictSemantic(prompt: "boathouse deposit lake", result: whole)
        XCTAssertTrue(strict.acceptance.accepted, "The strict meaning tier (0.70) keeps the note.")
    }

    /// A meaning-only acceptance keeps a short note shown whole when the
    /// chunk closest in meaning (cosine 0.65) is not the one keyword
    /// coverage puts first (cosine 0.46). The block carries its best
    /// chunk's cosine; with the leading chunk's alone, the acceptance
    /// would fail and the note would be dropped although its text holds
    /// the close chunk.
    func testMeaningOnlyAcceptanceKeepsAWholeNoteByItsClosestChunk() async throws {
        let fixture = try await makeFixture(mailCount: 0, mailText: { _, _ in "" })
        let chunks = try await fixture.insert(
            kind: .appleNotes, title: "Weekend",
            chunks: [
                ("Boathouse ideas: ask around first.", 0.46),
                ("Priya brings them over on Saturday morning.", 0.65),
            ]
        )
        let (covering, close) = (chunks[0], chunks[1])
        let question = "when is the boathouse key handover"

        let split = try await fixture.retriever(.init(wholeLeadingRecordCharacters: 0)).search(question)
        XCTAssertEqual(
            split.evidence.filter { $0.sourceTitle == "Weekend" }.map(\.chunkID), [covering.id, close.id],
            "Keyword coverage puts the covering chunk first."
        )

        let result = try await fixture.retriever().search(question)
        let note = result.evidence.filter { $0.sourceTitle == "Weekend" }
        XCTAssertEqual(note.map(\.chunkID), [covering.id], "One block with the leading chunk's identity.")
        let block = try XCTUnwrap(note.first)
        XCTAssertTrue(block.excerpt.contains(close.text))
        XCTAssertEqual(try XCTUnwrap(block.signals.cosineSimilarity), 0.65, accuracy: 0.001)

        let policy = EvidenceAcceptancePolicy()
        XCTAssertTrue(policy.evaluateSemantic(allowed: true, result: result).accepted, "Meaning alone accepts the note.")
        let kept = policy.semanticallySupported(result)
        XCTAssertEqual(kept.evidence.map(\.chunkID), [covering.id], "The whole note is kept.")
        XCTAssertTrue(kept.evidence.first?.excerpt.contains(close.text) == true)
    }

    // MARK: Fixture

    /// A fixture whose database directory is removed after the test.
    private func makeFixture(
        mailCount: Int,
        mailText: (Int, inout SeededWords) -> String
    ) async throws -> Fixture {
        let fixture = try await Fixture.make(mailCount: mailCount, mailText: mailText)
        let directory = fixture.directory
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return fixture
    }


    private struct Fixture {
        let directory: URL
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
            return Fixture(directory: directory, database: database, mail: mail)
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

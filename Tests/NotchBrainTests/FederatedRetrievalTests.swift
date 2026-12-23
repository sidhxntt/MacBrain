import Foundation
import Testing
@testable import NotchBrain

/// Federated candidate generation (scale diagnosis RC1): over an index where
/// thousands of long mail and folder chunks fill the global keyword and
/// vector lists, a note or reminder that ranks first within its own kind
/// must still reach the evidence, without crossing the source scope and
/// without letting local text into general questions. Synthetic content only.
struct FederatedRetrievalTests {
    static let embeddingModel = "test-embed"
    static let identifier = EmbeddingIndex.currentIdentifier(embeddingModel: embeddingModel)
    static let dimension = 8
    /// The question vector: axis 0.
    static let queryVector: [Float] = unit(cosine: 1, spreadAxis: 1)

    // MARK: Scale: bulk sources crowd a small one out

    @Test("Thousands of bulk mail and folder chunks no longer crowd a matching note out of the evidence")
    func bulkSourcesDoNotCrowdOutANote() async throws {
        let corpus = try await BulkCorpus.make(mailCount: 3_000, folderCount: 1_000)
        defer { corpus.remove() }
        let question = "When was the quarterly budget review moved?"

        let global = try await corpus.retriever(federated: false).search(question, limit: 6)
        // The mechanism the fix addresses: every global slot goes to bulk
        // chunks, so the note is not even a candidate.
        #expect(!global.rankedCandidates.contains { $0.chunkID == corpus.note.id })
        #expect(global.rankedCandidates.allSatisfy { $0.connectorKind == "appleMail" || $0.connectorKind == "folder" })

        let federated = try await corpus.retriever(federated: true).search(question, limit: 6)

        let rank = try #require(federated.rankedCandidates.firstIndex { $0.chunkID == corpus.note.id })
        #expect(rank < 3, "The note ranks first in its own kind by keyword and by meaning; fused rank \(rank)")
        #expect(federated.evidence.contains { $0.chunkID == corpus.note.id })
        // Its raw scores travel with it for the relevance gate.
        let signals = try #require(federated.evidence.first { $0.chunkID == corpus.note.id }?.signals)
        #expect(signals.lexicalScore != nil)
        #expect(signals.cosineSimilarity.map { abs($0 - 0.66) < 0.01 } == true)
        // The vector side still reports the global top cosine.
        #expect(federated.topCosine == global.topCosine)
    }

    @Test("A reminder close only in meaning becomes a candidate through its kind's own vector list")
    func reminderCloseInMeaningIsACandidate() async throws {
        let corpus = try await BulkCorpus.make(mailCount: 3_000, folderCount: 1_000)
        defer { corpus.remove() }
        // No word of the reminder is in the question.
        let question = "When was the quarterly budget review moved?"

        let global = try await corpus.retriever(federated: false).search(question, limit: 6)
        #expect(!global.rankedCandidates.contains { $0.chunkID == corpus.reminder.id })

        let federated = try await corpus.retriever(federated: true).search(question, limit: 6)
        // Its kind's own list ranks it first; it then sits just behind the
        // chunks two lists agree on.
        let rank = try #require(federated.rankedCandidates.firstIndex { $0.chunkID == corpus.reminder.id })
        #expect(rank < 48, "fused rank \(rank)")
    }

    @Test("Federation never crosses the source scope")
    func federationKeepsTheSourceScope() async throws {
        let corpus = try await BulkCorpus.make(mailCount: 600, folderCount: 200)
        defer { corpus.remove() }
        let question = "When was the quarterly budget review moved?"
        let retriever = corpus.retriever(federated: true)

        let bulkOnly = try await retriever.search(question, limit: 6, sourceIDs: [corpus.mail.id, corpus.folder.id])
        #expect(!bulkOnly.rankedCandidates.isEmpty)
        #expect(bulkOnly.rankedCandidates.allSatisfy { [corpus.mail.id, corpus.folder.id].contains($0.sourceID) })

        let withNotes = try await retriever.search(question, limit: 6, sourceIDs: [corpus.mail.id, corpus.notes.id])
        #expect(withNotes.rankedCandidates.contains { $0.chunkID == corpus.note.id })
        #expect(withNotes.rankedCandidates.allSatisfy { [corpus.mail.id, corpus.notes.id].contains($0.sourceID) })

        let notesOnly = try await retriever.search(question, limit: 6, sourceIDs: [corpus.notes.id])
        #expect(notesOnly.rankedCandidates.map(\.chunkID) == [corpus.note.id])
    }

    @Test("One kind in scope, or a small index the global lists already hold, ranks exactly as without federation")
    func federationChangesNothingWhenTheGlobalListsHoldEverything() async throws {
        let corpus = try await BulkCorpus.make(mailCount: 600, folderCount: 200)
        defer { corpus.remove() }
        let question = "When was the quarterly budget review moved?"
        let on = corpus.retriever(federated: true)
        let off = corpus.retriever(federated: false)
        let mailOnly: Set<UUID> = [corpus.mail.id]
        #expect(
            try await on.search(question, limit: 6, sourceIDs: mailOnly).rankedCandidates
                == off.search(question, limit: 6, sourceIDs: mailOnly).rankedCandidates
        )

        // Every chunk of a small index is in the global lists already.
        let small = try await BulkCorpus.make(mailCount: 4, folderCount: 3)
        defer { small.remove() }
        let smallOn = try await small.retriever(federated: true).search("budget review", limit: 6)
        let smallOff = try await small.retriever(federated: false).search("budget review", limit: 6)
        #expect(smallOn.rankedCandidates.count == small.chunkCount)
        #expect(smallOn.rankedCandidates == smallOff.rankedCandidates)
        #expect(smallOn.evidence.map(\.chunkID) == smallOff.evidence.map(\.chunkID))
    }

    @Test("A document's second chunk only fills a slot no other document wants")
    func secondChunksComeAfterOtherDocuments() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchbrain-federated-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try NotchBrainDatabase(url: directory.appendingPathComponent("retrieval.sqlite"))
        let folder = StoredSource(kind: SourceConnectorKind.folder.rawValue, displayName: "Docs")
        try await database.save(source: folder)
        let handbook = StoredDocument(sourceID: folder.id, externalID: "handbook", title: "Handbook", text: "", sourceLabel: "Docs")
        let texts = (1...3).map { "Roadmap chapter \($0). " + String(repeating: "roadmap ", count: 30) }
        var offset = 0
        let chapters = texts.map { text in
            defer { offset += text.utf16.count + 200 }
            return StoredChunk(documentID: handbook.id, sourceID: folder.id, text: text, startOffset: offset, endOffset: offset + text.utf16.count)
        }
        try await database.replace(document: handbook, chunks: chapters, embeddings: [])
        for index in 1...5 {
            let text = "Memo \(index) mentions the roadmap once."
            let memo = StoredDocument(sourceID: folder.id, externalID: "memo-\(index)", title: "Memo \(index)", text: text, sourceLabel: "Docs")
            try await database.replace(
                document: memo,
                chunks: [StoredChunk(documentID: memo.id, sourceID: folder.id, text: text, startOffset: 0, endOffset: text.utf16.count)],
                embeddings: []
            )
        }
        let chapterIDs = Set(chapters.map(\.id))

        let hybrid = try await HybridEvidenceRetriever(database: database).search("roadmap", limit: 6)
        #expect(hybrid.evidence.filter { chapterIDs.contains($0.chunkID) }.count == 1)
        #expect(hybrid.evidence.count == 6)
        // With fewer documents than slots, second chunks still fill them.
        let wide = try await HybridEvidenceRetriever(database: database).search("roadmap", limit: 8)
        #expect(wide.evidence.filter { chapterIDs.contains($0.chunkID) }.count == 2)
        // The keyword stage the relevance gate reads keeps the fused order.
        let keyword = try await HybridEvidenceRetriever(database: database).searchLexical("roadmap", limit: 6)
        #expect(keyword.evidence.filter { chapterIDs.contains($0.chunkID) }.count == 2)
    }

    // MARK: The per-kind lists are the restricted searches

    @Test("Per-kind keyword lists from one pass equal a restricted search of each kind")
    func groupedKeywordSearchEqualsRestrictedSearches() async throws {
        let corpus = try await BulkCorpus.make(mailCount: 300, folderCount: 120)
        defer { corpus.remove() }
        let groups: [String: Set<UUID>] = [
            "appleMail": [corpus.mail.id], "folder": [corpus.folder.id],
            "appleNotes": [corpus.notes.id], "reminders": [corpus.reminders.id],
        ]
        for query in ["quarterly budget review moved", "budget review", "thread", "room thursday budget", "nothingmatches"] {
            let grouped = try await corpus.database.searchLexicalChunks(matching: query, limit: 16, groups: groups)
            for (kind, sourceIDs) in groups {
                let restricted = try await corpus.database.searchLexicalChunks(matching: query, limit: 16, sourceIDs: sourceIDs)
                let fromPass = grouped[kind] ?? []
                #expect(fromPass.map(\.chunk.id) == restricted.map(\.chunk.id), "\(query) / \(kind)")
                #expect(fromPass.map(\.bm25) == restricted.map(\.bm25), "\(query) / \(kind)")
                #expect(fromPass.map(\.matchedAllTerms) == restricted.map(\.matchedAllTerms), "\(query) / \(kind)")
            }
        }
        // A group of several sources is ranked as one restricted search of
        // them all, whether few rows match (tied to their chunks one by one)
        // or many (filtered by the groups' resolved rows).
        let mixed: [String: Set<UUID>] = [
            "bulk": [corpus.mail.id, corpus.folder.id], "small": [corpus.notes.id, corpus.reminders.id],
        ]
        for query in ["quarterly budget review moved", "budget review", "room thursday budget", "accountant spreadsheet"] {
            let grouped = try await corpus.database.searchLexicalChunks(matching: query, limit: 16, groups: mixed)
            for (name, sourceIDs) in mixed {
                let restricted = try await corpus.database.searchLexicalChunks(matching: query, limit: 16, sourceIDs: sourceIDs)
                #expect((grouped[name] ?? []).map(\.chunk.id) == restricted.map(\.chunk.id), "\(query) / \(name)")
                #expect((grouped[name] ?? []).map(\.bm25) == restricted.map(\.bm25), "\(query) / \(name)")
                #expect((grouped[name] ?? []).map(\.columns) == restricted.map(\.columns), "\(query) / \(name)")
            }
        }
        // A source outside every group is never ranked.
        let notesOnly = try await corpus.database.searchLexicalChunks(
            matching: "budget review", limit: 16, groups: ["appleNotes": [corpus.notes.id]]
        )
        #expect(notesOnly.values.flatMap { $0 }.allSatisfy { $0.chunk.sourceID == corpus.notes.id })
    }

    @Test("Kinds get keyword lists smallest first, only while together they hold at most a quarter of the scope")
    func keywordKindsAreBoundedTogether() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchbrain-federated-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try NotchBrainDatabase(url: directory.appendingPathComponent("retrieval.sqlite"))
        // No kind but the folder holds more than 10% of the chunks, but the
        // six small kinds together hold half of them.
        let shape: [(SourceConnectorKind, Int)] = [
            (.folder, 50), (.browserProfile, 5), (.appleNotes, 9), (.calendar, 9),
            (.contacts, 9), (.messages, 9), (.reminders, 9),
        ]
        var sourceOfKind: [String: UUID] = [:]
        for (kind, count) in shape {
            let source = StoredSource(kind: kind.rawValue, displayName: kind.rawValue)
            try await database.save(source: source)
            try await database.replaceSourceDocuments(sourceID: source.id, documents: (0..<count).map { index in
                StoredDocument(
                    sourceID: source.id, externalID: "\(kind.rawValue)-\(index)", title: "Item \(index)",
                    text: "Item \(index) of \(kind.rawValue).", sourceLabel: kind.rawValue
                )
            })
            sourceOfKind[kind.rawValue] = source.id
        }

        let federation = await HybridEvidenceRetriever(database: database).federationScope(in: nil)
        #expect(Set(federation.kindOfSource.values) == Set(shape.map(\.0.rawValue)))
        // 5 + 9 + 9 = 23 of 100 chunks; one more kind would make 32.
        #expect(Set(federation.keywordKinds.keys) == ["browserProfile", "appleNotes", "calendar"])
        #expect(federation.keywordKinds["appleNotes"] == [sourceOfKind["appleNotes"]!])

        let unbounded = await HybridEvidenceRetriever(
            database: database, configuration: .init(federatedKeywordTotalShare: 1)
        ).federationScope(in: nil)
        #expect(Set(unbounded.keywordKinds.keys) == Set(shape.dropFirst().map(\.0.rawValue)))

        // The shares are of the scope: without the folder, only the browser
        // history (5 of 50) is at most 10% of what is left.
        let withoutFolder = Set(sourceOfKind.filter { $0.key != "folder" }.values)
        let scoped = await HybridEvidenceRetriever(database: database).federationScope(in: withoutFolder)
        #expect(Set(scoped.keywordKinds.keys) == ["browserProfile"])
        #expect(scoped.kindOfSource.count == 6)
    }

    @Test("Per-kind vector lists from one pass equal a restricted vector search of each kind")
    func groupedVectorSearchEqualsRestrictedSearches() async throws {
        let corpus = try await BulkCorpus.make(mailCount: 300, folderCount: 120)
        defer { corpus.remove() }
        let kinds: [UUID: String] = [
            corpus.mail.id: "appleMail", corpus.folder.id: "folder",
            corpus.notes.id: "appleNotes", corpus.reminders.id: "reminders",
        ]
        let grouped = try await corpus.database.nearestChunkMatches(
            to: Self.queryVector, indexIdentifier: Self.identifier, limit: 16, groups: kinds, groupLimit: 16
        )
        let global = try await corpus.database.nearestChunkMatches(to: Self.queryVector, indexIdentifier: Self.identifier, limit: 16)
        #expect(grouped.matches == global.matches)
        #expect(Set(grouped.groupMatches.keys) == Set(kinds.values))
        for (sourceID, kind) in kinds {
            let restricted = try await corpus.database.nearestChunkMatches(
                to: Self.queryVector, indexIdentifier: Self.identifier, limit: 16, sourceIDs: [sourceID]
            )
            #expect(grouped.groupMatches[kind] == restricted.matches, "\(kind)")
        }
        // Grouping inside a scope keeps the scope.
        let scoped = try await corpus.database.nearestChunkMatches(
            to: Self.queryVector, indexIdentifier: Self.identifier, limit: 16,
            sourceIDs: [corpus.mail.id], groups: kinds, groupLimit: 16
        )
        #expect(Set(scoped.groupMatches.keys) == ["appleMail"])
    }

    @Test("A vector pass with change counters read beforehand equals one that reads them, and still drops what was deleted since")
    func vectorPassWithPrefetchedCountersKeepsLivenessAndScope() async throws {
        let corpus = try await BulkCorpus.make(mailCount: 3_000, folderCount: 1_000)
        defer { corpus.remove() }
        let kinds: [UUID: String] = [
            corpus.mail.id: "appleMail", corpus.folder.id: "folder",
            corpus.notes.id: "appleNotes", corpus.reminders.id: "reminders",
        ]
        let query = EmbeddingQuery(vector: Self.queryVector, indexIdentifier: Self.identifier)
        let revisions = try await corpus.database.embeddingRevisionsByIdentifier()
        #expect(Set(revisions[Self.identifier].map { Array($0.keys) } ?? []) == Set(kinds.keys))

        let reading = try await corpus.database.nearestChunkMatches(
            to: query, limit: 16, groups: kinds, groupLimit: 16
        )
        let prefetched = try await corpus.database.nearestChunkMatches(
            to: query, revisions: revisions, limit: 16, groups: kinds, groupLimit: 16
        )
        #expect(prefetched.matches == reading.matches)
        #expect(prefetched.groupMatches == reading.groupMatches)
        #expect(prefetched.groupMatches["appleNotes"]?.map(\.chunk.id) == [corpus.note.id])
        #expect(prefetched.searchedSourceIDs == Set(kinds.keys))

        // The scope holds with counters read before.
        let scoped = try await corpus.database.nearestChunkMatches(
            to: query, revisions: revisions, limit: 16, sourceIDs: [corpus.notes.id, corpus.reminders.id],
            groups: kinds, groupLimit: 16
        )
        #expect(Set(scoped.matches.map(\.chunk.id)) == [corpus.note.id, corpus.reminder.id])
        #expect(Set(scoped.groupMatches.keys) == ["appleNotes", "reminders"])

        // The note is deleted and the reminders source removed after the
        // counters were read: the stale counters never bring them back.
        try await corpus.database.replaceSourceDocuments(sourceID: corpus.notes.id, documents: [])
        try await corpus.database.remove(sourceID: corpus.reminders.id)
        let stale = try await corpus.database.nearestChunkMatches(
            to: query, revisions: revisions, limit: 16, groups: kinds, groupLimit: 16
        )
        let returned = Set(stale.matches.map(\.chunk.id)).union(stale.groupMatches.values.flatMap { $0.map(\.chunk.id) })
        #expect(!returned.contains(corpus.note.id))
        #expect(!returned.contains(corpus.reminder.id))
        #expect(stale.groupMatches["appleNotes"] == nil)
        #expect(stale.groupMatches["reminders"] == nil)
        // The global list held only bulk chunks, and still does.
        #expect(stale.matches == reading.matches)

        // And the whole search, which hands those counters over, finds
        // neither.
        let result = try await corpus.retriever(federated: true).search("When was the quarterly budget review moved?", limit: 6)
        #expect(!result.rankedCandidates.contains { $0.chunkID == corpus.note.id || $0.chunkID == corpus.reminder.id })
        #expect(result.rankedCandidates.allSatisfy { [corpus.mail.id, corpus.folder.id].contains($0.sourceID) })
    }

    @Test("The hybrid search with its vector pass beside the keyword lists ranks as the vector search alone does")
    func hybridSearchKeepsTheVectorListsOfTheDatabase() async throws {
        let corpus = try await BulkCorpus.make(mailCount: 3_000, folderCount: 1_000)
        defer { corpus.remove() }
        let question = "When was the quarterly budget review moved?"
        let retriever = corpus.retriever(federated: true)
        let keyword = try await retriever.searchLexical(question, limit: 6)
        // The cited follow-up call: the keyword stage already ran.
        let handedOver = try await retriever.search(question, limit: 6, keywordMatches: keyword.keywordMatches)
        let fresh = try await retriever.search(question, limit: 6)
        #expect(handedOver.rankedCandidates == fresh.rankedCandidates)
        #expect(handedOver.evidence.map(\.chunkID) == fresh.evidence.map(\.chunkID))
        let vector = try await corpus.database.nearestChunkMatches(to: Self.queryVector, indexIdentifier: Self.identifier, limit: 16)
        #expect(handedOver.topCosine == vector.matches.first.map { Double($0.cosineSimilarity) })
        #expect(handedOver.semanticCoverageIncomplete == false)
        #expect(handedOver.evidence.contains { $0.chunkID == corpus.note.id })
    }

    // MARK: Through the responder

    @Test("Over thousands of bulk mails, a personal question reads the note; general questions read nothing local")
    func responderAtScaleFindsTheNoteAndKeepsPublicQuestionsGeneral() async throws {
        // Mail that holds every word of the question, and digests on every
        // topic of the public barrage.
        let bulk = (0..<1_000).map { index in
            HybridRetrievalFixture.Note(
                .appleMail, "Quarterly budget review thread \(index)",
                BulkCorpus.bulkText(index, salt: "mail") + " PRIVATE-LEAK-BULK",
                metadata: ["sender": "Finance Team <finance@example.com>"]
            )
        } + (0..<600).map { index in
            HybridRetrievalFixture.Note(
                .appleMail, "Digest \(index)", BulkCorpus.topicalMail(index),
                metadata: ["sender": "Digest Bot <digest@example.com>"]
            )
        }
        let note = HybridRetrievalFixture.Note(
            .appleNotes, "Planning", "Budget review now on Thursday at 14:00 in room 4. PRIVATE-LEAK-NOTE"
        )
        let personal: Set<String> = ["When was my quarterly budget review moved?"]
        let stub = StubIntentClassifier { personal.contains($0.question) ? .personal : .general }
        let fixture = try await HybridRetrievalFixture(
            notes: PublicQuestionLeakBarrageTests.corpus + bulk + [note],
            answers: ["It moved to Thursday. [S1]"],
            intentClassifier: stub
        )
        defer { fixture.removeTemporaryFiles() }

        try await fixture.ask("When was my quarterly budget review moved?")
        #expect(fixture.lastPromptText.contains("PRIVATE-LEAK-NOTE"), "The note is crowded out by \(bulk.count) mails")

        var leaks = [String]()
        let questions = PublicQuestionLeakBarrageTests.classes
            .filter { ["opener", "opener-less", "topic titles", "record topics"].contains($0.name) }
            .flatMap(\.questions)
        for question in questions {
            let answer = try await fixture.ask(question)
            let trace = try #require(fixture.traces.last)
            if !trace.evidence.isEmpty || fixture.lastPromptText.contains("PRIVATE-LEAK") || answer != "A general answer." {
                leaks.append(question)
            }
        }
        #expect(leaks.isEmpty, "\(leaks.count) of \(questions.count) leaked: \(leaks)")
        #expect(stub.callCount > 0)
    }

    // MARK: Fixture

    /// A unit vector at `cosine` to axis 0, the rest on `spreadAxis`.
    static func unit(cosine: Float, spreadAxis: Int) -> [Float] {
        var vector = [Float](repeating: 0, count: dimension)
        vector[0] = cosine
        vector[spreadAxis] += (1 - cosine * cosine).squareRoot()
        return vector
    }

    /// Bulk mail and folder sources that match the question by keyword (every
    /// term, in long chunks) and by meaning (cosine 0.70 to 0.85), one note
    /// that matches two of its terms at cosine 0.66, and one reminder with
    /// none of its words at cosine 0.62.
    struct BulkCorpus {
        let directory: URL
        let database: NotchBrainDatabase
        let mail: StoredSource
        let folder: StoredSource
        let notes: StoredSource
        let reminders: StoredSource
        let note: StoredChunk
        let reminder: StoredChunk
        let chunkCount: Int

        static func make(mailCount: Int, folderCount: Int) async throws -> BulkCorpus {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("notchbrain-federated-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let database = try NotchBrainDatabase(url: directory.appendingPathComponent("retrieval.sqlite"))
            let mail = StoredSource(kind: SourceConnectorKind.appleMail.rawValue, displayName: "Inbox")
            let folder = StoredSource(kind: SourceConnectorKind.folder.rawValue, displayName: "Projects")
            let notes = StoredSource(kind: SourceConnectorKind.appleNotes.rawValue, displayName: "Notes")
            let reminders = StoredSource(kind: SourceConnectorKind.reminders.rawValue, displayName: "Reminders")
            var chunkCount = 0
            for (source, count) in [(mail, mailCount), (folder, folderCount)] {
                let documents = (0..<count).map { index in
                    StoredDocument(
                        sourceID: source.id, externalID: "\(source.kind)-\(index)",
                        title: "Quarterly budget review thread \(index)",
                        text: bulkText(index, salt: source.kind), sourceLabel: source.displayName,
                        modifiedAt: .now
                    )
                }
                chunkCount += try await store(documents, in: source, database: database) { text in
                    let seed = fnv1a(text)
                    let cosine = 0.70 + 0.15 * Float(seed % 1_000) / 1_000
                    return unit(cosine: cosine, spreadAxis: 1 + Int((seed / 1_000) % UInt64(dimension - 1)))
                }
            }
            let noteDocument = StoredDocument(
                sourceID: notes.id, externalID: "note-1", title: "Planning",
                text: "Budget review now on Thursday at 14:00 in room 4.", sourceLabel: notes.displayName, modifiedAt: .now
            )
            chunkCount += try await store([noteDocument], in: notes, database: database) { _ in unit(cosine: 0.66, spreadAxis: 2) }
            let reminderDocument = StoredDocument(
                sourceID: reminders.id, externalID: "reminder-1", title: "Call the accountant",
                text: "Call the accountant about the spreadsheet.", sourceLabel: reminders.displayName, modifiedAt: .now
            )
            chunkCount += try await store([reminderDocument], in: reminders, database: database) { _ in unit(cosine: 0.62, spreadAxis: 3) }
            let note = try #require(try await database.chunks(ids: database.chunkIDs(sourceID: notes.id, documentExternalIDs: ["note-1"])).first)
            let reminder = try #require(try await database.chunks(ids: database.chunkIDs(sourceID: reminders.id, documentExternalIDs: ["reminder-1"])).first)
            return BulkCorpus(
                directory: directory, database: database, mail: mail, folder: folder, notes: notes,
                reminders: reminders, note: note, reminder: reminder, chunkCount: chunkCount
            )
        }

        func retriever(federated: Bool) -> HybridEvidenceRetriever {
            HybridEvidenceRetriever(
                database: database,
                provider: QueryVectorProvider(vector: FederatedRetrievalTests.queryVector),
                embeddingModel: FederatedRetrievalTests.embeddingModel,
                configuration: .init(federatedRetrievalEnabled: federated)
            )
        }

        func remove() {
            try? FileManager.default.removeItem(at: directory)
        }

        /// Stores documents and one vector per chunk; returns the chunk count.
        private static func store(
            _ documents: [StoredDocument],
            in source: StoredSource,
            database: NotchBrainDatabase,
            vector: (String) -> [Float]
        ) async throws -> Int {
            try await database.save(source: source)
            try await database.replaceSourceDocuments(sourceID: source.id, documents: documents)
            let ids = try await database.chunkIDs(sourceID: source.id, documentExternalIDs: Set(documents.map(\.externalID)))
            let chunks = try await database.chunks(ids: ids)
            _ = try await database.saveEmbeddings(chunks.map {
                StoredEmbedding(chunkID: $0.id, vector: vector($0.text), indexIdentifier: FederatedRetrievalTests.identifier)
            })
            return chunks.count
        }

        static let vocabulary = [
            "forecast", "ledger", "invoice", "vendor", "approval", "headcount", "allocation", "variance", "draft",
            "slides", "agenda", "minutes", "owner", "deadline", "status", "summary", "update", "spend", "capex",
            "opex", "region", "team", "plan", "target", "actuals", "quarter", "finance", "review", "notes", "followup",
        ]

        /// About 950 characters that hold every term of the question.
        static func bulkText(_ index: Int, salt: String) -> String {
            var seed = fnv1a("\(salt)-\(index)")
            var words = ["Quarterly", "budget", "review", "moved,", "thread", "\(index)."]
            while words.joined(separator: " ").count < 940 {
                seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                words.append(vocabulary[Int((seed >> 33) % UInt64(vocabulary.count))])
                if seed % 11 == 0 { words.append("budget review moved") }
            }
            return words.joined(separator: " ")
        }

        /// A digest mail on the barrage's topics, close to them by meaning.
        static func topicalMail(_ index: Int) -> String {
            let topics = TopicEmbedder.topics
            let topic = topics[index % topics.count]
            let words = (0..<8).map { topic[($0 + index) % topic.count] }
            return "Weekly digest \(index): " + words.joined(separator: ", ") + ". Our team notes on it. PRIVATE-LEAK-BULK"
        }
    }

    static func fnv1a(_ text: String) -> UInt64 {
        text.utf8.reduce(14_695_981_039_346_656_037) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
    }
}

private struct QueryVectorProvider: InferenceProvider {
    let vector: [Float]
    func status() async -> InferenceProviderStatus { .runtimeMissing }
    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] { input.map { _ in .init(values: vector) } }
    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> { AsyncThrowingStream { $0.finish() } }
    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> { AsyncThrowingStream { $0.finish() } }
}

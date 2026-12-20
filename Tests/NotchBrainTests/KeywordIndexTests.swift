import Foundation
import Testing
@testable import NotchBrain

struct KeywordIndexTests {
    // MARK: - Indexed fields

    @Test
    func metadataColumnHoldsSelectedValuesWithoutKeysIdentifiersOrPaths() {
        let fields = LexicalIndexFields(
            chunkText: "See you at the review.",
            documentTitle: "Quarterly review",
            metadata: [
                "sender": "Nila Quill <nila@example.org>",
                "recipients": "Riya Rao",
                "mailbox": "Archive",
                "messageID": "MSG-99-ID",
                "threadID": "THREAD-77",
                "sentDate": "2026-08-25T10:00:00Z",
                "completed": "true",
                "path": "/Users/alex/Vault/review.eml",
                "url": "https://www.example.org/mail/thread?token=secret",
            ]
        )

        #expect(fields.title == "Quarterly review")
        #expect(fields.body == "See you at the review.")
        #expect(fields.meta == "Nila Quill <nila@example.org>\nRiya Rao\nArchive\nexample.org")
    }

    @Test
    func titleColumnCarriesThePathBelowTheSourceRootOnly() {
        let fields = LexicalIndexFields(
            chunkText: "body",
            documentTitle: "Launch plan",
            metadata: ["path": "/Users/alex/Vault/plans/launch.md", "relativePath": "plans/launch.md", "format": "md"]
        )
        let alreadyNamed = LexicalIndexFields(
            chunkText: "body",
            documentTitle: "private-brief.txt",
            metadata: ["relativePath": "private-brief.txt"]
        )

        #expect(fields.title == "Launch plan\nplans/launch.md")
        #expect(fields.meta.isEmpty)
        #expect(alreadyNamed.title == "private-brief.txt")
    }

    // MARK: - Query expression

    @Test
    func queryTermsDropStopWordsDuplicatesAndSingleCharacters() {
        #expect(LexicalQuery.terms(in: "What did Riya say about the Aurora launch, and the AURORA budget?")
            == ["Riya", "say", "Aurora", "launch", "budget"])
        #expect(LexicalQuery.terms(in: "who am I?").isEmpty)
        #expect(LexicalQuery.terms(in: (1...40).map { "term\($0)" }.joined(separator: " ")).count
            == LexicalQuery.maximumTermCount)
    }

    @Test
    func matchExpressionQuotesEveryTerm() {
        #expect(LexicalQuery.matchExpression(for: ["Aurora", "NOT"], requiringAllTerms: true)
            == "\"Aurora\" AND \"NOT\"")
        #expect(LexicalQuery.matchExpression(for: ["Aurora", "budget"], requiringAllTerms: false)
            == "\"Aurora\" OR \"budget\"")
    }

    // MARK: - Matching

    @Test
    func stemmingAndDiacriticFoldingMatchWordForms() async throws {
        let fixture = try KeywordIndexFixture()
        try await fixture.index([
            fixture.document("pilot", title: "Pilot notes", text: "Riya is launching the café pilots next week.")
        ])

        for query in ["launch", "launched", "cafe", "pilot", "CAFÉ"] {
            #expect(try await fixture.database.searchLexicalChunks(matching: query).count == 1, "\(query)")
        }
        #expect(try await fixture.database.searchLexicalChunks(matching: "lunch").isEmpty)
    }

    @Test
    func metadataKeysIdentifiersAndAbsolutePathsAreNotSearchable() async throws {
        let fixture = try KeywordIndexFixture()
        try await fixture.index([
            fixture.document(
                "/Users/alex/Vault/plans/roadmap.md",
                title: "Roadmap",
                text: "Milestones for the spring release.",
                metadata: [
                    "sender": "Nila Quill",
                    "messageID": "ZEBRA-4471",
                    "sentDate": "2026-08-25",
                    "completed": "true",
                    "path": "/Users/alex/Vault/plans/roadmap.md",
                    "relativePath": "plans/roadmap.md",
                    "url": "https://www.example.org/docs?token=opaque",
                ]
            )
        ])

        for unsearchable in ["sender", "messageID", "ZEBRA", "sentDate", "completed", "alex", "Vault", "token", "Notes"] {
            #expect(try await fixture.database.searchLexicalChunks(matching: unsearchable).isEmpty, "\(unsearchable)")
        }
        for searchable in ["Nila", "roadmap.md", "plans/roadmap.md", "example.org", "milestone"] {
            #expect(try await fixture.database.searchLexicalChunks(matching: searchable).count == 1, "\(searchable)")
        }
    }

    @Test
    func chunksMatchingEveryTermRankBeforePartialMatches() async throws {
        let fixture = try KeywordIndexFixture()
        try await fixture.index([
            fixture.document("aurora-only", title: "Aurora Aurora Aurora", text: "Aurora status. Aurora owner. Aurora."),
            fixture.document("both", title: "Weekly sync", text: "We reviewed the aurora budget together."),
            fixture.document("budget-only", title: "Budget", text: "The budget template."),
            fixture.document("neither", title: "Lunch", text: "Menu for Friday."),
        ])

        let matches = try await fixture.database.searchLexicalChunks(matching: "What is the Aurora budget?")
        let chunks = try await fixture.database.searchChunks(matching: "Aurora budget", matchAllTerms: false)
        let strict = try await fixture.database.searchChunks(matching: "Aurora budget")

        #expect(matches.count == 3)
        #expect(matches.first?.chunk.text == "We reviewed the aurora budget together.")
        #expect(matches.map(\.matchedAllTerms) == [true, false, false])
        #expect(matches.allSatisfy { $0.queryTermCount == 2 })
        #expect(chunks.map(\.id) == matches.map(\.chunk.id))
        #expect(strict.map(\.text) == ["We reviewed the aurora budget together."])
    }

    @Test
    func partialMatchesAreNotAddedWhenEnoughChunksMatchEveryTerm() async throws {
        let fixture = try KeywordIndexFixture()
        let complete = (1...LexicalQuery.minimumAllTermsMatches).map {
            fixture.document("both-\($0)", title: "Sync \($0)", text: "Aurora budget review number \($0).")
        }
        try await fixture.index(complete + [
            fixture.document("aurora-only", title: "Aurora", text: "Aurora status."),
            fixture.document("budget-only", title: "Budget", text: "Budget template."),
        ])

        let matches = try await fixture.database.searchLexicalChunks(matching: "Aurora budget")

        #expect(matches.count == LexicalQuery.minimumAllTermsMatches)
        #expect(matches.allSatisfy { $0.matchedAllTerms })
    }

    // MARK: - Ranking

    @Test
    func titleAndMetadataMatchesOutrankBodyMatches() async throws {
        let fixture = try KeywordIndexFixture()
        try await fixture.index([
            fixture.document("body", title: "Status", text: "Zephyr came up once in the meeting."),
            fixture.document("meta", title: "Invoice", text: "Payment is due on Friday.", metadata: ["sender": "Zephyr Labs"]),
            fixture.document("title", title: "Zephyr", text: "Nothing else to report today."),
        ])

        let matches = try await fixture.database.searchLexicalChunks(matching: "zephyr")

        #expect(matches.map(\.chunk.text) == [
            "Nothing else to report today.",
            "Payment is due on Friday.",
            "Zephyr came up once in the meeting.",
        ])
        #expect(matches.map(\.columns) == [
            LexicalColumnMatches(titleTerms: 1, bodyTerms: 0, metaTerms: 0, matchedTerms: 1),
            LexicalColumnMatches(titleTerms: 0, bodyTerms: 0, metaTerms: 1, matchedTerms: 1),
            LexicalColumnMatches(titleTerms: 0, bodyTerms: 1, metaTerms: 0, matchedTerms: 1),
        ])
        #expect(matches[0].bm25 > matches[1].bm25)
        #expect(matches[1].bm25 > matches[2].bm25)
        #expect(matches[2].bm25 > 0)
    }

    @Test
    func rareTermsOutweighCommonOnes() async throws {
        let fixture = try KeywordIndexFixture()
        let common = (1...12).map {
            fixture.document("status-\($0)", title: "Update \($0)", text: "Project status is unchanged.")
        }
        try await fixture.index(common + [
            fixture.document("rare", title: "Handoff", text: "Quillon moves to the platform team."),
        ])

        let matches = try await fixture.database.searchLexicalChunks(matching: "Quillon project status", limit: 5)

        #expect(matches.first?.chunk.text == "Quillon moves to the platform team.")
    }

    @Test
    func shortRecordsDoNotOutrankALongerNoteThatSaysMore() async throws {
        let fixture = try KeywordIndexFixture()
        // A corpus dominated by short records, like contact cards, plus one
        // ordinary note of roughly 150 words.
        let cards = (1...40).map {
            fixture.document(
                "card-\($0)",
                title: "Person \($0)",
                text: "Organization: Aurora\nRole: Engineer\nPhone: 555-01\($0)"
            )
        }
        let filler = (1...16).map { "Paragraph \($0) covers schedule details for the offsite." }.joined(separator: " ")
        let onceInANote = fixture.document(
            "note-once",
            title: "Offsite planning",
            text: "\(filler) The venue was booked by Aurora last week."
        )
        let twiceInANote = fixture.document(
            "note-twice",
            title: "Vendor review",
            text: "Aurora sent the revised contract. \(filler) We meet Aurora again on Monday."
        )
        try await fixture.index(cards + [onceInANote, twiceInANote])

        let matches = try await fixture.database.searchLexicalChunks(matching: "Aurora", limit: 50)
        let card = try #require(matches.first { $0.chunk.text.hasPrefix("Organization") })
        let once = try #require(matches.first { $0.chunk.documentID == onceInANote.id })

        #expect(matches.count == 42)
        // SQLite's built-in bm25() scores the single mention in the note at
        // about a fifth of a card here.
        #expect(once.bm25 > card.bm25 * 0.75)
        #expect(matches.first?.chunk.documentID == twiceInANote.id)
    }

    @Test
    func searchDocumentsReturnsEachDocumentOnceBestFirst() async throws {
        let fixture = try KeywordIndexFixture()
        let long = (1...60).map { "Section \($0) of the orbit manual explains another procedure." }
            .joined(separator: "\n\n")
        try await fixture.index([
            fixture.document("manual", title: "Orbit manual", text: long),
            fixture.document("memo", title: "Memo", text: "The orbit team meets on Tuesday."),
        ])

        let documents = try await fixture.database.searchDocuments(matching: "orbit", limit: 5)

        #expect(documents.map(\.externalID) == ["manual", "memo"])
    }

    @Test
    func sourceRestrictionHoldsWhenOtherSourcesHoldAllTheBestMatches() async throws {
        let fixture = try KeywordIndexFixture()
        let otherSourceID = UUID()
        // Far more strong matches than a restricted search shortlists.
        try await fixture.index(
            (1...150).map {
                fixture.document("other-\($0)", title: "Orbit", text: "Orbit orbit orbit \($0).", sourceID: otherSourceID)
            },
            sourceID: otherSourceID
        )
        try await fixture.index(
            (1...5).map {
                fixture.document("mine-\($0)", title: "Note \($0)", text: "A passing mention of orbit in note \($0).")
            } + [fixture.document("unrelated", title: "Lunch", text: "Menu for Friday.")]
        )

        let restricted = try await fixture.database.searchLexicalChunks(
            matching: "orbit",
            limit: 3,
            sourceIDs: [fixture.sourceID]
        )
        let twoTerms = try await fixture.database.searchLexicalChunks(
            matching: "orbit menu",
            limit: 10,
            sourceIDs: [fixture.sourceID]
        )
        let unrestricted = try await fixture.database.searchLexicalChunks(matching: "orbit", limit: 3)

        #expect(restricted.count == 3)
        #expect(restricted.allSatisfy { $0.chunk.sourceID == fixture.sourceID })
        #expect(restricted.map(\.bm25) == restricted.map(\.bm25).sorted(by: >))
        #expect(twoTerms.count == 6)
        #expect(twoTerms.allSatisfy { $0.chunk.sourceID == fixture.sourceID })
        #expect(unrestricted.allSatisfy { $0.chunk.sourceID == otherSourceID })
    }

    @Test
    func emptyScopeAndStopWordOnlyQueriesReturnNothing() async throws {
        let fixture = try KeywordIndexFixture()
        try await fixture.index([fixture.document("a", title: "Aurora", text: "Aurora status.")])

        #expect(try await fixture.database.searchLexicalChunks(matching: "Aurora", sourceIDs: []).isEmpty)
        #expect(try await fixture.database.searchLexicalChunks(matching: "Aurora", sourceIDs: [UUID()]).isEmpty)
        #expect(try await fixture.database.searchLexicalChunks(matching: "what is the").isEmpty)
        #expect(try await fixture.database.searchLexicalChunks(matching: "Aurora", sourceIDs: [fixture.sourceID]).count == 1)
    }
}

private struct KeywordIndexFixture {
    let sourceID = UUID()
    let database: NotchBrainDatabase

    init() throws {
        database = try NotchBrainDatabase(
            url: FileManager.default.temporaryDirectory
                .appendingPathComponent("notchbrain-keyword-index-" + UUID().uuidString, isDirectory: true)
                .appendingPathComponent("macbrain.sqlite")
        )
    }

    func document(
        _ externalID: String,
        title: String,
        text: String,
        metadata: [String: String] = [:],
        sourceID: UUID? = nil
    ) -> StoredDocument {
        StoredDocument(
            sourceID: sourceID ?? self.sourceID,
            externalID: externalID,
            title: title,
            text: text,
            sourceLabel: "Apple Notes",
            metadata: metadata
        )
    }

    func index(_ documents: [StoredDocument], sourceID: UUID? = nil) async throws {
        let sourceID = sourceID ?? self.sourceID
        let timestamp = Date(timeIntervalSince1970: 1_780_000_000)
        _ = try await database.commitSourceGeneration(
            record: ConnectorRecord(
                id: sourceID,
                kind: .appleNotes,
                displayName: "Apple Notes",
                configuration: .init(initialSyncCompleted: true),
                status: .ready,
                lastSuccessfulSync: timestamp
            ),
            documents: documents,
            health: ConnectorIndexHealth(
                sourceID: sourceID,
                contentRevision: "r1",
                initialSyncCompleted: true,
                lastSuccessfulSync: timestamp,
                lastVerifiedAt: timestamp
            )
        )
    }
}

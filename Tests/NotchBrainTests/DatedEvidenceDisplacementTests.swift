import Foundation
import Testing
@testable import NotchBrain

/// Scale fix RC2: on a full index every Messages day and every mail carries
/// a date, so the records of a week are mostly day transcripts and mail. A
/// question with a date and a topic must not lose the record the fused
/// ranking put near the top (a reminder at rank 2) to six Messages days of
/// the same week. A question that is only its date keeps reading every
/// record of its dates first. Synthetic content only.
struct DatedEvidenceDisplacementTests {
    typealias Note = HybridRetrievalFixture.Note

    static func instant(_ phrase: String, hours: Double) -> String {
        let range = DatePhraseResolver().resolve(phrase, preferring: .past)!
        return ConnectorMetadataDate.instantString(range.start.addingTimeInterval(hours * 3600))
    }

    /// Distinct chat text per day, so no day is a near duplicate of another.
    static func filler(seed: Int) -> String {
        let words = ["dinner", "train", "weekend", "movie", "football", "garden", "market", "concert", "bakery", "museum",
                     "cousin", "ticket", "beach", "camera", "laptop", "guitar", "picnic", "library", "festival", "bicycle",
                     "pottery", "scooter", "painting", "chess", "yoga", "theatre", "puzzle", "kayak", "lantern", "violin"]
        let stride = [7, 11, 13, 17, 19, 23, 29][seed % 7]
        return (0..<(40 + seed * 7 % 41)).map { words[(seed * 3 + $0 * stride) % words.count] }.joined(separator: " ") + " day\(seed). "
    }

    static let question = "When is my urgent chore due this week?"
    static let queryVector: [Float] = [1, 0, 0]

    /// 48 Messages days and 24 mails of this week that share the question's
    /// words but not its meaning, and one reminder due this week that holds
    /// its meaning but none of its words.
    static var corpus: [Note] {
        var notes = [Note]()
        for day in 0..<48 {
            let filler = Self.filler(seed: day)
            notes.append(.init(
                .messages,
                "Chat with Riya \(day)",
                "Riya: one more urgent chore for the list, maybe.\(day == 0 ? " Urgent chore, urgent chore!" : "") \(filler)PRIV-M\(day)",
                vector: [0.3, 0.954, 0],
                metadata: ["date": instant("this week", hours: 1 + Double(day) * 0.5)]
            ))
        }
        for index in 0..<24 {
            notes.append(.init(
                .appleMail,
                "Weekly digest \(index)",
                "Your urgent chore digest: \(Self.filler(seed: 100 + index))PRIV-D\(index)",
                vector: [0.3, 0, 0.954],
                metadata: ["sender": "Digest <news@example.com>", "date": instant("this week", hours: 2 + Double(index) * 0.5)]
            ))
        }
        notes.append(.init(
            .reminders,
            "Radiator bleed",
            "Bleed the radiators before the guests arrive. PRIV-R1",
            vector: queryVector,
            metadata: ["due": instant("this week", hours: 30)]
        ))
        return notes
    }

    @Test("A reminder the fused ranking put near the top survives seventy-two dated day documents and mails",
          arguments: [false, true])
    func fusedTopCandidateSurvivesDatedBulk(personalLabel: Bool) async throws {
        let classifier: StubIntentClassifier? = personalLabel ? StubIntentClassifier { _ in .personal } : nil
        let fixture = try await HybridRetrievalFixture(
            notes: Self.corpus,
            queryVectors: [Self.question: Self.queryVector],
            intentClassifier: classifier
        )
        defer { fixture.removeTemporaryFiles() }
        try await fixture.ask(Self.question)
        let trace = try #require(fixture.traces.last)
        let evidence = Array(trace.evidence.map(\.item).prefix(PromptBudgetPolicy.standard.maximumEvidenceItems))
        let titles = evidence.map(\.documentTitle)
        // The fixture is the diagnosed case: the reminder ranks near the top
        // of the fused list, by meaning alone.
        #expect(trace.candidates.prefix(EvidenceAcceptancePolicy.protectedFusedRanks).map(\.documentTitle).contains("Radiator bleed"))
        let reminder = try #require(titles.firstIndex(of: "Radiator bleed"), "\(titles) [\(trace.gate?.lexicalReason ?? "-")]")
        let messagesAhead = evidence.prefix(reminder).filter { $0.connectorKind == SourceConnectorKind.messages.rawValue }
        #expect(messagesAhead.count <= EvidenceAcceptancePolicy.maximumPromotedDatedPerKind, "\(titles)")
        #expect(fixture.lastPromptText.contains("PRIV-R1"))
    }

    // MARK: Policy at scale

    static func item(
        _ title: String,
        _ kind: SourceConnectorKind,
        excerpt: String,
        date: String?,
        cosine: Double? = nil
    ) -> RetrievalEvidence {
        var metadata = [String: String]()
        if let date { metadata[RetrievalEvidence.ownDateKeys(of: kind).first!] = date }
        return RetrievalEvidence(
            citationID: "S1", chunkID: UUID(), sourceTitle: title, sourceType: kind.rawValue, sourcePath: "",
            sourceDate: .now, excerpt: excerpt, startOffset: 0, endOffset: 0, pageNumber: nil, score: 1,
            metadata: metadata, signals: RetrievalSignals(lexicalScore: cosine == nil ? 1 : nil, cosineSimilarity: cosine)
        )
    }

    static func days(_ count: Int, excerpt: String = "an urgent chore came up") -> [RetrievalEvidence] {
        (0..<count).map { day in
            item("Day \(day)", .messages, excerpt: excerpt, date: instant("this week", hours: 1 + Double(day)))
        }
    }

    @Test("The date is the whole question only when it names no topic")
    func wholeDateQuestions() {
        let policy = EvidenceAcceptancePolicy()
        for question in ["What happened on 3 March?", "my messages yesterday", "What did we discuss last Tuesday?",
                         "What did I do this week?"] {
            #expect(policy.isWholeDateQuestion(question), "\(question)")
        }
        for question in [Self.question, "When is the priority reminder due this week?",
                         "What did Riya say about the venue last week?"] {
            #expect(!policy.isWholeDateQuestion(question), "\(question)")
        }
    }

    @Test("Hybrid enrichment keeps the fused top three within the evidence and caps dated records per kind")
    func enrichmentProtectsFusedTop() throws {
        let policy = EvidenceAcceptancePolicy()
        let range = try #require(policy.userTimeRange(of: "What did we discuss this week?"))
        let accepted = Self.days(16)
        let reminder = Self.item("Radiator bleed", .reminders, excerpt: "Bleed the radiators", date: nil, cosine: 0.9)
        let hybrid = [accepted[0], reminder] + accepted.dropFirst().prefix(4)
        let result = policy.enrichingWithinDates(
            EvidenceSearchResult(evidence: Array(hybrid), isLowConfidence: false),
            accepted: EvidenceSearchResult(evidence: accepted, isLowConfidence: false),
            in: range,
            prompt: Self.question,
            keepsMeaningFound: true
        )
        let titles = result.evidence.map(\.sourceTitle)
        let budget = PromptBudgetPolicy.standard.maximumEvidenceItems
        let index = try #require(titles.firstIndex(of: "Radiator bleed"))
        #expect(index < budget, "\(titles)")
        #expect(titles.prefix(index).count <= EvidenceAcceptancePolicy.maximumDatedAheadOfProtected, "\(titles)")
        #expect(titles.prefix(EvidenceAcceptancePolicy.maximumPromotedDatedPerKind) == ["Day 0", "Day 1"], "\(titles)")
        // Every accepted chunk stays.
        #expect(Set(accepted.map(\.chunkID)).isSubset(of: Set(result.evidence.map(\.chunkID))))
        #expect(result.evidence.map(\.citationID) == (1...result.evidence.count).map { "S\($0)" })
    }

    @Test("A question that is only its date still reads every record of its dates first")
    func wholeDateKeepsEveryDatedRecordFirst() throws {
        let policy = EvidenceAcceptancePolicy()
        let question = "What did we discuss this week?"
        let range = try #require(policy.userTimeRange(of: question))
        let accepted = Self.days(16, excerpt: "talked about dinner")
        let reminder = Self.item("Radiator bleed", .reminders, excerpt: "Bleed the radiators", date: nil, cosine: 0.9)
        let hybrid = [accepted[0], reminder] + accepted.dropFirst().prefix(4)
        let enriched = policy.enrichingWithinDates(
            EvidenceSearchResult(evidence: Array(hybrid), isLowConfidence: false),
            accepted: EvidenceSearchResult(evidence: accepted, isLowConfidence: false),
            in: range,
            prompt: question,
            keepsMeaningFound: true
        )
        #expect(enriched.evidence.map(\.sourceTitle) == accepted.map(\.sourceTitle) + ["Radiator bleed"])

        let mixed = [reminder] + accepted
        let put = policy.puttingDatedFirst(EvidenceSearchResult(evidence: mixed, isLowConfidence: false), in: range, prompt: question)
        #expect(put.evidence.map(\.sourceTitle) == accepted.map(\.sourceTitle) + ["Radiator bleed"])
    }

    @Test("Keyword evidence keeps its top three ahead of more than three dated candidates")
    func puttingDatedFirstProtectsTopRanks() throws {
        let policy = EvidenceAcceptancePolicy()
        let range = try #require(policy.userTimeRange(of: Self.question))
        let undated = (0..<3).map { Self.item("Chore list \($0)", .appleNotes, excerpt: "urgent chore", date: nil) }
        let lexical = undated + Self.days(12)
        let result = policy.puttingDatedFirst(EvidenceSearchResult(evidence: lexical, isLowConfidence: false), in: range, prompt: Self.question)
        let titles = result.evidence.map(\.sourceTitle)
        #expect(Array(titles.prefix(5)) == ["Day 0", "Day 1", "Chore list 0", "Chore list 1", "Chore list 2"], "\(titles)")
        #expect(titles.count == lexical.count)
    }

    @Test("Dated records fetched for insertion hold the topic, two of a kind at most")
    func insertionCapsPerKindAndRequiresTopic() throws {
        let policy = EvidenceAcceptancePolicy()
        let range = try #require(policy.userTimeRange(of: Self.question))
        let this = { (hours: Double) in Self.instant("this week", hours: hours) }
        let candidates = Self.days(30)
            + (0..<10).map { Self.item("Digest \($0)", .appleMail, excerpt: "urgent chore digest", date: this(2)) }
            + (0..<10).map { Self.item("Dinner \($0)", .messages, excerpt: "dinner plans", date: this(3)) }
            + [Self.item("Chore", .reminders, excerpt: "the urgent chore", date: this(4))]
        let kept = policy.datedForInsertion(
            EvidenceSearchResult(evidence: candidates, isLowConfidence: false),
            in: range,
            prompt: Self.question
        )
        let byKind = Dictionary(grouping: kept.evidence, by: \.sourceType).mapValues(\.count)
        #expect(byKind == ["messages": 2, "appleMail": 2, "reminders": 1], "\(byKind)")
        #expect(!kept.evidence.contains { $0.sourceTitle.hasPrefix("Dinner") })

        // The date alone: every dated record, uncapped.
        let whole = policy.datedForInsertion(
            EvidenceSearchResult(evidence: candidates, isLowConfidence: false),
            in: range,
            prompt: "What did we discuss this week?"
        )
        #expect(whole.evidence.count == candidates.count)
    }

    @Test("The dated fetch for a question with a topic reads the newest records of every kind")
    func datedFetchReadsEveryKind() async throws {
        let range = try #require(DatePhraseResolver().resolve("this week", preferring: .past))
        let kinds: [(SourceConnectorKind, String, Int)] = [
            (.appleMail, "date", 8), (.calendar, "start", 8), (.reminders, "due", 8),
            (.browserProfile, "timestamp", 8), (.messages, "date", 3), (.photos, "created", 2),
        ]
        var notes = [Note]()
        for (kind, key, count) in kinds {
            for index in 0..<count {
                notes.append(.init(kind, "\(kind.rawValue) record \(index)", "Record \(index) of \(kind.rawValue).",
                                   metadata: [key: Self.instant("this week", hours: 1 + Double(index))]))
            }
        }
        let fixture = try await HybridRetrievalFixture(notes: notes)
        defer { fixture.removeTemporaryFiles() }
        let limit = PromptBudgetPolicy.standard.maximumEvidenceItems
        let everyKind = await fixture.repository.datedEvidence(in: range.interval, keepsEveryKind: true)
        let counts = Dictionary(grouping: everyKind.evidence, by: \.sourceType).mapValues(\.count)
        for (kind, _, count) in kinds {
            #expect(counts[kind.rawValue] == min(count, limit), "\(kind.rawValue): \(counts)")
        }
        // Newest first across kinds.
        let dates = everyKind.evidence.compactMap(\.documentDate)
        #expect(dates == dates.sorted(by: >))
        // The default keeps the newest overall, as before.
        let newest = await fixture.repository.datedEvidence(in: range.interval)
        #expect(newest.evidence.count == limit)
    }
}

import XCTest
@testable import MacBrain

final class CitationSupportCheckTests: XCTestCase {
    private let utc = TimeZone(identifier: "UTC")!
    /// 2026-12-23 10:00 UTC.
    private let now = Date(timeIntervalSince1970: 1_798_020_000)

    private var checker: CitationSupportCheck {
        let now = now
        return CitationSupportCheck(timeZone: utc, now: { now })
    }

    private func evidence(
        _ id: String,
        title: String = "Plumber quote",
        type: SourceConnectorKind = .appleNotes,
        date: Date? = nil,
        metadata: [String: String] = [:],
        _ excerpt: String
    ) -> RetrievalEvidence {
        RetrievalEvidence(
            citationID: id, chunkID: UUID(), sourceTitle: title, sourceType: type.rawValue,
            sourcePath: "note-\(id)", sourceDate: date, excerpt: excerpt, startOffset: 0,
            endOffset: excerpt.count, pageNumber: nil, score: 1, metadata: metadata
        )
    }

    private func unsupported(_ answer: String, _ evidence: [RetrievalEvidence]) -> [String] {
        checker.check(answer, evidence: evidence).unsupported.map(\.text)
    }

    // MARK: Numbers

    func testNumbersMustAppearInTheCitedBlockAfterNormalisation() {
        let quote = [evidence("S1", "Harbor Plumbing quoted 1200 dollars, 480.00 for parts, on invoice total 007.")]

        XCTAssertEqual(unsupported("Harbor Plumbing quoted 1,200 dollars [S1].", quote), [])
        XCTAssertEqual(unsupported("Parts cost $480 [S1].", quote), [])
        XCTAssertEqual(unsupported("The total was 7 [S1].", quote), [])
        XCTAssertEqual(unsupported("Harbor Plumbing quoted 1,250 dollars [S1].", quote), ["1,250"])
        XCTAssertEqual(unsupported("Parts cost 48 dollars [S1].", quote), ["48"])
    }

    func testNumberWordsAndClockTimesInTheBlockSupportDigits() {
        let visit = [evidence("S1", title: "Plumber visit", "Harbor Plumbing comes Thursday at nine in the morning; the call is at 17:00.")]

        XCTAssertEqual(unsupported("Harbor Plumbing comes on Thursday at 9 AM [S1].", visit), [])
        XCTAssertEqual(unsupported("The call is at 5pm [S1].", visit), [])
        XCTAssertEqual(unsupported("The call is at 5:00 [S1].", visit), [])
        XCTAssertEqual(unsupported("Harbor Plumbing comes at 10 AM [S1].", visit), ["10"])
    }

    // MARK: Dates

    func testDatesMatchAcrossFormats() {
        let booking = [evidence("S1", title: "Venue booking", "The hall is booked for 2026-12-23.")]

        for answer in [
            "The hall is booked for 23 December [S1].",
            "The hall is booked for December 23rd, 2026 [S1].",
            "The hall is booked for 23/12/2026 [S1].",
            "The hall is booked for Dec 23 [S1].",
        ] {
            XCTAssertEqual(unsupported(answer, booking), [], answer)
        }
        XCTAssertEqual(unsupported("The hall is booked for 24 December [S1].", booking), ["24 December"])
        XCTAssertEqual(
            unsupported("The hall is booked for 23 December 2025 [S1].", booking),
            ["23 December 2025"],
            "A year the answer gives must be the block's."
        )
    }

    func testTheBlockHeaderDatesAndRelativeDaysSupportADate() throws {
        let sent = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-18T09:14:00Z"))
        let mail = [evidence("S1", title: "Deposit", type: .appleMail, date: sent, "Please pay the deposit.")]
        XCTAssertEqual(unsupported("The landlord asked on 18 December [S1].", mail), [], "The header's item date.")

        let reminder = [evidence("S1", title: "Dentist", "Dentist appointment tomorrow at 4.")]
        XCTAssertEqual(
            unsupported("The dentist appointment is on 24 December at 4 [S1].", reminder), [],
            "A relative day in the block is the day it names today."
        )
    }

    // MARK: Names

    func testCapitalisedNamesMustAppearIgnoringCaseAndPossessives() {
        let venue = [evidence("S1", title: "Venue", "riya booked the hall; Karan pays the deposit.")]

        XCTAssertEqual(unsupported("The hall was booked by Riya [S1].", venue), [])
        XCTAssertEqual(unsupported("The deposit is Karan's to pay [S1].", venue), [])
        XCTAssertEqual(unsupported("The hall was booked by Arjun [S1].", venue), ["Arjun"])
        XCTAssertEqual(
            unsupported("Arjun booked the hall [S1].", venue), [],
            "A sentence's first word says nothing by its capital."
        )
        XCTAssertEqual(
            unsupported("On Thursday, the hall in Apple Notes was booked [S1].", venue), [],
            "Weekdays, months and source names are common words."
        )
        XCTAssertEqual(unsupported("- **Booked by:** Arjun [S1]", venue), [], "A label's value opens a clause.")
    }

    func testANameTheQuestionWritesIsNotTheModelsClaim() {
        let quote = [evidence("S1", title: "Quote", "Harbor Plumbing quoted 480 dollars for the sink.")]
        let question = "What did Dev Kapoor from Harbor Plumbing quote for the sink?"
        func flagged(_ answer: String, asked: String = question) -> [String] {
            checker.check(answer, evidence: quote, question: asked).unsupported.map(\.text)
        }

        XCTAssertEqual(flagged("The quote from Dev Kapoor was 480 dollars [S1]."), [])
        XCTAssertEqual(
            flagged("The quote from Dev Kapoor was 480 dollars [S1].", asked: ""), ["Dev", "Kapoor"],
            "Without the question the names are the model's."
        )
        XCTAssertEqual(flagged("The quote from Arjun was 480 dollars [S1]."), ["Arjun"], "A name the question never wrote.")
        XCTAssertEqual(
            flagged("The quote from Dev Kapoor was 520 dollars [S1].", asked: "Was the quote 520 dollars, Dev Kapoor?"),
            ["520"],
            "Only names: a number the question writes still needs the cited block."
        )
        XCTAssertEqual(
            flagged("The quote from Dev Arjun was 480 dollars [S1]."), ["Arjun"],
            "Every part of a name must be held."
        )
    }

    func testANameInsideAHostOrFileTokenOfTheCitedBlockHolds() {
        let visit = [evidence(
            "S1", title: "Board",
            "Visited https://lumentrack.app/board/orbitplanner and saved ada@quillworks.io notes in harborchecklist.md."
        )]
        let other = [evidence("S1", title: "Board", "Visited the board yesterday.")]

        XCTAssertEqual(unsupported("The board is on Lumentrack [S1].", visit), [])
        XCTAssertEqual(unsupported("The board is on Lumen Track [S1].", visit), [], "Parts joined as the host writes them.")
        XCTAssertEqual(unsupported("The page was Orbitplanner [S1].", visit), [], "A path segment of an address.")
        XCTAssertEqual(unsupported("Ada works at Quillworks [S1].", visit), [], "The domain of an email.")
        XCTAssertEqual(unsupported("The list is the Harbor checklist [S1].", visit), [], "Inside a file name.")
        XCTAssertEqual(unsupported("The board is on Lumentrack [S1].", other), ["Lumentrack"])
        XCTAssertEqual(unsupported("The board is on Zentrack [S1].", visit), ["Zentrack"])
        XCTAssertEqual(
            unsupported("The board was made by Lu [S1].", visit), ["Lu"],
            "A short part does not match inside a host."
        )
        let tracked = [evidence("S1", title: "Board", "Opened lumentrack.app/board?ref=markzen#ellafold today.")]
        XCTAssertEqual(unsupported("Lumentrack sent it [S1].", tracked), [])
        XCTAssertEqual(
            unsupported("The board was shared by Mark and Ella [S1].", tracked), ["Mark", "Ella"],
            "A query or fragment is not searched for names."
        )
    }

    func testAShortNameInsideALongerAddressWordDoesNotHold() {
        let visit = [evidence(
            "S1", title: "Saved pages",
            "Exported bookmarks.html, opened trademark.io/search and getlumen.io/start, then mailed ops@hollowmarkets.io."
        )]

        XCTAssertEqual(
            unsupported("The export was made by Mark [S1].", visit), ["Mark"],
            "Four letters in the middle or at the end of a longer word are chance."
        )
        XCTAssertEqual(unsupported("The search was run by Trade [S1].", visit), [], "A segment's start is a boundary.")
        XCTAssertEqual(unsupported("The page belongs to Lumen [S1].", visit), [], "Five letters may end a segment.")
        XCTAssertEqual(
            unsupported("The ops team is at Markets [S1].", visit), [],
            "Six or more letters may sit anywhere in a segment."
        )
        XCTAssertEqual(unsupported("The ops team is at Arke [S1].", visit), ["Arke"])
        XCTAssertEqual(unsupported("The ops team is at Llowm [S1].", visit), ["Llowm"])
        XCTAssertEqual(
            unsupported("The page was saved by Ark [S1].", visit), ["Ark"],
            "Fewer than four letters never match inside an address."
        )
    }

    func testAHyphenatedNameHoldsWithItsPartsJoinedInAnAddress() {
        let mail = [evidence("S1", title: "Mail", "Sent from joann@quillworks.io.")]
        let other = [evidence("S1", title: "Mail", "Sent from joan@quillworks.io.")]

        XCTAssertEqual(
            unsupported("It was Jo-Ann [S1].", mail), [],
            "Neither part is long enough alone; joined they are the email's name."
        )
        XCTAssertEqual(unsupported("It was Jo-Ann [S1].", other), ["Jo-Ann"])
        XCTAssertEqual(unsupported("It was Jo-Anna [S1].", mail), ["Jo-Anna"])
        let bakery = [evidence("S1", title: "Bakery", "Order from jo-annbakes.com/menu today.")]
        XCTAssertEqual(
            unsupported("Order from Jo-Ann [S1].", bakery), [],
            "Joined across the host's hyphen: the whole host starts with the name."
        )
    }

    func testANameFromTheQuestionStillNeedsTheBlockForEveryOtherClaim() {
        let visit = [evidence("S1", title: "Visit", "Harbor Plumbing is booked for 23 December at nine.")]
        let question = "Is Priya from Harbor Plumbing coming on 24 December at ten?"

        XCTAssertEqual(
            checker.check("Priya from Harbor Plumbing is booked for 24 December at 10 [S1].", evidence: visit, question: question)
                .unsupported.map(\.text),
            ["24 December", "10"],
            "Dates and numbers the question writes are still the block's to hold."
        )
        XCTAssertTrue(
            checker.check("Priya from Harbor Plumbing is booked for 23 December at nine [S1].", evidence: visit, question: question)
                .isSupported
        )
        XCTAssertEqual(
            checker.check("Priya is booked [S9].", evidence: visit, question: question).unknownCitationIDs, ["S9"],
            "An ID no block has is still unsupported."
        )
    }

    func testAddressTokens() {
        for token in ["example.com", "lumentrack.app/board", "a@b.io", "plan.md", "foo/bar"] {
            XCTAssertTrue(CitationSupportCheck.isAddressToken(token), token)
        }
        for token in ["1.50", "today.", "word", "a.", "/x", "4.5gb"] {
            XCTAssertFalse(CitationSupportCheck.isAddressToken(token), token)
        }
    }

    // MARK: Addresses and identifiers

    func testEmailsURLsAndIdentifiersAreNormalised() {
        let ticket = [evidence(
            "S1", title: "Release ticket",
            "Ticket ORBIT 731 ships version 1.2.3. Contact Nila.Quill@Example.com or see https://status.example.com/orbit/ and the notes in plan.md."
        )]

        XCTAssertEqual(unsupported("The ticket is ORBIT-731 [S1].", ticket), [])
        XCTAssertEqual(unsupported("It ships v1.2.3 [S1].", ticket), [])
        XCTAssertEqual(unsupported("Write to nila.quill@example.com [S1].", ticket), [])
        XCTAssertEqual(unsupported("See www.status.example.com/orbit [S1].", ticket), [])
        XCTAssertEqual(unsupported("See https://status.example.com/orbit/ [S1].", ticket), [])
        XCTAssertEqual(unsupported("The plan is in plan.md [S1].", ticket), [])

        XCTAssertEqual(unsupported("The ticket is ORBIT-732 [S1].", ticket), ["ORBIT-732"])
        XCTAssertEqual(unsupported("It ships v1.2.4 [S1].", ticket), ["v1.2.4"])
        XCTAssertEqual(unsupported("Write to nila@example.com [S1].", ticket), ["nila@example.com"])
        XCTAssertEqual(unsupported("See https://status.example.org [S1].", ticket), ["https://status.example.org"])
        XCTAssertEqual(unsupported("Order #4521 is open [S1].", ticket), ["#4521"])
    }

    // MARK: Sentences and citations

    func testEachSentenceIsCheckedAgainstTheBlocksItCites() {
        let blocks = [
            evidence("S1", title: "Quote", "Harbor Plumbing quoted 480 dollars."),
            evidence("S2", title: "Visit", "The visit is on Thursday."),
        ]

        XCTAssertEqual(unsupported("Harbor Plumbing quoted 480 dollars [S1]. The visit is on Thursday [S2].", blocks), [])
        XCTAssertEqual(
            unsupported("Harbor Plumbing quoted 480 dollars [S2].", blocks), ["480", "Plumbing"],
            "A claim is checked against the block its sentence cites, not every block."
        )
        XCTAssertEqual(unsupported("It costs 480 dollars and comes on Thursday [S1][S2].", blocks), [])
        XCTAssertEqual(
            unsupported("Harbor Plumbing quoted 480 dollars. [S1] The visit is on Thursday. [S2]", blocks), [],
            "A citation after the full stop belongs to the sentence before it."
        )
        XCTAssertEqual(
            unsupported("Some 900 people might come. Harbor Plumbing quoted 480 dollars [S1].", blocks), [],
            "A sentence without a citation is not checked here."
        )
        XCTAssertEqual(unsupported("- Quote: 480 dollars [S1]\n- Visit: Friday 9 [S2]", blocks), ["9"])
    }

    func testFalseCitationShapesAreUnsupported() {
        let blocks = [evidence("S1", "Harbor Plumbing quoted 480 dollars.")]

        let quarter = checker.check("Harbor Plumbing quoted 480 dollars [Q3].", evidence: blocks)
        XCTAssertEqual(quarter.unknownCitationIDs, ["Q3"])
        XCTAssertFalse(quarter.isSupported)
        XCTAssertEqual(quarter.supportedSentences, 0)

        let beyond = checker.check("It was 480 dollars [S1]. The visit is Friday [S9].", evidence: blocks)
        XCTAssertEqual(beyond.unknownCitationIDs, ["S9"])
        XCTAssertEqual(beyond.citedSentences, 2)
        XCTAssertEqual(beyond.supportedSentences, 1)

        let supported = checker.check("It was 480 dollars [S1].", evidence: blocks)
        XCTAssertTrue(supported.isSupported)
        XCTAssertEqual(supported.citedSentences, 1)
        XCTAssertEqual(supported.supportedSentences, 1)
    }

    func testCorrectionNamesTheUnsupportedClaimsAndValidIDsButNoBlockText() {
        let blocks = [evidence("S1", "Harbor Plumbing quoted 480 dollars to repair the kitchen sink.")]
        let result = checker.check("Arjun from Harbor Plumbing quoted 520 dollars [S1]. It is due Friday [Q3].", evidence: blocks)

        let correction = CitationSupportCheck.correction(for: result, citationIDs: ["S1", "S2"])

        XCTAssertTrue(correction.contains("\"520\""), correction)
        XCTAssertTrue(correction.contains("[Q3]"), correction)
        XCTAssertTrue(correction.contains("the source blocks are [S1], [S2]"), correction)
        XCTAssertTrue(correction.contains(NotFoundSentinel.token))
        XCTAssertFalse(correction.contains("kitchen sink"), "The correction carries nothing of the blocks.")
    }

    func testStaleMarkersAreRemovedFromHistoryText() {
        XCTAssertEqual(
            CitationValidator.removingCitationMarkers(
                from: "He quoted 480 dollars [S1]. The visit is Thursday [S2][S3].\n\n### Sources\n- [S1](file:///tmp/q.md) [folder] Quote\n- [S2] [appleNotes] Visit"
            ),
            "He quoted 480 dollars. The visit is Thursday.\n\n### Sources\n- [folder] Quote\n- [appleNotes] Visit"
        )
    }
}

final class CitationSupportResponderTests: XCTestCase {
    private var directory: URL?

    override func tearDown() {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        super.tearDown()
    }

    private let question = "What did Harbor Plumbing charge for the kitchen sink?"

    func testSupportedAnswerIsShownAfterOneRequest() async throws {
        let fixture = try await makeFixture(answers: ["Harbor Plumbing quoted 480 dollars for the kitchen sink [S1]."])

        let answer = try await fixture.ask(question)

        let trace = try XCTUnwrap(fixture.traces.last)
        XCTAssertEqual(trace.terminal, "ready")
        XCTAssertTrue(answer.hasPrefix("Harbor Plumbing quoted 480 dollars for the kitchen sink [S1].\n\n### Sources\n"))
        XCTAssertEqual(fixture.provider.chatCallCount, 1)
        let support = try XCTUnwrap(trace.citationSupport)
        XCTAssertFalse(support.retried)
        XCTAssertEqual(support.first.citedSentences, 1)
        XCTAssertEqual(support.first.supportedSentences, 1)
        XCTAssertTrue(support.finalSupported)
    }

    func testUnsupportedAnswerIsAskedAgainOnceWithACorrection() async throws {
        let fixture = try await makeFixture(answers: [
            "Harbor Plumbing quoted 520 dollars for the kitchen sink [S1].",
            "Harbor Plumbing quoted 480 dollars for the kitchen sink [S1].",
        ])

        let answer = try await fixture.ask(question)

        let trace = try XCTUnwrap(fixture.traces.last)
        XCTAssertEqual(trace.terminal, "ready")
        XCTAssertTrue(answer.hasPrefix("Harbor Plumbing quoted 480 dollars"))
        XCTAssertFalse(answer.contains("520"))
        XCTAssertEqual(fixture.provider.chatCallCount, 2)

        let first = try XCTUnwrap(fixture.provider.calls.first)
        let retry = try XCTUnwrap(fixture.provider.calls.last)
        XCTAssertEqual(retry.first, first.first, "The same source blocks.")
        let correction = try XCTUnwrap(retry.last?.content)
        XCTAssertTrue(correction.hasPrefix(question), "The question, then the correction.")
        XCTAssertTrue(correction.contains("Your previous reply stated \"520\""), correction)

        let support = try XCTUnwrap(trace.citationSupport)
        XCTAssertTrue(support.retried)
        XCTAssertEqual(support.first.unsupportedClaims, 1)
        XCTAssertEqual(support.first.unsupportedKinds, ["number"])
        XCTAssertEqual(support.retry?.isSupported, true)
        XCTAssertTrue(support.finalSupported)
    }

    func testAnswerUnsupportedTwiceFallsBackToTheEvidence() async throws {
        let fixture = try await makeFixture(answers: [
            "Harbor Plumbing quoted 520 dollars [S1].",
            "The quote from Arjun was 480 dollars [S1].",
            "Never asked for.",
        ])

        let answer = try await fixture.ask(question)

        let trace = try XCTUnwrap(fixture.traces.last)
        XCTAssertEqual(trace.terminal, "citation-fallback")
        XCTAssertTrue(answer.hasPrefix(StreamingChatResponder.evidenceFallbackOpening))
        XCTAssertFalse(answer.contains("520"))
        XCTAssertFalse(answer.contains("Arjun"))
        XCTAssertEqual(fixture.provider.chatCallCount, 2, "One corrective request, no more.")
        let support = try XCTUnwrap(trace.citationSupport)
        XCTAssertEqual(support.retry?.unsupportedKinds, ["name"])
        XCTAssertFalse(support.finalSupported)
    }

    func testANameRestatedFromTheQuestionIsAcceptedFirstTime() async throws {
        let fixture = try await makeFixture(answers: [
            "Harbor Plumbing quoted Meera 480 dollars for the kitchen sink [S1].",
            "Never asked for.",
        ])

        let answer = try await fixture.ask("What did Harbor Plumbing quote Meera for the kitchen sink?")

        let trace = try XCTUnwrap(fixture.traces.last)
        XCTAssertEqual(trace.terminal, "ready")
        XCTAssertFalse(trace.evidence.isEmpty, "The answer was checked against blocks.")
        XCTAssertTrue(answer.hasPrefix("Harbor Plumbing quoted Meera 480 dollars"))
        XCTAssertEqual(fixture.provider.chatCallCount, 1)
        let support = try XCTUnwrap(trace.citationSupport)
        XCTAssertFalse(support.retried)
        XCTAssertTrue(support.finalSupported)
    }

    func testTheSameNameIsTheModelsClaimWhenTheQuestionNeverWroteIt() async throws {
        let fixture = try await makeFixture(answers: [
            "Harbor Plumbing quoted Meera 480 dollars for the kitchen sink [S1].",
            "Harbor Plumbing quoted 480 dollars for the kitchen sink [S1].",
        ])

        let answer = try await fixture.ask("What did Harbor Plumbing quote for the kitchen sink?")

        XCTAssertEqual(fixture.provider.chatCallCount, 2)
        XCTAssertFalse(answer.contains("Meera"))
        XCTAssertEqual(fixture.traces.last?.citationSupport?.first.unsupportedKinds, ["name"])
    }

    func testAFallbackAfterTwoUnsupportedRepliesLeadsWithTheBlockTheyCited() async throws {
        let fixture = try await makeFixture(answers: [
            "Harbor Plumbing quoted 520 dollars [S2].",
            "The quote from Arjun was 480 dollars [S2].",
            "Never asked for.",
        ])

        let answer = try await fixture.ask("What did Harbor Plumbing quote and when are they booked?")

        let trace = try XCTUnwrap(fixture.traces.last)
        XCTAssertEqual(trace.terminal, "citation-fallback")
        XCTAssertEqual(trace.evidence.count, 2, "Both blocks reach the model.")
        let shown = answer.split(separator: "\n").filter { $0.hasPrefix("- [S") }.map { String($0.prefix(6)) }
        XCTAssertEqual(shown.first, "- [S2]", answer)
        XCTAssertFalse(answer.contains("520"))
        XCTAssertFalse(answer.contains("Arjun"))
    }

    func testTheFallbackLeadsWithTheBlocksTheFailedReplyCited() {
        let evidence = (1...5).map { index in
            RetrievalEvidence(
                citationID: "S\(index)", chunkID: UUID(), sourceTitle: "Block \(index)",
                sourceType: SourceConnectorKind.appleNotes.rawValue, sourcePath: "note-\(index)", sourceDate: nil,
                excerpt: "Excerpt \(index).", startOffset: 0, endOffset: 11, pageNumber: nil, score: 1, metadata: [:]
            )
        }
        func shown(_ text: String) -> [String] {
            ChatCitationCard.parse(from: text).map(\.citationID)
        }

        XCTAssertEqual(shown(StreamingChatResponder.directEvidenceFallback(evidence)), ["S1", "S2", "S3"])
        XCTAssertEqual(
            shown(StreamingChatResponder.directEvidenceFallback(evidence, leadingWith: ["S4"])), ["S4", "S1", "S2"]
        )
        XCTAssertEqual(
            shown(StreamingChatResponder.directEvidenceFallback(evidence, leadingWith: ["S5", "S2", "Q9"])),
            ["S2", "S5", "S1"],
            "Cited blocks in retrieval order; an ID no block has adds nothing."
        )
        let text = StreamingChatResponder.directEvidenceFallback(evidence, leadingWith: ["S4"])
        XCTAssertTrue(text.hasPrefix(StreamingChatResponder.evidenceFallbackOpening))
        XCTAssertFalse(text.contains("Excerpt"), "Sources to open, never their text.")
        XCTAssertFalse(text.contains("Block 3"), "Still at most three sources.")
    }

    func testAnInventedCitationIDIsCorrectedWithTheValidOnes() async throws {
        let fixture = try await makeFixture(answers: [
            "Harbor Plumbing quoted 480 dollars [Q3].",
            "Harbor Plumbing quoted 480 dollars [S1].",
        ])

        let answer = try await fixture.ask(question)

        XCTAssertEqual(fixture.traces.last?.terminal, "ready")
        XCTAssertTrue(answer.hasPrefix("Harbor Plumbing quoted 480 dollars [S1]."))
        let correction = try XCTUnwrap(fixture.provider.calls.last?.last?.content)
        XCTAssertTrue(correction.contains("cited [Q3], which is not the ID of any source block; the source blocks are [S1]"), correction)
        XCTAssertEqual(fixture.traces.last?.citationSupport?.first.unknownCitationIDs, 1)
    }

    func testAnUncitedAnswerIsRetriedOnceThenFallsBack() async throws {
        let fixture = try await makeFixture(answers: ["Harbor Plumbing quoted 480 dollars.", "It was 480 dollars.", "Never asked for."])

        let answer = try await fixture.ask(question)

        XCTAssertEqual(fixture.traces.last?.terminal, "citation-fallback")
        XCTAssertTrue(answer.hasPrefix(StreamingChatResponder.evidenceFallbackOpening))
        XCTAssertEqual(fixture.provider.chatCallCount, 2, "One corrective request, no more.")
        XCTAssertEqual(fixture.traces.last?.citationSupport?.retried, true)
        XCTAssertEqual(fixture.traces.last?.citationSupport?.finalSupported, false)
    }

    // MARK: Content-free replies

    func testAContentFreeReplyIsAskedOnceForTheAnswerItself() async throws {
        let fixture = try await makeFixture(answers: [
            "The plumber is mentioned in [S1].",
            "Dev from Harbor Plumbing quoted 480 dollars [S1].",
            "Never asked for.",
        ])
        let asked = "Who is the plumber?"

        let answer = try await fixture.ask(asked)

        let trace = try XCTUnwrap(fixture.traces.last)
        XCTAssertEqual(trace.terminal, "ready")
        XCTAssertTrue(answer.hasPrefix("Dev from Harbor Plumbing quoted 480 dollars [S1]."), answer)
        XCTAssertEqual(fixture.provider.chatCallCount, 2, "One corrective request.")
        let correction = try XCTUnwrap(fixture.provider.calls.last?.last?.content)
        XCTAssertTrue(correction.hasPrefix(asked), "The question, then the correction.")
        XCTAssertTrue(correction.hasSuffix(ContentFreeReplyCheck.correction), correction)
        XCTAssertFalse(correction.contains("mentioned in"), "The correction carries nothing of the reply.")
        let support = try XCTUnwrap(trace.citationSupport)
        XCTAssertTrue(support.retried)
        XCTAssertTrue(support.contentFree)
        XCTAssertFalse(support.retryContentFree)
        XCTAssertTrue(support.finalSupported)
    }

    func testAReplyContentFreeTwiceFallsBackLedByTheBlockItCited() async throws {
        let fixture = try await makeFixture(answers: [
            "Harbor Plumbing quoted, and they are booked [S2].",
            "Harbor Plumbing quoted and they are booked, according to [S2].",
            "Never asked for.",
        ])

        let answer = try await fixture.ask("What did Harbor Plumbing quote and when are they booked?")

        let trace = try XCTUnwrap(fixture.traces.last)
        XCTAssertEqual(trace.terminal, "citation-fallback")
        XCTAssertEqual(trace.evidence.count, 2, "Both blocks reach the model.")
        XCTAssertEqual(fixture.provider.chatCallCount, 2, "One corrective request, no more.")
        XCTAssertTrue(answer.hasPrefix(StreamingChatResponder.evidenceFallbackOpening))
        let shown = answer.split(separator: "\n").filter { $0.hasPrefix("- [S") }.map { String($0.prefix(6)) }
        XCTAssertEqual(shown.first, "- [S2]", answer)
        let support = try XCTUnwrap(trace.citationSupport)
        XCTAssertTrue(support.contentFree)
        XCTAssertTrue(support.retryContentFree)
    }

    func testAContentFreeRetryThatIsUnsupportedStillNeverReachesTheUser() async throws {
        let fixture = try await makeFixture(answers: [
            "The plumber is mentioned in [S1].",
            "The plumber is Arjun, who quoted 520 dollars [S1].",
            "Never asked for.",
        ])

        let answer = try await fixture.ask("Who is the plumber?")

        XCTAssertEqual(fixture.traces.last?.terminal, "citation-fallback")
        XCTAssertEqual(fixture.provider.chatCallCount, 2)
        XCTAssertFalse(answer.contains("Arjun"))
        XCTAssertFalse(answer.contains("520"))
        XCTAssertEqual(fixture.traces.last?.citationSupport?.finalSupported, false)
    }

    func testAShortYesOrNoReplyIsNotContentFree() async throws {
        for (asked, reply) in [
            ("Is Harbor Plumbing booked for Thursday at nine?", "Harbor Plumbing is booked for Thursday at nine [S2]."),
            ("Did Harbor Plumbing quote for the kitchen sink?", "Yes [S1]."),
            ("What did Harbor Plumbing quote for the bathroom sink?", "Harbor Plumbing did not quote for the bathroom sink [S1]."),
        ] {
            let fixture = try await makeFixture(answers: [reply, "Never asked for."])

            let answer = try await fixture.ask(asked)

            XCTAssertEqual(fixture.traces.last?.terminal, "ready", asked)
            XCTAssertFalse(fixture.traces.last?.evidence.isEmpty ?? true, "The reply was checked against blocks: \(asked)")
            XCTAssertEqual(fixture.provider.chatCallCount, 1, asked)
            XCTAssertTrue(answer.hasPrefix(reply), answer)
            XCTAssertEqual(fixture.traces.last?.citationSupport?.contentFree, false)
        }
    }

    func testTheUserNamedAsTheAnswerToAWhoQuestionIsNotContentFree() async throws {
        let reply = "You booked Harbor Plumbing for Thursday [S2]."
        let fixture = try await makeFixture(answers: [reply, "Never asked for."])

        let answer = try await fixture.ask("Who booked Harbor Plumbing for Thursday?")

        XCTAssertEqual(fixture.traces.last?.terminal, "ready")
        XCTAssertFalse(fixture.traces.last?.evidence.isEmpty ?? true, "The reply was checked against blocks.")
        XCTAssertEqual(fixture.provider.chatCallCount, 1, "No corrective request.")
        XCTAssertTrue(answer.hasPrefix(reply), answer)
        XCTAssertEqual(fixture.traces.last?.citationSupport?.contentFree, false)
    }

    func testASpeakerRestatementOfTheQuestionIsStillContentFree() async throws {
        let fixture = try await makeFixture(answers: [
            "The plumber you booked for Thursday is in [S2].",
            "You booked Harbor Plumbing for Thursday at nine [S2].",
            "Never asked for.",
        ])

        let answer = try await fixture.ask("Which plumber did I book for Thursday?")

        XCTAssertEqual(fixture.traces.last?.terminal, "ready")
        XCTAssertEqual(fixture.provider.chatCallCount, 2, "One corrective request.")
        XCTAssertTrue(answer.hasPrefix("You booked Harbor Plumbing for Thursday at nine [S2]."), answer)
        XCTAssertEqual(fixture.traces.last?.citationSupport?.contentFree, true)
        XCTAssertEqual(fixture.traces.last?.citationSupport?.retryContentFree, false)
    }

    func testEachChipUnderAFallbackShowsItsOwnPassage() async throws {
        for (id, first) in [("S1", "Plumber quote"), ("S2", "Plumber visit")] {
            let wrong = "Harbor Plumbing asked for 950 dollars [\(id)]."
            let fixture = try await makeFixture(answers: [wrong, wrong])

            let answer = try await fixture.ask(question)

            XCTAssertEqual(fixture.traces.last?.terminal, "citation-fallback")
            let evidence = fixture.traces.last?.evidence.map(\.item.documentTitle) ?? []
            XCTAssertEqual(evidence, ["Plumber quote", "Plumber visit"])
            let chips = await passages(under: answer, chunkIDs: fixture.grounding.chunkIDs, repository: fixture.repository)
            XCTAssertEqual(chips.count, 2, answer)
            XCTAssertEqual(chips.first?.title, first, "The source the reply cited leads.")
            for chip in chips {
                let own = chip.title == "Plumber quote" ? "480 dollars" : "Thursday at nine"
                XCTAssertTrue(chip.passage?.contains(own) == true, "\(chip.title): \(chip.passage ?? "nothing")")
            }
        }
    }

    func testEachChipUnderLabeledFactsShowsItsOwnPassage() async throws {
        let fixture = try await makeFixture(answers: ["The booking is for Friday [S2].", "The booking is for Friday [S2]."], notes: [
            ("Plumber quote", "Harbor Plumbing quote\nPrice: 480 dollars\nWork: kitchen sink"),
            ("Plumber visit", "Harbor Plumbing visit\nDay: Thursday\nHour: nine"),
        ])

        let answer = try await fixture.ask("List every labeled fact in my notes about Harbor Plumbing")

        XCTAssertEqual(fixture.traces.last?.terminal, "citation-fallback")
        XCTAssertTrue(answer.contains("**Price:** 480 dollars") && answer.contains("**Day:** Thursday"), answer)
        let chips = await passages(under: answer, chunkIDs: fixture.grounding.chunkIDs, repository: fixture.repository)
        XCTAssertEqual(chips.count, 2, answer)
        for chip in chips {
            let own = chip.title == "Plumber quote" ? "480 dollars" : "Thursday"
            XCTAssertTrue(chip.passage?.contains(own) == true, "\(chip.title): \(chip.passage ?? "nothing")")
        }
    }

    /// Earlier versions stored a fallback's chunks in retrieval order.
    func testAPassageOfAnotherRecordIsNeverShown() async throws {
        let fixture = try await makeFixture(answers: ["He quoted 480 dollars [S1], and comes Thursday at nine [S2]."])
        _ = try await fixture.ask(question)
        XCTAssertEqual(fixture.grounding.chunkIDs.count, 2)
        let chips = await passages(
            under: "Here is the matching local evidence:\n\n- [S2] Plumber visit: Harbor\n\n### Sources\n"
                + "- [S2] [appleNotes] Plumber visit\n- [S1] [appleNotes] Plumber quote\n",
            chunkIDs: fixture.grounding.chunkIDs, repository: fixture.repository
        )
        XCTAssertEqual(chips.map(\.title), ["Plumber visit", "Plumber quote"])
        XCTAssertEqual(chips.compactMap(\.passage), [])
    }

    /// `[S1, S2]` cites both blocks, so both are checked and both are listed.
    func testCombinedMarkersAreCheckedAndListed() async throws {
        let combined = try await makeFixture(answers: [
            "Harbor Plumbing quoted 480 dollars [S1]. They come on Thursday at nine [S1, S2].",
        ])
        let answer = try await combined.ask(question)
        XCTAssertEqual(combined.traces.last?.terminal, "ready")
        XCTAssertEqual(ChatCitationCard.parse(from: answer).map(\.citationID), ["S1", "S2"])

        // What the eval scorers read: the trace's citations, and the
        // markers in the prose.
        for written in ["[S1, S2]", "(S1, S2)", "[S1-S2]", "([S1], [S2])", "**[S1]** [S2]"] {
            let fixture = try await makeFixture(answers: ["Harbor Plumbing quoted 480 dollars and comes on Thursday at nine \(written)."])
            let answer = try await fixture.ask(question)
            let trace = try XCTUnwrap(fixture.traces.last)
            XCTAssertEqual(trace.terminal, "ready", written)
            XCTAssertEqual(trace.citations.map(\.citationID), ["S1", "S2"], written)
            XCTAssertEqual(CitationValidator.citationIDs(in: EvalText.prose(of: answer)), ["S1", "S2"], written)
        }

        let wrong = "Harbor Plumbing quoted 480 dollars [S1]. They come on 14 March 2041 [S1, S2]."
        let unsupported = try await makeFixture(answers: [wrong, wrong])
        _ = try await unsupported.ask(question)
        XCTAssertEqual(unsupported.traces.last?.terminal, "citation-fallback", "The second sentence is a cited claim too.")
    }

    func testCorrectionMaySayNotFound() async throws {
        let fixture = try await makeFixture(answers: ["Harbor Plumbing quoted 520 dollars [S1].", "NOT_IN_SOURCES"])

        let answer = try await fixture.ask(question)

        XCTAssertEqual(fixture.traces.last?.terminal, "local-not-found")
        XCTAssertTrue(answer.hasPrefix(NotFoundSentinel.replyOpening))
    }

    func testStaleCitationMarkersInHistoryNeverReachTheModel() async throws {
        let fixture = try await makeFixture(answers: ["Harbor Plumbing quoted 480 dollars for the kitchen sink [S1]."])
        let earlier = "The visit is on Thursday at nine [S3].\n\n### Sources\n- [S3] [appleNotes] Plumber visit\n\n"
        let history = [
            ChatMessage(role: .user, text: "When is the Harbor Plumbing visit?"),
            ChatMessage(role: .assistant, text: earlier),
        ]

        _ = try await fixture.ask("And what did they quote for it?", history: history)

        let sent = fixture.provider.lastMessages.dropFirst().filter { $0.role == .assistant }
        XCTAssertEqual(sent.map(\.content), ["The visit is on Thursday at nine."], "Neither the markers nor the list of sources.")
        XCTAssertFalse(fixture.provider.lastMessages.dropFirst().contains { $0.content.contains("[S3]") })
    }

    // MARK: No-evidence reply (handoff 9.2)

    func testScopedQuestionWithNoEvidenceNamesItsSourceWithoutTheModelAndIsNeverCached() async throws {
        let fixture = try await makeFixture(answers: ["Never asked for."])
        let cache = SupportRecordingCache()
        let cached = ResponseCachingResponder(
            upstream: fixture.responder,
            cache: cache,
            sourceRevisionProvider: fixture.repository,
            selectedModel: { "qwen3:8b" }
        )
        let scoped = "Search my notes for the gutter cleaning invoice from Brightside"

        var answer = ""
        for try await token in cached.stream(ChatRequest(question: scoped)) { answer.append(token) }

        XCTAssertEqual(fixture.traces.last?.plan, .evidenceSearch(scope: [.appleNotes]))
        XCTAssertEqual(fixture.traces.last?.terminal, "local-no-evidence")
        XCTAssertTrue(answer.hasPrefix("I couldn't find matching material in Apple Notes."), answer)
        XCTAssertEqual(fixture.provider.chatCallCount, 0)
        let stored = await cache.stored
        XCTAssertEqual(stored, [])
    }

    func testPersonalLookupWithNoEvidenceIsAnsweredWithoutTheModel() async throws {
        let fixture = try await makeFixture(answers: ["Never asked for."])

        let answer = try await fixture.ask("What did my landlord say about the gutter cleaning invoice?")

        XCTAssertEqual(fixture.traces.last?.terminal, "local-no-evidence")
        XCTAssertTrue(
            [StreamingChatResponder.personalQuestionNotFoundMessage, StreamingChatResponder.personalQuestionWhileIndexingMessage]
                .contains(answer),
            answer
        )
        XCTAssertEqual(fixture.provider.chatCallCount, 0)
        XCTAssertFalse(ResponseCachePolicy.mayStore(answer))
    }

    func testPublicQuestionStillReachesTheModel() async throws {
        let fixture = try await makeFixture(answers: ["Paris is the capital of France."])

        let answer = try await fixture.ask("What is the capital of France?")

        XCTAssertEqual(answer, "Paris is the capital of France.")
        XCTAssertEqual(fixture.provider.chatCallCount, 1)
    }

    func testEveryScopedReplyFormIsRefusedByTheCache() {
        for scope: Set<SourceConnectorKind> in [[.appleNotes], [.appleMail, .calendar], [.appleNotes, .appleMail, .calendar, .reminders]] {
            for incomplete in [false, true] {
                let reply = StreamingChatResponder.noEvidenceMessage(scope: scope, semanticIncomplete: incomplete)
                XCTAssertFalse(ResponseCachePolicy.mayStore(reply), reply)
            }
        }
        XCTAssertEqual(
            StreamingChatResponder.noEvidenceMessage(scope: [.appleNotes, .appleMail, .calendar, .reminders], semanticIncomplete: false),
            StreamingChatResponder.scopedNoEvidenceMessage
        )
        XCTAssertEqual(
            StreamingChatResponder.noEvidenceMessage(scope: [.appleMail, .calendar], semanticIncomplete: false),
            "I couldn't find matching material in Apple Calendar or Apple Mail."
        )
    }

    private func makeFixture(
        answers: [String], notes: [(title: String, text: String)] = SupportFixture.plumberNotes
    ) async throws -> SupportFixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("macbrain-citation-support-" + UUID().uuidString, isDirectory: true)
        self.directory = directory
        return try await SupportFixture(directory: directory, answers: answers, notes: notes)
    }
}

/// The passage behind each chip under `answer`, with the chip's title.
@MainActor
private func passages(
    under answer: String, chunkIDs: [UUID], repository: LocalSourceRepository
) async -> [(title: String, passage: String?)] {
    let message = ChatMessage(role: .assistant, text: answer).groundedAsAnswer(citedChunkIDs: chunkIDs)
    let support = AnswerSupportStore(sources: repository)
    var found = [(title: String, passage: String?)]()
    for source in AnswerPresentation(text: message.text, chunkIDs: message.groundingChunkIDs).sources {
        found.append((source.title, await support.excerpt(for: source)))
    }
    return found
}

private struct SupportFixture {
    let repository: LocalSourceRepository
    let provider: SupportProbeProvider
    let responder: StreamingChatResponder
    let traces = EvalTraceBox()
    let grounding = AnswerGroundingRecorder()

    static let plumberNotes = [
        (title: "Plumber quote", text: "Dev from Harbor Plumbing quoted 480 dollars to repair the kitchen sink."),
        (title: "Plumber visit", text: "Harbor Plumbing is booked for Thursday at nine in the morning."),
    ]

    init(directory: URL, answers: [String], notes contents: [(title: String, text: String)]) async throws {
        let database = try MacBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("local-sources.json"),
            database: database
        )
        try await repository.bootstrap()
        let notes = ConnectorRecord(
            kind: .appleNotes,
            displayName: "Home",
            configuration: .init(initialSyncCompleted: true),
            status: .ready,
            lastSuccessfulSync: .now
        )
        _ = try await repository.commitSourceGeneration(
            record: notes, documents: contents.map { Self.document(notes, $0.title, $0.text) }
        )
        let provider = SupportProbeProvider(answers: answers)
        let traces = traces
        self.repository = repository
        self.provider = provider
        responder = StreamingChatResponder(
            provider: provider,
            repository: repository,
            selectedModel: { "qwen3:8b" },
            fallback: LocalMockChatResponder(),
            retrievalTrace: { traces.record($0) }
        )
    }

    func ask(_ question: String, history: [ChatMessage] = []) async throws -> String {
        var answer = ""
        for try await token in responder.stream(ChatRequest(
            question: question,
            conversation: history,
            grounding: grounding
        )) {
            answer.append(token)
        }
        return answer
    }

    private static func document(_ record: ConnectorRecord, _ title: String, _ text: String) -> ConnectorDocument {
        ConnectorDocument(
            connectorID: record.id,
            externalID: title.lowercased().replacingOccurrences(of: " ", with: "-"),
            title: title,
            text: text,
            sourceLabel: record.displayName
        )
    }
}

private final class SupportProbeProvider: InferenceProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String]
    private var chatCalls = [[InferenceChatMessage]]()

    init(answers: [String]) {
        self.answers = answers
    }

    var calls: [[InferenceChatMessage]] { lock.withLock { chatCalls } }
    var lastMessages: [InferenceChatMessage] { lock.withLock { chatCalls.last ?? [] } }
    var chatCallCount: Int { lock.withLock { chatCalls.count } }

    func status() async -> InferenceProviderStatus {
        .ready(models: [.init(name: "qwen3:8b", size: nil, parameterSize: "8B", quantization: "Q4_K_M")])
    }

    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        let answer = lock.withLock {
            chatCalls.append(messages)
            return answers.isEmpty ? "" : answers.removeFirst()
        }
        return AsyncThrowingStream { continuation in
            continuation.yield(answer)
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

private actor SupportRecordingCache: ResponseCaching {
    private var responses = [ResponseCacheKey: CachedResponse]()
    private(set) var stored = [String]()

    func response(for key: ResponseCacheKey) async -> CachedResponse? { responses[key] }

    func store(_ response: CachedResponse, for key: ResponseCacheKey) async {
        responses[key] = response
        stored.append(response.text)
    }
}

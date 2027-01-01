import Foundation
import Testing
@testable import MacBrain

/// Which records a question gets under each intent label, the identifiers a
/// question types, and what a question gets when the evidence it was given
/// does not answer it. Synthetic content only.
struct EvidenceRelevanceTests {
    typealias Note = HybridRetrievalFixture.Note

    // MARK: A question about the user's own things loses no record

    /// `question` with `notes`, labelled personal; the titles sent, in order.
    private func sent(_ question: String, _ notes: [Note]) async throws -> [String] {
        let fixture = try await HybridRetrievalFixture(
            notes: notes,
            queryVectors: [question: TopicEmbedder.axis0],
            intentClassifier: StubIntentClassifier { _ in .personal }
        )
        defer { fixture.removeTemporaryFiles() }
        try await fixture.ask(question)
        let titles = fixture.traces.last?.evidence.map(\.item.documentTitle) ?? []
        for note in notes where titles.contains(note.title) {
            #expect(fixture.lastPromptText.contains(note.text.prefix(30)), "\(note.title) is in the trace and not in the prompt")
        }
        return titles
    }

    private static func mail(_ title: String, _ text: String, _ cosine: Float? = nil) -> Note {
        Note(.appleMail, title, text, vector: cosine.map(TopicEmbedder.atCosine), metadata: ["sender": "Service <noreply@service.example>"])
    }

    private static func note(_ kind: SourceConnectorKind, _ title: String, _ text: String, _ cosine: Float) -> Note {
        Note(kind, title, text, vector: TopicEmbedder.atCosine(cosine))
    }

    private static let unrelated = [
        note(.messages, "Coin Bank", "Payment of 40 received.", 0.62),
        note(.appleNotes, "Gym log", "Rowing, three sets.", 0.61),
    ]

    /// One record holds the question's words, in its title or as the holder
    /// of the code, and is closest in meaning; another says the answer in
    /// other words.
    @Test("The record that answers is sent beside one that holds the question's words", arguments: [
        (
            "When is my car service?",
            note(.appleNotes, "Car service questions", "Ask about the brake noise and the wipers.", 0.82),
            note(.calendar, "MOT at Hill Garage", "Tuesday 9 February 2027 at 08:15.", 0.63)
        ),
        (
            "When is the birthday party for Mum?",
            note(.appleNotes, "Birthday party for Mum", "Balloons, cake, playlist.", 0.85),
            note(.calendar, "Dinner at Olive for her 60th", "Sunday 14 February 2027 at 19:00.", 0.63)
        ),
        (
            "When is my dentist appointment?",
            note(.appleNotes, "Dentist appointment questions", "Ask about the night guard and the X-ray.", 0.84),
            note(.calendar, "Teeth cleaning with Dr Osei", "Monday 18 January 2027 at 09:30.", 0.63)
        ),
        (
            "What time is my cab for the flight on booking QX7R2T?",
            mail("Itinerary", "Flight to Lisbon, booking QX7R2T, departs at 09:10. Need a ride? Book a cab at any time with our partner.", 0.80),
            note(.calendar, "Cab to the airport", "Pickup at 05:30 on 15 January 2027.", 0.74)
        ),
        (
            "Which hotel did I book for the trip with ticket ABC1234?",
            mail("Your ticket", "Ticket ABC1234, train to Porto. Book a hotel for your trip and save 10 percent.", 0.80),
            mail("Stay confirmed", "Harbor Inn Porto, two nights from 3 March 2027.", 0.70)
        ),
        (
            "Has order 4829135 been refunded?",
            mail("Return received", "Order 4829135 is back in our depot and will be refunded within ten days.", 0.80),
            note(.messages, "Hill Bank", "A refund of 40.00 from Shop was credited to your account on 28 December 2026.", 0.70)
        ),
        (
            "What is my salary?",
            mail("Career Weekly", "Five salary negotiation tips.", 0.72),
            note(.appleNotes, "Offer letter", "Annual compensation is 48,000, paid monthly.", 0.70)
        ),
        (
            "What time does the flight on booking QX7R2T leave?",
            mail("Itinerary", "Flight to Lisbon, booking QX7R2T, will leave at 09:10.", 0.80),
            note(.messages, "Aero", "Schedule change: your flight now leaves at 11:40.", 0.70)
        ),
        (
            "When does my flight to Lisbon leave and who is my dentist?",
            note(.calendar, "Flight to Lisbon", "Leaves at nine.", 0.80),
            note(.contacts, "Dr Osei", "Dentist, Harbor Street.", 0.64)
        ),
        (
            "What did Karan say about ticket AUR-042?",
            note(.appleNotes, "Board", "AUR-042: login fails on slow networks.", 0.74),
            note(.messages, "Karan", "Karan: the login bug can wait until Monday.", 0.70)
        ),
    ])
    func recordThatAnswersIsSent(question: String, words: Note, right: Note) async throws {
        let titles = try await sent(question, [words, right] + Self.unrelated)
        #expect(Set(titles) == Set([words.title, right.title] + Self.unrelated.map(\.title)), "relevance orders records, it leaves none out")
        #expect(titles.count == 4)
    }

    @Test("The record a personal question names is read first, before the others found")
    func namedRecordIsFirst() async throws {
        let titles = try await sent("What are my garden todos?", [
            Self.note(.messages, "Coin Bank", "Payment of 40 received.", 0.67),
            Self.note(.appleNotes, "Garden todos", "Prune the roses and order compost.", 0.80),
            Self.note(.appleNotes, "Gym log", "Squats and rowing, three sets.", 0.66),
        ])
        #expect(titles.first == "Garden todos")
        #expect(titles.count == 3)
    }

    /// End to end: over the whole-record limit, a long list arrives as its
    /// two strongest chunks, of which only the first holds the heading.
    @Test("A long list keeps the chunk after the one that holds its heading")
    func longListIsNotCutAtItsHeading() async throws {
        let items = (1...60).map { "Item \($0): \(String(repeating: "water the bed near wall \($0) slowly, ", count: 4))." }
        let titles = try await sent("What are my garden todos?", [
            Self.note(.appleNotes, "plan", "Garden todos\n" + items.joined(separator: "\n"), 0.8),
            Self.note(.messages, "Riya", "Lunch on Thursday?", 0.74),
            Self.note(.messages, "Coin Bank", "Payment of 40 received.", 0.70),
        ])
        #expect(titles.filter { $0 == "plan" }.count == 2)
        #expect(titles.count == 4)
    }

    @Test("What a question and its follow-up found is all sent")
    func evidenceOfAFollowUpStays() async throws {
        let fixture = try await HybridRetrievalFixture(notes: [
            .init(.appleNotes, "Plumber quote kitchen sink", "The plumber quote for the kitchen sink is 300. MARK-KITCHEN"),
            .init(.appleNotes, "Visit list", "Plumber visit: bathroom tap on Monday. MARK-BATH"),
        ])
        defer { fixture.removeTemporaryFiles() }
        var history = [ChatMessage]()
        try await fixture.ask("What is my plumber quote for the kitchen sink?", history: &history)
        #expect(fixture.lastPromptText.contains("MARK-KITCHEN") && fixture.lastPromptText.contains("MARK-BATH"))
        var shifted = history
        try await fixture.ask("What about the bathroom?", history: &shifted)
        #expect(fixture.lastPromptText.contains("MARK-BATH"))
        try await fixture.ask("When is that due?", history: &history)
        #expect(fixture.traces.last?.gate?.followUp == true)
        #expect(fixture.lastPromptText.contains("MARK-BATH"))
    }

    // MARK: The order of an identifier's records

    @Test("The best record of each identifier asked about comes first, and none is left out", arguments: [
        ("What did I pay for the flight on booking QX7R2T?", ["Seat"]),
        ("Did my order 4829135 come before my order 5930246?", ["First parcel", "Second parcel"]),
    ])
    func identifiedRecordComesFirst(question: String, first: [String]) async throws {
        let mails = [
            Self.mail("Offers", "Pay less for a flight booking. Which order came before?", 0.80),
            Self.mail("Fares", "Flight and booking fares, what to pay before an order.", 0.82),
            Self.mail("Seat", "Booking QX7R2T: seat 14C.", 0.60),
            Self.mail("Second parcel", "Order 5930246 left the depot.", 0.60),
            Self.mail("First parcel", "Order 4829135 left the depot.", 0.58),
        ]
        let titles = try await sent(question, mails)
        #expect(Array(titles.prefix(first.count)) == first)
        #expect(Set(titles) == Set(mails.map(\.title)))
    }

    @Test("A record of the code that search ranked too low takes one place, the last")
    func identifiedRecordTakesTheLastPlace() async throws {
        let question = "What did I pay for the flight on booking QX7R2T?"
        let others = (1...6).map { Self.mail("Flight \($0)", "Pay for flight booking \($0) early.", 0.90 - Float($0) / 100) }
        let before = try await sent(question, others)
        #expect(before.count == 6)
        let titles = try await sent(question, others + [Self.mail("Itinerary", "QX7R2T, 240 euro.", 0.50)])
        #expect(titles == ["Itinerary"] + before.dropLast())
    }

    @Test("A code means a record when it is what the question asks about, not when it only qualifies it")
    func identifiersThatMeanARecord() throws {
        func means(_ question: String, _ text: String) throws -> Bool {
            let identifiers = try #require(DistinctiveIdentifiers(in: question))
            return identifiers.values.contains { identifiers.means($0, by: [text]) }
        }
        #expect(try means("What time is my cab for the flight on booking QX7R2T?", "QX7R2T, seat 14C."))
        #expect(try means("When does QX7R2T leave?", "PNR: QX7R2T"))
        #expect(try !means("How much did my COVID-19 test in Lisbon cost?", "COVID-19 test rules for Lisbon."))
        #expect(try !means("Is the RTX4070TI good for gaming?", "Your order: RTX4070TI graphics card."))
    }

    @Test("Many mails about one booking leave a place for the record that answers")
    func identifierHoldersDoNotTakeEveryPlace() async throws {
        let mails = ["Itinerary", "Check-in open", "Seat chosen", "Meal added", "Gate change", "Bag added", "Boarding pass", "Trip survey"].map {
            Self.mail($0, "\($0) for booking QX7R2T, flight to Lisbon. Book a cab at any time.", 0.70)
        }
        let titles = try await sent(
            "What time is my cab for the flight on booking QX7R2T?",
            mails + [Self.note(.calendar, "Cab to the airport", "Pickup time 05:30.", 0.80)]
        )
        #expect(titles.contains("Cab to the airport"))
    }

    @Test("A general form about a booking reads the other records when it is the user's question, and only the booking's without a label")
    func generalFormAboutABooking() async throws {
        let question = "What is the cab time for the flight on booking QX7R2T?"
        #expect(QuestionForm(question).isPublic)
        for (label, reads) in [(QuestionIntent.personal, true), (nil, false)] {
            let fixture = try await HybridRetrievalFixture(
                notes: [
                    Self.mail("Itinerary", "Flight to Lisbon, booking QX7R2T, departs at 09:10. MARK-HOLDER", 0.80),
                    Self.note(.calendar, "Airport ride", "Pickup at 05:30. MARK-RIGHT", 0.74),
                ],
                queryVectors: [question: TopicEmbedder.axis0],
                intentClassifier: StubIntentClassifier { _ in label }
            )
            defer { fixture.removeTemporaryFiles() }
            try await fixture.ask(question)
            #expect(fixture.lastPromptText.contains("MARK-HOLDER"))
            #expect(fixture.lastPromptText.contains("MARK-RIGHT") == reads, "\(String(describing: label))")
        }
    }

    /// "should", "can" and "could" do not make a question one about the
    /// world. The labels here and below are the ones the real intent check
    /// gave (qwen3:8b).
    @Test("A question worded with should or can keeps the record that answers it, however far it is", .serialized, arguments: [
        ("What time should I be at the clinic?", note(.calendar, "Blood test with Dr Osei", "Thursday 14 January 2027 at 07:45, Hill Health Centre.", 0.64)),
        ("Where can I park at work?", note(.appleMail, "Garage access", "Your bay is B14 on level 2 of the Harbor building.", 0.62)),
        ("When should the rent be paid?", note(.appleNotes, "Flat contract", "Monthly transfer to Mr Vega on the 5th, 900 euro.", 0.65)),
        ("What should I wear on Saturday evening?", note(.messages, "Lena", "Lena: the wedding reception is black tie, starts at 18:00.", 0.60)),
        ("Where should I send the signed contract?", note(.messages, "Omar Pike", "Omar: post the papers to 12 Mill Lane, second floor, by Monday.", 0.68)),
    ])
    func modalQuestionKeepsItsRecord(question: String, right: Note) async throws {
        let titles = try await sent(question, [right] + Self.unrelated)
        #expect(titles.contains(right.title))
    }

    /// Without "my": only the label says whose service it is.
    @Test("Any other question labelled personal keeps a record that shares no word with it", arguments: ["When is the car service?", "car service date"])
    func questionKeepsItsDistantRecord(question: String) async throws {
        let titles = try await sent(question, [Self.note(.calendar, "MOT at Hill Garage", "Tuesday 9 February 2027 at 08:15.", 0.63)])
        #expect(titles == ["MOT at Hill Garage"])
    }

    @Test("A question worded about the user keeps its distant record")
    func personalWordingIsNotHeldToTheFloor() async throws {
        let question = "Where do I keep my knee exercises?"
        let fixture = try await HybridRetrievalFixture(
            notes: [.init(.appleNotes, "Physio", "Stretch sheet is in the blue folder. MARK-PHYSIO", vector: TopicEmbedder.atCosine(0.66))],
            queryVectors: [question: TopicEmbedder.axis0],
            intentClassifier: StubIntentClassifier { _ in .personal }
        )
        defer { fixture.removeTemporaryFiles() }
        try await fixture.ask(question)
        #expect(fixture.lastPromptText.contains("MARK-PHYSIO"))
    }

    // MARK: A general label

    /// Each record holds the public name and some or all of what is asked,
    /// in its title too for some mails, and is as close in meaning as can
    /// be. None of that tells a record about the question from one that
    /// only mentions its subject: read, it gives a wrong fact with a source
    /// ("the warranty lasts one hour [S1]").
    @Test("A general question about a public thing reads no record that only mentions it", .serialized, arguments: [
        ("How many episodes does Severance have?", Note(.appleNotes, "Watch list", "Severance: two episodes left. Then the Harbor series.")),
        ("How many pages does Sapiens have?", Note(.appleNotes, "Reading log", "Sapiens: 120 pages left, finish by Sunday.")),
        ("How long does the Kindle battery last?", Note(.messages, "Riya Shah", "Riya: the battery of your Kindle was flat, it did not last long.")),
        ("How much does a Tesla cost to charge?", Note(.messages, "Karan", "Karan: the Tesla is at the garage, they charge a lot and the cost is not clear.")),
        ("How many seasons does Succession have?", Note(.messages, "Ben Pike", "Ben: we have finished two seasons of Succession this week.")),
        ("How much does Spotify Premium cost per month?", mail("Your Spotify Premium receipt", "Spotify Premium, cost this month: 5.99.")),
        ("What is the latest version of Firefox?", mail("Firefox 131 is available", "The latest version of Firefox for your test group is ready.")),
        ("What time does the Louvre close on Fridays?", Note(.messages, "Lena", "Lena: the Louvre on Fridays? Any time before they close.")),
        ("Who directed the film Parasite?", Note(.messages, "Ben Pike", "Ben: the film on Friday is Parasite, directed by you know who.")),
        ("How tall is Serena Williams?", Note(.messages, "Omar", "Omar: Serena Williams looked so tall in your photo.")),
        ("Does the Pixel 9 have a headphone jack?", mail("Order shipped", "Your order: Pixel 9 and a headphone jack adapter.")),
        ("Is Venice expensive in October?", Note(.messages, "Mia", "Mia: Venice in October was expensive for the four of us.")),
        ("How many calories does a Big Mac have?", Note(.appleNotes, "Food log", "Big Mac, 1200 calories with the shake.")),
        ("When did Taylor Swift release Folklore?", Note(.messages, "Riya Shah", "Riya: Taylor Swift did release Folklore on vinyl, yours arrives Monday.")),
        ("Which countries does the Eurostar serve?", mail("Trip to Lille", "Eurostar will serve breakfast. Two countries, one ticket.")),
        ("How long does a Tesla Model Y battery warranty last?", mail("Tesla Model Y battery warranty", "Your appointment is in 3 days. The warranty check will last one hour.")),
        ("When does the new season of Bridgerton start?", mail("Bridgerton: the new season", "Your plan starts again on 3 March. Watch the new season of Bridgerton.")),
        ("Does Ikea deliver sofas on Sundays?", mail("Ikea: your sofa delivery", "We do not deliver sofas on Sundays in January.")),
        ("Which Xcode version supports Swift 6?", mail("Xcode build 16 supports Swift 6 version checks", "Build passed.")),
        ("Does Notion work offline?", Note(.appleNotes, "Tools", "Notion: work pages moved, check the offline copy.")),
    ])
    func publicSubjectReadsNoRecord(question: String, note: Note) async throws {
        let fixture = try await HybridRetrievalFixture(
            notes: [Note(note.kind, note.title, note.text + " MARK-REC", metadata: note.metadata)] + Self.unrelated,
            answers: ["A general answer. [S1]"],
            queryVectors: [question: TopicEmbedder.vector(for: note.title + " " + note.text)],
            intentClassifier: StubIntentClassifier { _ in .general }
        )
        defer { fixture.removeTemporaryFiles() }
        let grounding = AnswerGroundingRecorder()
        var history = [ChatMessage]()
        try await fixture.ask(question, history: &history, grounding: grounding)
        #expect(!fixture.lastPromptText.contains("MARK-REC"))
        #expect(fixture.traces.last?.evidence.isEmpty == true)
        #expect(grounding.chunkIDs.isEmpty)
    }

    @Test("The newest of a numbered series of mails does not answer a general question for the newest version")
    func numberedSeriesReadsNoRecord() async throws {
        let question = "What is the newest stable version of Node?"
        let fixture = try await HybridRetrievalFixture(
            notes: (18...21).map { Self.mail("Node \($0) stable build ready", "A stable version of Node for your test group, build \($0).") },
            queryVectors: [question: TopicEmbedder.vector(for: "Node stable version build")],
            intentClassifier: StubIntentClassifier { _ in .general }
        )
        defer { fixture.removeTemporaryFiles() }
        try await fixture.ask(question)
        #expect(fixture.traces.last?.evidence.isEmpty == true)
        #expect(!fixture.lastPromptText.contains("test group"))
    }

    // MARK: Plain answers

    static let marigold = Note(.appleNotes, "Marigold backup plan", "Backup plan for Marigold: restore the last snapshot. MARK-GOLD")

    @Test("A general question gets a plain answer without citations when its evidence does not answer it")
    func unansweredGeneralQuestionGetsAPlainAnswer() async throws {
        for question in ["What's the backup plan for Marigold?"] {
            let fixture = try await HybridRetrievalFixture(
                notes: [Self.marigold],
                answers: [NotFoundSentinel.token, "A plain answer."],
                queryVectors: [question: TopicEmbedder.vector(for: Self.marigold.title + " " + Self.marigold.text)],
                intentClassifier: StubIntentClassifier { _ in .general }
            )
            defer { fixture.removeTemporaryFiles() }
            var history = [ChatMessage]()
            let grounding = AnswerGroundingRecorder()
            let answer = try await fixture.ask(question, history: &history, grounding: grounding)
            #expect(answer == "A plain answer.", "\(question)")
            #expect(fixture.provider.chatCallCount == 2, "the record was read first")
            #expect(!fixture.lastPromptText.contains("MARK-GOLD"), "the plain answer never sees the record")
            #expect(grounding.chunkIDs.isEmpty)
            #expect(fixture.traces.last?.terminal == "ready")
            #expect(fixture.traces.last?.evidence.isEmpty == true)
        }
    }

    /// A question worded about the user has no general answer, only a guess:
    /// whatever its label, and whether it asks, asks for advice or asks for
    /// a summary. Nor has any other question labelled personal.
    @Test("A question worded about the user is never answered without its records")
    func questionAboutTheUserIsNeverGuessed() async throws {
        let deposit = Note(.messages, "Landlord", "Landlord: the deposit is discussed next week. MARK-RECORD")
        let pills = Note(.appleNotes, "Blood pressure pills", "Blood pressure pills: refill at the pharmacy. MARK-RECORD")
        let passport = Note(.appleNotes, "Passport number", "Passport number: still to be copied here. MARK-RECORD")
        let interview = Note(.reminders, "Passport interview", "Bring the interview papers. MARK-RECORD")
        for (question, label, note) in [
            ("Summarize what my landlord said about the deposit", QuestionIntent.personal, deposit),
            ("Summarize what the landlord said about the deposit", .personal, deposit),
            ("When should I take my blood pressure pills?", .personal, pills),
            ("Should a backup plan for Marigold restore the snapshot?", .personal, Self.marigold),
            ("What is my passport number?", .general, passport),
            ("When is my passport interview?", .general, interview),
        ] {
            let fixture = try await HybridRetrievalFixture(
                notes: [note],
                answers: [NotFoundSentinel.token, "A guess."],
                queryVectors: [question: TopicEmbedder.vector(for: note.title + " " + note.text)],
                intentClassifier: StubIntentClassifier { _ in label }
            )
            defer { fixture.removeTemporaryFiles() }
            let answer = try await fixture.ask(question)
            #expect(fixture.traces.last?.terminal == "local-not-found", "\(question)")
            #expect(!answer.contains("A guess."), "\(question)")
            #expect(fixture.provider.chatCallCount == 1, "\(question)")
        }
    }

    @Test("A summary of what the user's records say is a lookup; a summary of public matter is not")
    func summariesOfOwnRecords() {
        for text in [
            "Summarize what my landlord said about the deposit", "Summarise the lease", "Give me a recap of my emails",
            "Summarize what Karan said about the venue", "Can you summarize yesterday's meeting?",
        ] {
            #expect(QuestionForm(text).summarizesOwnRecords, "\(text)")
        }
        for text in ["Summarize the French Revolution", "Give me a summary of photosynthesis", "Draft a reply to my landlord"] {
            #expect(!QuestionForm(text).summarizesOwnRecords, "\(text)")
        }
    }

    @Test("A personal lookup whose evidence does not answer it keeps the not-found reply")
    func personalLookupStaysNotFound() async throws {
        let fixture = try await HybridRetrievalFixture(
            notes: [Self.marigold],
            answers: [NotFoundSentinel.token, "A guess."],
            intentClassifier: StubIntentClassifier { _ in .personal }
        )
        defer { fixture.removeTemporaryFiles() }
        let answer = try await fixture.ask("When did we write the Marigold backup plan?")
        #expect(fixture.traces.last?.terminal == "local-not-found")
        #expect(!answer.contains("A guess."))
        #expect(fixture.provider.chatCallCount == 1)
    }

    // MARK: Identifiers

    @Test("Codes and long numbers are identifiers; words, round amounts and short numbers are not")
    func identifiersInQuestions() {
        func values(_ text: String) -> [String] { DistinctiveIdentifiers(in: text)?.values ?? [] }
        #expect(values("What is AUR-042?") == ["AUR-042"])
        #expect(values("Which flight is QX7R2T?") == ["QX7R2T"])
        #expect(values("Who sent order 4829135?") == ["4829135"])
        for text in [
            "Is 500000 a good salary?", "How much is 1200000 in words?", "What happened in 2008?",
            "What does HTTP 404 mean?",
            "Is NATIONAL a brand?", "What is 3,600,000 divided by 7?", "What is 3.1415926?", "the iphone15pro price",
        ] {
            #expect(values(text).isEmpty, "\(text): \(values(text))")
        }
    }

    @Test("A bare number is held only as a whole word")
    func identifiersMatchWholeWords() throws {
        let identifiers = try #require(DistinctiveIdentifiers(in: "What is 482913?"))
        #expect(identifiers.isHeld(by: ["Ticket 482913."]))
        #expect(!identifiers.isHeld(by: ["Ticket 14829130."]))
    }

    /// Standards, products, colours and plain numbers have the shape of a
    /// booking code.
    @Test("A public code or a plain number ties no record to a general question", arguments: [
        ("What is SHA256?", Note(.folder, "release.sh", "shasum -a 256 checks the SHA256 of the build. MARK-REC")),
        ("What is ISO27001?", Note(.appleMail, "Vendor onboarding", "Our ISO27001 certificate is attached. MARK-REC")),
        ("What did ES2022 add to JavaScript?", Note(.folder, "tsconfig.json", "target ES2022, module ES2022, JavaScript output. MARK-REC")),
        ("Is the RTX4090 good for gaming?", Note(.appleMail, "Order shipped", "Your order: RTX4090 graphics card for gaming. MARK-REC")),
        ("What color is #FF5733?", Note(.folder, "theme.css", "accent color #FF5733; MARK-REC")),
        ("Is 123456 a bad password?", Note(.folder, "seed.sql", "insert into users values (123456); MARK-REC")),
        ("How many days is 604800 seconds?", Note(.folder, "cache.yml", "max-age 604800 seconds. MARK-REC")),
        ("In what order ES2022 features arrived?", Note(.folder, "tsconfig.json", "target ES2022. MARK-REC")),
        // A letter after a digit, as in a booking code.
        ("Is the RTX4070TI good for gaming?", Note(.appleMail, "Order shipped", "Your order: RTX4070TI graphics card, arriving Monday. MARK-REC")),
        ("Is the WH1000XM5 good for flights?", Note(.appleMail, "On its way", "Your order WH1000XM5 headphones has left the depot. MARK-REC")),
        ("What is the WH1000XM5?", Note(.appleMail, "Thank you", "Order confirmation: WH1000XM5, arriving Monday. MARK-REC")),
        ("Is the WH1000XM5 good for flights?", Note(.appleMail, "Reserved", "Your booking WH1000XM5 is held in store until Friday. Ref: WH1000XM5. MARK-REC")),
        ("Should I order RTX4070TI now?", Note(.folder, "parts.txt", "RTX4070TI, 750 W supply. MARK-REC")),
    ])
    func publicCodesAdmitNoRecord(question: String, note: Note) async throws {
        for label in [QuestionIntent.general, nil] {
            // Without a label the wording alone decides, which reads only a
            // general-knowledge form as public.
            if label == nil, !QuestionForm(question).isPublic { continue }
            let fixture = try await HybridRetrievalFixture(
                notes: [note],
                answers: ["A general answer. [S1]"],
                queryVectors: [question: TopicEmbedder.vector(for: note.title + " " + note.text)],
                intentClassifier: StubIntentClassifier { _ in label }
            )
            defer { fixture.removeTemporaryFiles() }
            let grounding = AnswerGroundingRecorder()
            var history = [ChatMessage]()
            try await fixture.ask(question, history: &history, grounding: grounding)
            #expect(!fixture.lastPromptText.contains("MARK-REC"), "\(question) \(String(describing: label))")
            #expect(grounding.chunkIDs.isEmpty)
        }
    }

    @Test("Booking and order codes find their record under a general label", arguments: [
        ("What is booking 48213977 for?", Note(.appleMail, "Stay confirmed", "Harbor Inn, Booking ID 48213977. MARK-REC")),
        ("Where is order number 4829135?", Note(.appleMail, "Dispatch note", "Parcel 4829135 left the depot. MARK-REC")),
        ("QX7R2T", Note(.appleMail, "Itinerary", "Booking Ref (PNR): QX7R2T, leaves at nine. MARK-REC")),
        ("Is ticket ABC1234 refundable?", Note(.appleMail, "Concert", "ABC1234, row F. MARK-REC")),
        ("What is QX7R2T?", Note(.appleMail, "Itinerary", "Your reservation QX7R2T is confirmed. MARK-REC")),
        ("Is QX7R2T refundable?", Note(.appleMail, "Itinerary", "Order number: QX7R2T. MARK-REC")),
        ("Which flight is QX7R2T?", Note(.appleMail, "Flight to Lisbon", "Your booking QX7R2T is confirmed. MARK-REC")),
        ("What happened to order 4829135?", Note(.appleMail, "Dispatch note", "Parcel 4829135 left the depot. MARK-REC")),
    ])
    func bookingCodesStillFindTheirRecord(question: String, note: Note) async throws {
        let fixture = try await HybridRetrievalFixture(notes: [note], intentClassifier: StubIntentClassifier { _ in .general })
        defer { fixture.removeTemporaryFiles() }
        try await fixture.ask(question)
        #expect(fixture.lastPromptText.contains("MARK-REC"), "\(question)")
    }

    @Test("The user's own question about a public code reads the record that holds it")
    func personalQuestionReadsAPublicCode() async throws {
        let fixture = try await HybridRetrievalFixture(
            notes: [.init(.appleMail, "Order shipped", "RTX4090 graphics card, 1600 paid. MARK-REC")],
            intentClassifier: StubIntentClassifier { _ in .personal }
        )
        defer { fixture.removeTemporaryFiles() }
        try await fixture.ask("What did I pay for the RTX4090?")
        #expect(fixture.lastPromptText.contains("MARK-REC"))
    }

    @Test("The record holding a typed code is read first whatever the label, before closer neighbours")
    func bareCodeFindsItsRecord() async throws {
        let question = "What is QX7R2T?"
        let notes: [Note] = (1...8).map { index in
            .init(.appleMail, "Trip idea \(index)", "Flight and hotel ideas number \(index).", vector: TopicEmbedder.axis0)
        } + [.init(.appleMail, "Itinerary", "Booking QX7R2T leaves at nine. MARK-CODE", vector: TopicEmbedder.atCosine(0.2))]
        for label in [QuestionIntent.general, .personal] {
            let fixture = try await HybridRetrievalFixture(
                notes: notes,
                queryVectors: [question: TopicEmbedder.axis0],
                intentClassifier: StubIntentClassifier { _ in label }
            )
            defer { fixture.removeTemporaryFiles() }
            try await fixture.ask(question)
            let titles = fixture.traces.last?.evidence.map(\.item.documentTitle) ?? []
            #expect(titles.first == "Itinerary", "\(label)")
            // About the world, only a record about the question is read.
            if label == .general { #expect(titles == ["Itinerary"]) }
            #expect(fixture.lastPromptText.contains("MARK-CODE"))
        }
    }
}

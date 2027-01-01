import Foundation
import Testing
@testable import MacBrain

/// The record that answers is among the few sent, though ranking by words
/// and meaning puts others above it: a mail the user sent, the one record
/// that holds every word, a note among pages about the same place. And what
/// ranking alone gets right stays so. Synthetic data only.
struct LeadingRecordTests {
    // MARK: Every word of the question

    static let wholeMatches: [(question: String, title: String, text: String)] = [
        ("who designed the festival poster", "Print notes", "Festival poster, designed by a freelance illustrator."),
        ("what is the garage door code word", "House binder", "Garage door: the code word is written on the fuse box."),
        ("which paint did we choose for the hallway", "Flat log", "In the hallway we choose the paint called Harbor Mist."),
        ("what voltage does the pump need", "Boat manual", "The pump will need a voltage of 24."),
        ("who teaches the pottery evening class", "Club leaflet", "Pottery evening class: Ilse Brandt teaches it."),
        ("what is the wifi name at the cabin", "Cabin sheet", "Wifi at the cabin has the name Birchnet."),
    ]

    /// Forty chunks near in meaning that hold half of the words come first
    /// in both lists; the one that holds them all is not near.
    @Test(arguments: wholeMatches)
    func recordHoldingEveryWordIsSent(_ item: (question: String, title: String, text: String)) async throws {
        let index = try await RecordIndex()
        defer { index.remove() }
        let words = LexicalQuery.terms(in: item.question)
        for number in 0..<40 {
            let half = words.indices.filter { ($0 + number) % 2 == 0 }.map { words[$0] }.joined(separator: " ")
            try await index.store(.folder, "Draft \(number)", "\(half). \(half). Section \(number) of draft \(number * 7).", cosine: 0.8 - Double(number) * 0.002)
        }
        let answer = try await index.store(.folder, item.title, item.text, cosine: 0.1)

        let result = try await index.retriever.search(item.question)

        #expect(result.evidence.contains { $0.chunkID == answer })
        #expect(result.evidence.count <= 6)
        #expect(result.evidence.first?.chunkID != answer, "It gets a place, not the lead.")
    }

    @Test func aPlaceIsNotGivenToACopyOrPastTheBudget() async throws {
        let index = try await RecordIndex(configuration: .init(contextCharacterBudget: 1_000))
        defer { index.remove() }
        for number in 0..<8 {
            try await index.store(.folder, "Draft \(number)", "Harbor crane draft \(number). " + String(repeating: "x\(number) ", count: 60), cosine: 0.8)
        }
        try await index.store(.folder, "Long one", "Harbor crane inspection. " + String(repeating: "word ", count: 180), cosine: 0.1)

        let result = try await index.retriever.search("harbor crane inspection")

        #expect(result.evidence.reduce(0) { $0 + $1.excerpt.count } <= 1_000)
        #expect(!result.evidence.isEmpty)
    }

    // MARK: A follow-up's own words

    static let followUps: [(earlier: String, own: String, title: String, text: String)] = [
        ("what's the phone number of Jonas Weber", "and which workspace was I invited to?", "Jonas Weber invited you to Driftwood", "Accept the invite to the workspace Driftwood."),
        ("when does the Lisbon ferry leave", "and what is the luggage allowance?", "Harbor Lines terms", "Luggage allowance: two bags of 20 kg."),
        ("where is the pottery class", "what about the kiln deposit?", "Studio receipt", "Kiln deposit received: 45."),
        ("who is coming to the garden party", "which caterer did we book?", "Caterer booked", "You book the caterer Olive and Thyme."),
        ("which choir does Jonas Weber sing in", "and what about his github repo?", "Jonas shared otterboard", "Jonas shared the GitHub repo otterboard."),
        ("what did the vet say about Biscuit", "and the microchip registration?", "Pet registry", "Microchip registration complete."),
    ]

    /// Searched with the question it continues, the follow-up's own words
    /// drown: many mails hold most of the earlier question's.
    @Test(arguments: followUps)
    func followUpFindsTheRecordOfItsOwnWords(_ item: (earlier: String, own: String, title: String, text: String)) async throws {
        let index = try await RecordIndex()
        defer { index.remove() }
        let earlier = LexicalQuery.terms(in: item.earlier).joined(separator: " ")
        var first: UUID?
        for number in 0..<30 {
            let id = try await index.store(.appleMail, "Thread \(number)", "\(earlier). Reply \(number) in thread \(number * 3).", sender: "p\(number)@example.org", cosine: 0.75)
            first = first ?? id
        }
        let answer = try await index.store(.appleMail, item.title, item.text, sender: "robot@example.org", cosine: 0.1)

        let result = try await index.retriever.search(item.earlier + "\n" + item.own)

        let places = result.evidence.map(\.chunkID)
        #expect(places.prefix(6 - EvidenceSearchResult.maximumCarriedOverEvidence).contains(answer), "The rest go to what was cited.")
        #expect(places.first != answer, "What the conversation is about comes before it.")
        #expect(places.count <= 6)
    }

    /// One word more asks for something else in the same record: whatever
    /// mail holds "land" and "time" has nothing to do with it.
    @Test(arguments: [
        ("when is my ferry to Hvar", "at what time will it land?"), ("when is my ferry to Hvar", "and the price?"),
        ("who runs the pottery class", "how long does it last?"), ("mera ticket kab ka hai", "aur uska number kya hai?"),
        ("where is the pottery class", "when is it?"), ("what is the newest Tidepool", "when was that release?"),
    ])
    func followUpWithoutASubjectOfItsOwnIsNotSearchedAlone(_ earlier: String, _ own: String) {
        #expect(LeadingRecordWording(query: earlier + "\n" + own).ownWordsToSearch == nil)
    }

    // MARK: Nothing else leads

    struct Record: Sendable {
        let kind: SourceConnectorKind
        let title: String
        let text: String
        var sender: String?
        var daysAgo = 5
        var cosine = 0.7
    }

    struct RankedCase: Sendable {
        let question: String
        /// Alike, each a little further in meaning than the one before.
        let others: [Record]
        let answer: Record
        /// Titles of the evidence, in order.
        let sent: [String]
    }

    private static func each(_ names: [String], _ record: (String, Int) -> Record) -> [Record] {
        names.enumerated().map { number, name in
            var record = record(name, number)
            record.cosine -= Double(number) * 0.001
            return record
        }
    }

    private static func series(_ title: String, _ text: String, from sender: String) -> [Record] {
        each((1...6).map { "\(title) \($0)" }) { name, number in
            Record(kind: .appleMail, title: name, text: text, sender: sender, daysAgo: 172 - number * 28)
        }
    }

    static let rankedAlone: [RankedCase] = [
        // An advert that names the day is not the record of that day.
        RankedCase(
            question: "which doctor do I see on 14 January?",
            others: each(["Doctor visits made easy", "See a doctor online", "Doctor on call"]) { name, number in
                Record(kind: .appleMail, title: name, text: "See a doctor from home. Sign up by 14 January 2027 and see a doctor for 9 euro. Code \(number).", sender: "n@med\(number).example")
            },
            answer: Record(kind: .calendar, title: "Dr Osei, clinic", text: "Dr Osei, clinic, 10:30", cosine: 0.62),
            sent: ["See a doctor online", "Dr Osei, clinic"]
        ),
        RankedCase(
            question: "What did I order for dinner on 25 December?",
            others: each(["Christmas dinner on 25 December", "Order your dinner for 25 December", "Dinner boxes for 25 December", "Dinner delivered 25 December"]) { name, number in
                Record(kind: .appleMail, title: name, text: "Order dinner for 25 December before we sell out. Turkey box 79 euro. Box \(number).", sender: "n@box\(number).example", daysAgo: 15 + number)
            },
            answer: Record(kind: .appleMail, title: "Order confirmed", text: "Thanks for your order: nut roast for four, delivery on 25 December 2026.", sender: "o@greenpot.example", daysAgo: 13, cosine: 0.66),
            sent: ["Order your dinner for 25 December", "Order confirmed"]
        ),
        RankedCase(
            question: "Which dentist am I seeing on 14 January?",
            others: each(["New dentist in town, part 1", "New dentist in town, part 2", "New dentist in town, part 3"]) { name, number in
                Record(kind: .appleMail, title: name, text: "See a dentist for free until 14 January 2027. Voucher \(number).", sender: "n@smile\(number).example")
            },
            answer: Record(kind: .calendar, title: "Dr Osei, tooth check", text: "Dr Osei, tooth check, 10:30", cosine: 0.62),
            sent: ["New dentist in town, part 1", "Dr Osei, tooth check"]
        ),
        // A word of a Hinglish question is a word: FIR, a police report, and
        // Wali, a person.
        RankedCase(
            question: "meri fir kis police station mein hai?",
            others: each(["Park", "Lake", "Hill", "River", "North", "South", "East"]) { name, number in
                Record(kind: .appleNotes, title: "\(name) police station", text: "\(name) police station, phone 555 02\(number)1.")
            },
            answer: Record(kind: .appleNotes, title: "FIR bike theft", text: "FIR 412, Garden police station.", cosine: 0.6955),
            sent: ["Park police station", "Lake police station", "Hill police station", "River police station", "FIR bike theft", "North police station"]
        ),
        RankedCase(
            question: "wali ka number kya hai?",
            others: each(["Plumber", "Dentist", "Landlord", "Bank", "School", "Gym", "Taxi", "Vet"]) { name, number in
                Record(kind: number % 2 == 0 ? .appleNotes : .messages, title: "\(name) number", text: "\(name) number is 555 01\(number)7.")
            },
            answer: Record(kind: .contacts, title: "Wali Khan", text: "Wali Khan, phone 555 0199.", cosine: 0.6955),
            sent: ["Plumber number", "Dentist number", "Landlord number", "Bank number", "Wali Khan", "School number"]
        ),
        RankedCase(
            question: "wali ne rent ke baare mein kya bola?",
            others: each(["Lena", "Omar", "Ben", "Mia", "Karan", "Tara", "Vik"]) { name, number in
                Record(kind: number % 2 == 0 ? .messages : .appleNotes, title: name, text: "\(name): I can say the rent is \(700 + number) for my flat.")
            },
            answer: Record(kind: .messages, title: "Wali", text: "Wali: the landlord wants 950 from March.", cosine: 0.6955),
            sent: ["Lena", "Omar", "Ben", "Mia", "Wali", "Karan"]
        ),
        // The newest receipt of the old gym does not say what the new one
        // takes, nor the newest of the old rent what the rent is now.
        RankedCase(
            question: "What is my current gym fee?",
            others: series("Gym fee receipt", "We received your gym fee of 30 euro.", from: "Fit Barn <f@fitbarn.example>"),
            answer: Record(kind: .appleMail, title: "Welcome to Iron Yard", text: "Your membership starts now: 45 euro a month.", sender: "Iron Yard <i@ironyard.example>", daysAgo: 4, cosine: 0.64),
            sent: ["Gym fee receipt 1", "Welcome to Iron Yard"]
        ),
        RankedCase(
            question: "How much was my latest gym payment?",
            others: series("Gym payment", "Gym payment of 30 euro received, thank you.", from: "Fit Barn <f@fitbarn.example>"),
            answer: Record(kind: .appleMail, title: "Iron Yard: thanks", text: "We charged 45 euro for January. Train hard!", sender: "Iron Yard <i@ironyard.example>", daysAgo: 4, cosine: 0.64),
            sent: ["Gym payment 1", "Iron Yard: thanks"]
        ),
        RankedCase(
            question: "What is my current rent?",
            others: series("Rent receipt", "Received your rent for the month, 900 euro.", from: "Landlord Vega <vega@homes.example>"),
            answer: Record(kind: .appleMail, title: "About the flat", text: "From February the rent is 1010 euro. Regards, Vega", sender: "Landlord Vega <vega@homes.example>", daysAgo: 2),
            sent: ["Rent receipt 1", "About the flat"]
        ),
    ]

    /// The record that answers is sent, in the place ranking gives it.
    @Test(arguments: rankedAlone.indices)
    func rankingAloneDecides(_ row: Int) async throws {
        let item = Self.rankedAlone[row]
        try await PipelineClock.$pinned.withValue(Self.now) {
            let index = try await RecordIndex(now: Self.now)
            defer { index.remove() }
            for record in item.others + [item.answer] {
                try await index.store(
                    record.kind, record.title, record.text, sender: record.sender, daysAgo: record.daysAgo, cosine: record.cosine
                )
            }

            let result = try await index.retriever.search(item.question)

            #expect(result.evidence.map(\.sourceTitle) == item.sent)
            #expect(item.sent.contains(item.answer.title))
        }
    }

    private static let now = Date(timeIntervalSince1970: 1_797_940_800) // 22 December 2026

    // MARK: Mail the user sent

    static let sent: [(question: String, recipients: String, title: String, text: String)] = [
        ("why did I complain to the Norda helpdesk?", "Norda Helpdesk <help@norda.example>", "Fridge door", "The door seal came loose after a week."),
        ("did I email Karin about the lease?", "Karin Holt <karin@example.org>", "Lease", "Please send the lease again."),
        ("what did I ask the council for?", "Town Council <office@council.example>", "Skip permit", "I would like a permit for a skip."),
        ("when did I write to Dr Osei?", "Dr Osei <osei@clinic.example>", "Test results", "Could you resend the results?"),
        ("what was in my complaint to Brightline?", "care@brightline.example", "Train of Monday", "The 08:10 did not run."),
    ]

    /// Dozens of mails from that company hold its name; the user's own mail
    /// only shows it among the recipients.
    @Test(arguments: sent, [true, false])
    func mailTheUserSentLeads(_ item: (question: String, recipients: String, title: String, text: String), hasSentMailbox: Bool) async throws {
        let index = try await RecordIndex()
        defer { index.remove() }
        let name = item.recipients
        for number in 0..<30 {
            try await index.store(.appleMail, "News \(number)", "\(item.question) News \(number).", sender: name, recipients: "me@example.org", daysAgo: number, cosine: 0.75)
        }
        try await index.store(.appleMail, "Older", "Something else.", sender: "me@example.org", recipients: "Someone <s@example.org>", mailbox: hasSentMailbox ? "sent" : "archive", daysAgo: 90, cosine: 0.1)
        let answer = try await index.store(.appleMail, item.title, item.text, sender: "me@example.org", recipients: item.recipients, mailbox: hasSentMailbox ? "sent" : "archive", daysAgo: 60, cosine: 0.1)

        let result = try await index.retriever.search(item.question)

        #expect(result.evidence.first?.chunkID == answer)
    }

    @Test(arguments: [
        ("which reason did I report to the Norda helpdesk for the return?", ["norda", "helpdesk"]),
        ("Did I ever reply to Jonas Weber about the boat?", ["jonas", "weber"]),
        ("the mail I sent to Karin last week", ["karin"]),
        ("have I told Karin that we moved?", ["karin"]),
    ])
    func addresseeIsRead(_ question: String, _ name: [String]) {
        #expect(LeadingRecordWording(query: question).writtenTo == name)
    }

    @Test(arguments: [
        "what did Karin write to me?", "should I complain to the airline?", "how do I write to a file in Swift?",
        "what did I say?", "who complained to the council?", "when did I go to Lisbon?",
    ])
    func otherQuestionsNameNoAddressee(_ question: String) {
        #expect(LeadingRecordWording(query: question).writtenTo == nil)
    }

    // MARK: Hinglish

    static let aboutAbhi: [(question: String, kind: SourceConnectorKind, title: String, text: String, others: String, cosine: Double)] = [
        ("when is abhi's birthday?", .messages, "Abhi", "Abhi: I was born on 9 March, my birthday is a quiet one.", "%'s birthday is on 3 May. Birthday cake needed.", 0.6),
        ("Abhi ka birthday kab hai?", .messages, "Abhi", "Abhi: I was born on 9 March, my birthday is a quiet one.", "%'s birthday is on 3 May. Birthday cake needed.", 0.6),
        ("what did abhi say about the rent?", .messages, "Abhi", "Abhi: the landlord wants 950 from March.", "%: I can say the rent is 700 for my flat.", 0.6),
        ("how much money did abhi send me?", .messages, "Abhi", "Abhi: sent you 4200, check your bank.", "%: I can send you the money, 300.", 0.72),
        ("abhi ka number kya hai?", .contacts, "Abhi Rao", "Abhi Rao, phone 555 0199.", "%: what is the number of the plumber?", 0.72),
    ]

    /// Many records are about the same thing for other people.
    @Test(arguments: aboutAbhi)
    func recordOfThePersonNamedIsSent(_ item: (question: String, kind: SourceConnectorKind, title: String, text: String, others: String, cosine: Double)) async throws {
        let index = try await RecordIndex()
        defer { index.remove() }
        for (place, name) in ["Lena", "Omar", "Ben", "Mia", "Karan", "Tara", "Vik", "Noor"].enumerated() {
            try await index.store(place % 2 == 0 ? .messages : .appleNotes, name, item.others.replacingOccurrences(of: "%", with: name), cosine: 0.7)
        }
        let answer = try await index.store(item.kind, item.title, item.text, cosine: item.cosine)
        let result = try await index.retriever.search(item.question)
        #expect(result.evidence.contains { $0.chunkID == answer })
    }

    // MARK: Visited pages

    static let ownThings: [(question: String, kind: SourceConnectorKind, title: String, text: String)] = [
        ("where am I parked at the harbor garage", .appleNotes, "Car", "Parked at the harbor garage, level 3."),
        ("what is my locker at the climbing gym", .appleNotes, "Gym", "Climbing gym locker 48."),
        ("when is my canoe lesson", .calendar, "Canoe lesson", "Canoe lesson with Piet, Sunday 10:00."),
        ("how much did we pay for the ferry cabin", .appleMail, "Ferry booking", "You pay 82 for the ferry cabin."),
        ("which is my seat in the night train", .appleMail, "Night train", "Seat 21, coach 6 on the night train. "),
    ]

    /// Every page about the place holds every word too.
    @Test(arguments: ownThings)
    func pagesLeaveRoomForTheUsersRecords(_ item: (question: String, kind: SourceConnectorKind, title: String, text: String)) async throws {
        let index = try await RecordIndex()
        defer { index.remove() }
        let words = LexicalQuery.terms(in: item.question).joined(separator: " ")
        for number in 0..<40 {
            try await index.store(.browserProfile, "\(words) \(number)", "\(words) \(words), page \(number)", cosine: 0.8)
        }
        let answer = try await index.store(item.kind, item.title, item.text, sender: "desk@example.org", cosine: 0.1)
        let result = try await index.retriever.search(item.question)
        #expect(result.evidence.first?.chunkID == answer)
    }

    @Test func pagesStayWhenNothingElseMatchesOrTheQuestionIsAboutBrowsing() async throws {
        let index = try await RecordIndex()
        defer { index.remove() }
        for number in 0..<10 {
            try await index.store(.browserProfile, "Harbor garage \(number)", "Harbor garage page number \(number) about \(number * 13)", cosine: 0.8 - Double(number) * 0.01)
        }
        try await index.store(.appleNotes, "Unrelated", "Buy oat milk.", cosine: 0.5)
        func pages(_ question: String) async throws -> Int {
            try await index.retriever.search(question).evidence.filter { $0.sourceType == SourceConnectorKind.browserProfile.rawValue }.count
        }
        #expect(try await pages("where is my harbor garage") >= 5)
        try await index.store(.appleNotes, "Harbor garage", "My harbor garage is B.", cosine: 0.7)
        #expect(try await pages("which harbor garage page did I visit") >= 4)
    }

    /// The pages are what the user asks about, whatever verb they use for
    /// finding them; newsletters and chats that hold the same words do not
    /// take their places.
    @Test(arguments: [
        "Which hostels did I find in Porto?", "Which hostels in Porto did I shortlist and what do they cost?",
        "what hostels did I save for Porto", "which Porto hostels was I comparing?", "my hostels in Porto",
    ])
    func pagesTheUserFoundAreAllSent(_ question: String) async throws {
        let index = try await RecordIndex()
        defer { index.remove() }
        let pages = [("Azul", "near the river, 24 euro"), ("Rio", "with a garden, 31 euro"), ("Luz", "by the station, 19 euro")]
        for (place, page) in pages.enumerated() {
            try await index.store(.browserProfile, "Hostel \(page.0) Porto", "Hostel in Porto \(page.1).", cosine: 0.8 - Double(place) * 0.01)
        }
        try await index.store(.appleMail, "Porto hostels newsletter", "Hostels in Porto: read our guide.", sender: "n@trips.example", cosine: 0.76)
        try await index.store(.appleMail, "Win a stay in Porto", "Hostels in Porto give away nights.", sender: "n@nights.example", cosine: 0.75)
        try await index.store(.messages, "Omar trip", "Omar: hostels in Porto are loud, get a flat", cosine: 0.74)
        try await index.store(.messages, "Lena trip", "Lena: are there hostels in Porto with parking?", cosine: 0.73)
        func pagesSent() async throws -> Int {
            try await index.retriever.search(question).evidence.filter { $0.sourceType == SourceConnectorKind.browserProfile.rawValue }.count
        }
        #expect(try await pagesSent() == 3)
        try await index.store(.appleNotes, "Trip", "Porto: hostels or a flat? Ask Omar.", cosine: 0.72)
        #expect(try await pagesSent() == 3)
    }

    /// Without a record of the user's own that holds every word one
    /// newsletter is read, and not in place of a page.
    @Test func oneNewsletterIsReadBesideThePages() async throws {
        let index = try await RecordIndex()
        defer { index.remove() }
        for name in ["Azul", "Rio", "Luz"] {
            try await index.store(.browserProfile, "Hostel \(name) Porto", "Hostel in Porto, page of \(name).", cosine: 0.8)
        }
        for name in ["Trips", "Nights", "Beds"] {
            try await index.store(.appleMail, "\(name) newsletter", "Hostels in Porto, chosen by \(name).", sender: "n@\(name).example", cosine: 0.5)
        }
        for name in ["Omar", "Lena", "Mia"] {
            try await index.store(.messages, name, "\(name): what a lovely trip that was", cosine: 0.76)
        }
        let kinds = try await index.retriever.search("Which hostels did I find in Porto?").evidence.map(\.sourceType)
        #expect(kinds.count { $0 == SourceConnectorKind.browserProfile.rawValue } == 3)
        #expect(kinds.count { $0 == SourceConnectorKind.appleMail.rawValue } == 1)
    }

    // MARK: Scope

    /// Whatever a question's wording points at, only permitted sources are
    /// read.
    @Test(arguments: [
        ("what did I write to Acme?", SourceConnectorKind.appleNotes), ("Acme invoice stay\nwhich caterer did we book?", .appleNotes),
        ("where is my Acme van parked", .browserProfile),
    ])
    func leadsStayInsideTheScope(_ question: String, _ kind: SourceConnectorKind) async throws {
        let index = try await RecordIndex()
        defer { index.remove() }
        for number in 1...5 {
            try await index.store(.appleMail, "Acme invoice \(number)", "Acme invoice stay, caterer we book, van parked.", sender: "me@example.org", recipients: "Acme <a@acme.example>, me@example.org", mailbox: "sent", cosine: 0.7)
            try await index.store(.browserProfile, "Acme van \(number)", "Acme van parked, page \(number * 7).", cosine: 0.7)
        }
        try await index.store(.appleNotes, "Acme", "Acme note about where to stay, van parked.", cosine: 0.6)
        let scope = index.sourceID(kind)
        let result = try await index.retriever.search(question, sourceIDs: [scope])
        #expect(!result.evidence.isEmpty)
        #expect(result.evidence.allSatisfy { $0.sourceType == kind.rawValue })
        #expect(result.rankedCandidates.allSatisfy { $0.sourceID == scope })
    }
}

/// An index of single-chunk records of several kinds, each at a set cosine
/// to every question.
private struct RecordIndex {
    static let embeddingModel = "test-embed"
    let database: MacBrainDatabase
    let retriever: HybridEvidenceRetriever
    let kinds: [UUID: String]
    private let directory: URL
    private let sources: [SourceConnectorKind: StoredSource]
    private let now: Date

    init(now: Date = .now, configuration: RetrievalConfiguration = .init()) async throws {
        self.now = now
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("leading-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        database = try MacBrainDatabase(url: directory.appendingPathComponent("index.sqlite"))
        var sources = [SourceConnectorKind: StoredSource]()
        for kind in [SourceConnectorKind.appleMail, .appleNotes, .browserProfile, .folder, .messages, .calendar, .contacts] {
            let source = StoredSource(kind: kind.rawValue, displayName: kind.rawValue)
            try await database.save(source: source)
            sources[kind] = source
        }
        self.sources = sources
        kinds = Dictionary(uniqueKeysWithValues: sources.values.map { ($0.id, $0.kind) })
        retriever = HybridEvidenceRetriever(
            database: database, provider: OneAxisProvider(), embeddingModel: Self.embeddingModel, configuration: configuration
        )
    }

    func sourceID(_ kind: SourceConnectorKind) -> UUID { sources[kind]!.id }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    @discardableResult
    func store(
        _ kind: SourceConnectorKind, _ title: String, _ text: String,
        sender: String? = nil, recipients: String? = nil, mailbox: String = "inbox", daysAgo: Int = 0, cosine: Double
    ) async throws -> UUID {
        var metadata = [String: String]()
        if kind == .appleMail {
            metadata["sender"] = sender
            metadata["recipients"] = recipients
            metadata["mailboxKind"] = mailbox
        }
        let document = StoredDocument(
            sourceID: sourceID(kind), externalID: UUID().uuidString, title: title, text: text, sourceLabel: kind.rawValue,
            modifiedAt: now.addingTimeInterval(-86_400 * Double(daysAgo)), metadata: metadata
        )
        let chunk = StoredChunk(documentID: document.id, sourceID: document.sourceID, text: text, startOffset: 0, endOffset: text.utf16.count)
        try await database.replace(document: document, chunks: [chunk], embeddings: [StoredEmbedding(
            chunkID: chunk.id,
            vector: [Float(cosine), Float((1 - cosine * cosine).squareRoot()), 0],
            indexIdentifier: EmbeddingIndex.currentIdentifier(embeddingModel: Self.embeddingModel)
        )])
        return chunk.id
    }
}

private struct OneAxisProvider: InferenceProvider {
    func status() async -> InferenceProviderStatus { .runtimeMissing }
    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] {
        input.map { _ in .init(values: [1, 0, 0]) }
    }
    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> { AsyncThrowingStream { $0.finish() } }
    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

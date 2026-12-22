import Foundation
import Testing
@testable import NotchBrain

/// Task 8 redesign, round-8 breakage 1: dated questions over browser
/// history, photos and mail that carries only a received date, each kind
/// dated by its own keys, and keyword evidence that names no record of the
/// question's dates. Ten questions of my own, written before measuring,
/// asked with the rule gate alone and with an intent check that says
/// personal. Synthetic content only.
struct DatedRecordKindsTests {
    typealias Note = HybridRetrievalFixture.Note

    static func instant(_ phrase: String, hours: Double = 10) -> String {
        let range = DatePhraseResolver().resolve(phrase, preferring: .past)!
        return ConnectorMetadataDate.instantString(range.start.addingTimeInterval(hours * 3600))
    }

    static var longAgo: String { ConnectorMetadataDate.instantString(Date.now.addingTimeInterval(-60 * 86_400)) }

    static var corpus: [Note] {
        [
            .init(.browserProfile, "Tram 28 timetable", "Tram 28 timetable, fares and the Alfama stops. PRIV-B1",
                  metadata: ["timestamp": instant("yesterday")]),
            .init(.browserProfile, "Tram history", "History of the Lisbon trams since 1873. PRIV-B0",
                  metadata: ["timestamp": longAgo]),
            .init(.photos, "IMG_2041", "Photo of the harbour at sunset. PRIV-P1",
                  metadata: ["created": instant("last saturday", hours: 18), "location": "Lisbon"]),
            .init(.photos, "IMG_1990", "Photo of the harbour in the fog. PRIV-P0",
                  metadata: ["created": longAgo, "location": "Porto"]),
            // Received dates only: no sent date, or an empty one.
            .init(.appleMail, "Parcel for you", "Your parcel is at the front desk, collect it by Friday. PRIV-M1",
                  metadata: ["sender": "Anil Mehta <anil@example.com>", "date": instant("last week", hours: 30)]),
            .init(.appleMail, "Old parcel note", "The parcel was picked up from the front desk. PRIV-M0",
                  metadata: ["sender": "Anil Mehta <anil@example.com>", "sentDate": "", "date": longAgo]),
            .init(.reminders, "Collect parcel", "Collect the parcel from the front desk. PRIV-R0"),
        ]
    }

    /// (question, the record of the question's dates, a record that must
    /// not come before it).
    static let questions: [(question: String, marker: String, notBefore: String)] = [
        ("Which tram page did I open yesterday?", "PRIV-B1", "PRIV-B0"),
        ("What tram timetable did I look at yesterday?", "PRIV-B1", "PRIV-B0"),
        ("What did I browse yesterday?", "PRIV-B1", "PRIV-B0"),
        ("Show my harbour photos from last Saturday", "PRIV-P1", "PRIV-P0"),
        ("Which harbour photos are from last Saturday?", "PRIV-P1", "PRIV-P0"),
        ("What did I get about the parcel last week?", "PRIV-M1", "PRIV-M0"),
        ("Which parcel mail came last week?", "PRIV-M1", "PRIV-M0"),
        ("What did Anil send last week?", "PRIV-M1", "PRIV-M0"),
        // Keyword evidence also names an undated reminder by its title: the
        // record of the question's dates goes in front of it.
        ("What was decided about collecting the parcel last week?", "PRIV-M1", "PRIV-R0"),
        ("What was said about the parcel at the front desk last week?", "PRIV-M1", "PRIV-R0"),
    ]

    @Test("Browser, photo and received-only mail records are dated by their own keys")
    func eachKindIsDatedByItsOwnKeys() {
        func item(_ kind: SourceConnectorKind, _ metadata: [String: String]) -> RetrievalEvidence {
            RetrievalEvidence(
                citationID: "S1", chunkID: UUID(), sourceTitle: "t", sourceType: kind.rawValue, sourcePath: "",
                sourceDate: .now, excerpt: "", startOffset: 0, endOffset: 0, pageNumber: nil, score: 1,
                metadata: metadata
            )
        }
        let day = "2026-11-03T10:00:00Z"
        let other = "2026-10-01T10:00:00Z"
        #expect(item(.browserProfile, ["timestamp": day]).documentDate == ConnectorMetadataDate.instant(day))
        #expect(item(.photos, ["created": day]).documentDate == ConnectorMetadataDate.instant(day))
        #expect(item(.appleMail, ["date": day]).documentDate == ConnectorMetadataDate.instant(day))
        #expect(item(.appleMail, ["sentDate": "", "date": day]).documentDate == ConnectorMetadataDate.instant(day))
        // The sent date first when there is one.
        #expect(item(.appleMail, ["sentDate": other, "date": day]).documentDate == ConnectorMetadataDate.instant(other))
        // Never by a modification or creation the connector did not write.
        #expect(item(.reminders, ["modified": day, "created": day]).documentDate == nil)
        #expect(item(.browserProfile, ["modified": day]).documentDate == nil)
    }

    @Test("Ten dated questions read the record of their dates first, with the rules alone and with a personal label")
    func datedQuestionsReadTheirDatesFirst() async throws {
        #expect(Self.questions.count >= 10)
        for classifier in [nil, StubIntentClassifier { _ in .personal }] as [StubIntentClassifier?] {
            let fixture = try await HybridRetrievalFixture(notes: Self.corpus, intentClassifier: classifier)
            defer { fixture.removeTemporaryFiles() }
            var missed = [String]()
            for (question, marker, notBefore) in Self.questions {
                try await fixture.ask(question)
                let prompt = fixture.lastPromptText
                let found = prompt.range(of: marker)
                let other = prompt.range(of: notBefore)
                if found == nil || (other.map { $0.lowerBound < found!.lowerBound } ?? false) {
                    let gate = fixture.traces.last?.gate
                    missed.append("\(question) [\(gate?.lexicalReason ?? "-") / \(gate?.basis ?? "-")]")
                }
            }
            let mode = classifier == nil ? "rules" : "personal label"
            #expect(missed.isEmpty, "\(mode): \(missed.count) of \(Self.questions.count) missed: \(missed)")
        }
    }

    /// Round-8 breakage 1a: keyword evidence the gate accepted that holds
    /// no record of the question's dates no longer blocks them.
    @Test("Records of the question's dates go in front of accepted evidence of other dates, capped")
    func datedRecordsGoInFrontOfUndatedAcceptedEvidence() throws {
        func item(_ title: String, _ kind: SourceConnectorKind, _ metadata: [String: String]) -> RetrievalEvidence {
            RetrievalEvidence(
                citationID: "S1", chunkID: UUID(), sourceTitle: title, sourceType: kind.rawValue, sourcePath: "",
                sourceDate: .now, excerpt: "the parcel", startOffset: 0, endOffset: 0, pageNumber: nil, score: 1,
                metadata: metadata
            )
        }
        let policy = EvidenceAcceptancePolicy()
        let question = "What was said about the parcel last week?"
        let range = try #require(policy.userTimeRange(of: question))
        let accepted = EvidenceSearchResult(evidence: [item("Collect parcel", .reminders, [:])], isLowConfidence: false)
        #expect(!policy.holdsRecordDated(in: range, accepted, prompt: question))
        let dated = (0..<6).map { index in
            item("Parcel \(index)", .appleMail, ["sender": "Anil Mehta <anil@example.com>", "date": Self.instant("last week", hours: 30)])
        }
        let merged = policy.insertingDated(
            EvidenceSearchResult(evidence: dated, isLowConfidence: false),
            before: accepted,
            limit: 3
        )
        #expect(merged.evidence.map(\.sourceTitle) == ["Parcel 0", "Parcel 1", "Parcel 2", "Collect parcel"])
        #expect(merged.evidence.map(\.citationID) == ["S1", "S2", "S3", "S4"])
    }

    @Test("Keyword evidence the gate accepted stays after the records of the question's dates")
    func acceptedEvidenceStaysAfterTheDatedRecords() async throws {
        let fixture = try await HybridRetrievalFixture(notes: Self.corpus)
        defer { fixture.removeTemporaryFiles() }
        try await fixture.ask("What was decided about collecting the parcel last week?")
        let titles = try #require(fixture.traces.last).evidence.map(\.item.documentTitle)
        #expect(titles.first == "Parcel for you", "\(titles)")
        #expect(titles.contains("Collect parcel"), "\(titles)")
    }
}

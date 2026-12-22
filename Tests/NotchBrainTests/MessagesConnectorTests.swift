import Foundation
import Testing
@testable import NotchBrain

@Suite("Messages attributed body decoding")
struct MessagesAttributedBodyDecoderTests {
    @Test("Text is read from archives of every length class", arguments: [
        "Hi",
        "See you at 6 — bring the charger 🔌 and the tickets 🎟️",
        String(repeating: "A longer message that needs a two-byte length. ", count: 12),
        String(repeating: "日本語のメッセージです。", count: 40),
        String(repeating: "This message is long enough to need a four-byte length prefix. ", count: 1_200),
    ])
    func decodesTypedStreamArchives(text: String) {
        #expect(MessagesAttributedBodyDecoder.plainText(from: MessagesLibraryFixture.attributedBody(text)) == text)
        #expect(
            MessagesAttributedBodyDecoder.plainText(from: MessagesLibraryFixture.attributedBody(text, mutable: true)) == text
        )
    }

    @Test("A stored archive in the documented byte layout decodes")
    func decodesKnownByteLayout() {
        // streamtyped header, NSAttributedString -> NSObject, NSString "+" run, then the attribute runs.
        var bytes: [UInt8] = [0x04, 0x0B] + Array("streamtyped".utf8) + [0x81, 0xE8, 0x03, 0x84, 0x01, 0x40, 0x84, 0x84, 0x84, 0x12]
        bytes += Array("NSAttributedString".utf8) + [0x00, 0x84, 0x84, 0x08] + Array("NSObject".utf8) + [0x00, 0x85, 0x92, 0x84, 0x84, 0x84, 0x08]
        bytes += Array("NSString".utf8) + [0x01, 0x94, 0x84, 0x01, 0x2B, 0x0C] + Array("Dinner at 8?".utf8)
        bytes += [0x86, 0x84, 0x02, 0x69, 0x49, 0x01, 0x0C, 0x92, 0x84, 0x84, 0x84, 0x0C] + Array("NSDictionary".utf8) + [0x00, 0x94, 0x84, 0x01, 0x69, 0x01, 0x86, 0x86]

        #expect(MessagesAttributedBodyDecoder.plainText(from: Data(bytes)) == "Dinner at 8?")
    }

    @Test("A keyed archive is decoded with secure coding")
    func decodesKeyedArchive() throws {
        let archived = try NSKeyedArchiver.archivedData(
            withRootObject: NSAttributedString(string: "Keyed archive text"),
            requiringSecureCoding: true
        )
        #expect(MessagesAttributedBodyDecoder.plainText(from: archived) == "Keyed archive text")
    }

    @Test("Bytes that are not an archive decode to nothing")
    func rejectsGarbage() {
        #expect(MessagesAttributedBodyDecoder.plainText(from: Data()) == nil)
        #expect(MessagesAttributedBodyDecoder.plainText(from: Data([0x00, 0x01, 0x02, 0x03])) == nil)
        #expect(MessagesAttributedBodyDecoder.plainText(from: Data("NSString +\u{5}Hello".utf8)) == nil)
        // A header and class name with the text cut off.
        let truncated = MessagesLibraryFixture.attributedBody("Truncated text that will be cut").prefix(60)
        #expect(MessagesAttributedBodyDecoder.plainText(from: Data(truncated)) == nil)
        #expect(MessagesAttributedBodyDecoder.plainText(from: Data("bplist00 not really a plist".utf8)) == nil)
    }
}

@Suite("Messages connector")
struct MessagesConnectorTests {
    /// 2026-08-24T12:00:00Z, which is Monday 17:30 in Asia/Kolkata.
    private let noon: Int64 = 1_787_572_800
    private let directory: URL
    private let kolkata: TimeZone

    init() throws {
        directory = try LocalLibraryFixture.temporaryDirectory()
        kolkata = try #require(TimeZone(identifier: "Asia/Kolkata"))
    }

    private func connector(
        _ fixture: MessagesLibraryFixture,
        timeZone: TimeZone?,
        configure: (inout MessagesConnector.Options) -> Void = { _ in }
    ) -> MessagesConnector {
        var options = MessagesConnector.Options()
        options.timeZone = timeZone
        configure(&options)
        return MessagesConnector(
            databaseURL: fixture.databaseURL,
            options: options,
            sqliteOptions: LocalSQLiteAccess.Options(
                busyTimeoutMilliseconds: 50,
                snapshotParentDirectory: directory.appendingPathComponent("snapshots", isDirectory: true)
            )
        )
    }

    private func connector(_ fixture: MessagesLibraryFixture) -> MessagesConnector {
        connector(fixture, timeZone: kolkata)
    }

    private func newRecord() -> ConnectorRecord {
        ConnectorRecord(kind: .messages, displayName: "Messages", configuration: .init())
    }

    /// One person (`+15550100`), one group chat, as the base of most tests.
    private func makeFixture() throws -> MessagesLibraryFixture {
        let fixture = try MessagesLibraryFixture(directory: directory)
        try fixture.addHandle(id: 1, "+15550100")
        try fixture.addHandle(id: 2, "anna@fixture.example")
        try fixture.addChat(id: 1, identifier: "+15550100", handles: [1])
        try fixture.addChat(id: 2, identifier: "chat900100", displayName: "Trip planning", handles: [1, 2])
        return fixture
    }

    @Test("Each batch of conversation days read is reported to the sync watchdog")
    func beatsPerBatchOfConversationDays() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try makeFixture()
        try fixture.addMessage(chats: [1], handle: 1, text: "Monday message", date: noon)
        try fixture.addMessage(chats: [2], handle: 2, text: "Group message", date: noon + 86_400)
        let recorder = LibraryProgressRecorder()
        let heartbeat = SyncHeartbeat { if let progress = $0 { recorder.record(progress) } }

        _ = try SyncHeartbeat.$current.withValue(heartbeat) {
            try connector(fixture).scanReportingSummary(record: newRecord())
        }

        #expect(recorder.recorded.contains(SyncProgress(activity: "Reading conversations", completed: 0, total: 2)))
    }

    @Test("A message stored only as an attributed body is indexed with its text")
    func indexesAttributedBodyOnlyMessages() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try makeFixture()
        try fixture.addMessage(
            chats: [1],
            handle: 1,
            text: nil,
            attributedBody: MessagesLibraryFixture.attributedBody("The flight lands at 9:40 tomorrow"),
            date: noon
        )

        let outcome = try connector(fixture).scanReportingSummary(record: newRecord())
        let document = try #require(outcome.result.changedDocuments.first)

        #expect(outcome.result.changedDocuments.count == 1)
        #expect(document.text.contains("[17:30] +15550100: The flight lands at 9:40 tomorrow"))
        #expect(outcome.summary.messageRows == 1)
        #expect(outcome.summary.eligibleMessages == 1)
        #expect(outcome.summary.rebuiltMessages == 1)
        #expect(outcome.summary.decodedAttributedBodies == 1)
        #expect(outcome.summary.skippedUndecodable == 0)
    }

    @Test("Messages are grouped into one document per conversation per day, with distinct titles")
    func groupsConversationDays() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try makeFixture()
        try fixture.addMessage(chats: [1], handle: 1, text: "Are we still on for lunch?", date: noon)
        try fixture.addMessage(chats: [1], fromMe: true, text: "Yes, 1pm at the usual place", date: noon + 60)
        try fixture.addMessage(
            chats: [1], handle: 1,
            attributedBody: MessagesLibraryFixture.attributedBody("Perfect, see you there"),
            date: noon + 120
        )
        // 20:00 UTC is 01:30 the next day in Kolkata: a new conversation day.
        try fixture.addMessage(chats: [1], handle: 1, text: "Lunch was great", date: noon + 8 * 3_600)
        try fixture.addMessage(chats: [2], handle: 2, text: "I booked the hotel", date: noon + 30)
        try fixture.addMessage(chats: [2], fromMe: true, text: "Great, sending my share", date: noon + 90)

        let outcome = try connector(fixture).scanReportingSummary(record: newRecord())
        let documents = outcome.result.changedDocuments
        let byTitle = Dictionary(uniqueKeysWithValues: documents.map { ($0.title, $0) })

        #expect(Set(byTitle.keys) == [
            "Messages with +15550100 on 24 August 2026",
            "Messages with +15550100 on 25 August 2026",
            "Messages with Trip planning on 24 August 2026",
        ])
        #expect(Set(documents.map(\.title)).count == documents.count)

        let lunch = try #require(byTitle["Messages with +15550100 on 24 August 2026"])
        #expect(lunch.externalID == "messages:+15550100:2026-08-24:0")
        #expect(lunch.text == """
            Conversation: +15550100
            Participants: Me, +15550100
            Date: Monday, 24 August 2026 (2026-08-24), times in Asia/Kolkata

            [17:30] +15550100: Are we still on for lunch?
            [17:31] Me: Yes, 1pm at the usual place
            [17:32] +15550100: Perfect, see you there
            """)
        #expect(lunch.sourceLabel == "Messages: +15550100")
        #expect(lunch.metadata["chat"] == "+15550100")
        #expect(lunch.metadata["chatName"] == "+15550100")
        #expect(lunch.metadata["senderOrHandle"] == "+15550100")
        #expect(lunch.metadata["senders"] == "+15550100, Me")
        #expect(lunch.metadata["participants"] == "Me, +15550100")
        #expect(lunch.metadata["messageCount"] == "3")
        // Metadata dates are UTC instants in one fixed format, comparable as text.
        #expect(lunch.metadata["date"] == "2026-08-24T12:00:00Z")
        #expect(lunch.metadata["endDate"] == "2026-08-24T12:02:00Z")
        #expect(lunch.metadata["day"] == "2026-08-24")
        #expect(lunch.metadata["timeZone"] == "Asia/Kolkata")
        #expect(lunch.createdAt == Date(timeIntervalSince1970: TimeInterval(noon)))
        #expect(lunch.modifiedAt == Date(timeIntervalSince1970: TimeInterval(noon + 120)))
        #expect(try Date(#require(lunch.metadata["date"]), strategy: .iso8601) == lunch.createdAt)

        let nextDay = try #require(byTitle["Messages with +15550100 on 25 August 2026"])
        #expect(nextDay.externalID == "messages:+15550100:2026-08-25:0")
        #expect(nextDay.text.contains("[01:30] +15550100: Lunch was great"))
        #expect(nextDay.metadata["date"] == "2026-08-24T20:00:00Z")
        #expect(nextDay.metadata["day"] == "2026-08-25")

        let group = try #require(byTitle["Messages with Trip planning on 24 August 2026"])
        #expect(group.metadata["chat"] == "chat900100")
        #expect(group.metadata["chatName"] == "Trip planning")
        #expect(group.metadata["participants"] == "Me, +15550100, anna@fixture.example")
        #expect(group.text.contains("[17:30] anna@fixture.example: I booked the hotel"))
        #expect(group.text.contains("[17:31] Me: Great, sending my share"))

        #expect(Set(outcome.result.presentExternalIDs) == Set(documents.map(\.externalID)))
        #expect(outcome.summary.conversationDocuments == 3)
        #expect(outcome.summary.rebuiltMessages == 6)
    }

    @Test("Dates stored in seconds and in nanoseconds are both understood")
    func readsBothDateUnits() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try makeFixture()
        try fixture.addMessage(chats: [1], handle: 1, text: "Stored in nanoseconds", date: noon)
        try fixture.addMessage(chats: [1], handle: 1, text: "Stored in seconds", date: noon + 60, storesSeconds: true)

        let document = try #require(try connector(fixture).scanReportingSummary(record: newRecord()).result.changedDocuments.first)

        #expect(document.text.contains("[17:30] +15550100: Stored in nanoseconds"))
        #expect(document.text.contains("[17:31] +15550100: Stored in seconds"))
        #expect(document.modifiedAt == Date(timeIntervalSince1970: TimeInterval(noon + 60)))
    }

    @Test("Reactions, group events and empty rows are counted, not indexed and not silently dropped")
    func countsSkippedRows() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try makeFixture()
        try fixture.addMessage(chats: [1], handle: 1, text: "A real message", date: noon)
        try fixture.addMessage(chats: [1], handle: 1, text: "Loved “A real message”", date: noon + 1, associatedMessageType: 2_000)
        try fixture.addMessage(chats: [1], fromMe: true, text: "Removed a like", date: noon + 2, associatedMessageType: 3_001)
        try fixture.addMessage(chats: [2], handle: 1, text: nil, date: noon + 3, itemType: 2)
        try fixture.addMessage(chats: [1], handle: 1, text: nil, date: noon + 4)
        try fixture.addMessage(chats: [1], handle: 1, text: "", date: noon + 5)
        try fixture.addMessage(chats: [1], handle: 1, text: "\u{FFFC}", date: noon + 6, hasAttachments: true)
        try fixture.addMessage(
            chats: [1], handle: 1,
            attributedBody: MessagesLibraryFixture.attributedBody("\u{FFFC}"),
            date: noon + 7, hasAttachments: true
        )
        try fixture.addMessage(chats: [1], handle: 1, attributedBody: Data([0xDE, 0xAD, 0xBE, 0xEF]), date: noon + 8)

        let outcome = try connector(fixture).scanReportingSummary(record: newRecord())
        let document = try #require(outcome.result.changedDocuments.first)

        #expect(outcome.result.changedDocuments.count == 1)
        #expect(document.text.hasSuffix("[17:30] +15550100: A real message"))
        #expect(!document.text.contains("Loved"))
        #expect(outcome.summary.skippedReactions == 2)
        #expect(outcome.summary.skippedSystemEvents == 1)
        #expect(outcome.summary.skippedEmpty == 2)
        #expect(outcome.summary.skippedAttachmentOnly == 2)
        #expect(outcome.summary.skippedUndecodable == 1)
        #expect(outcome.summary.messageRows == 9)
        #expect(outcome.summary.eligibleMessages == 4)
        #expect(outcome.summary.rebuiltMessages == 1)
        #expect(outcome.summary.decodedAttributedBodies == 0)

        // The log line reports each reason, and nothing from the messages themselves.
        let line = MessagesConnector.logLine(for: outcome.summary)
        for expected in [
            "Messages scan: rows 9", "eligible 4", "skipped_reactions 2", "skipped_system_events 1",
            "skipped_empty 2", "skipped_attachment_only 2", "skipped_undecodable 1", "documents 1",
            "rebuilt_documents 1", "rebuilt_messages 1", "decoded_attributed_body 0", "elapsed_ms ",
        ] {
            #expect(line.contains(expected), "missing \(expected) in: \(line)")
        }
        for secret in ["real message", "Loved", "+15550100", "Trip planning", directory.lastPathComponent, "/"] {
            #expect(!line.contains(secret), "\(secret) leaked into the log line")
        }
    }

    @Test("A long day is split into numbered parts with stable identifiers")
    func splitsLongDaysIntoParts() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try makeFixture()
        for index in 0..<5 {
            try fixture.addMessage(chats: [1], handle: 1, text: "Message number \(index)", date: noon + Int64(index))
        }

        let documents = try connector(fixture, timeZone: kolkata) { $0.messagesPerDocument = 2 }
            .scanReportingSummary(record: newRecord()).result.changedDocuments
            .sorted { $0.externalID < $1.externalID }

        #expect(documents.map(\.externalID) == [
            "messages:+15550100:2026-08-24:0", "messages:+15550100:2026-08-24:1", "messages:+15550100:2026-08-24:2",
        ])
        #expect(documents.map(\.title) == [
            "Messages with +15550100 on 24 August 2026",
            "Messages with +15550100 on 24 August 2026 (part 2)",
            "Messages with +15550100 on 24 August 2026 (part 3)",
        ])
        #expect(documents.map { $0.metadata["messageCount"] } == ["2", "2", "1"])
        #expect(documents[1].text.contains("Message number 2"))
        #expect(documents[1].text.contains("Message number 3"))
        #expect(!documents[1].text.contains("Message number 4"))
        #expect(documents[2].text.hasPrefix("Conversation: +15550100\n"))
    }

    @Test("A second sync rebuilds nothing; new, edited and deleted messages are reconciled")
    func syncsIncrementally() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try makeFixture()
        try fixture.addMessage(chats: [1], handle: 1, text: "Monday message", date: noon)
        let edited = try fixture.addMessage(chats: [1], handle: 1, text: "Tuesday mesage", date: noon + 86_400)
        try fixture.addMessage(chats: [2], handle: 2, text: "Group message", date: noon)
        let connector = connector(fixture)
        var record = newRecord()

        let first = try connector.scanReportingSummary(record: record).result
        #expect(first.changedDocuments.count == 3)
        record = record.applying(first)

        let second = try connector.scanReportingSummary(record: record)
        #expect(second.result.changedDocuments.isEmpty)
        #expect(Set(second.result.presentExternalIDs) == Set(first.presentExternalIDs))
        #expect(second.result.fingerprints == record.configuration.fileFingerprints)
        #expect(second.summary.conversationDocuments == 3)

        // A new message rebuilds only its conversation day.
        try fixture.addMessage(chats: [1], fromMe: true, text: "Reply on Monday", date: noon + 300)
        let third = try connector.scanReportingSummary(record: record).result
        #expect(third.changedDocuments.map(\.externalID) == ["messages:+15550100:2026-08-24:0"])
        #expect(third.changedDocuments.first?.text.contains("[17:35] Me: Reply on Monday") == true)
        #expect(third.changedDocuments.first?.text.contains("Monday message") == true)
        #expect(Set(third.presentExternalIDs) == Set(first.presentExternalIDs))
        record = record.applying(third)

        // An edit rebuilds the day it belongs to.
        try fixture.execute(
            "UPDATE message SET text = 'Tuesday message', date_edited = \((noon + 90_000 - MessagesLibraryFixture.appleEpochOffset) * 1_000_000_000) WHERE ROWID = \(edited);"
        )
        let fourth = try connector.scanReportingSummary(record: record).result
        #expect(fourth.changedDocuments.map(\.externalID) == ["messages:+15550100:2026-08-25:0"])
        #expect(fourth.changedDocuments.first?.text.contains("Tuesday message") == true)
        record = record.applying(fourth)

        // Deleting a conversation removes its documents; nothing else is rebuilt.
        try fixture.execute("DELETE FROM message WHERE ROWID IN (SELECT message_id FROM chat_message_join WHERE chat_id = 2);")
        let fifth = try connector.scanReportingSummary(record: record).result
        #expect(fifth.changedDocuments.isEmpty)
        #expect(Set(fifth.presentExternalIDs) == ["messages:+15550100:2026-08-24:0", "messages:+15550100:2026-08-25:0"])
        record = record.applying(fifth)

        // Deleting one message from a day rebuilds that day without it.
        try fixture.execute("DELETE FROM message WHERE text = 'Reply on Monday';")
        let sixth = try connector.scanReportingSummary(record: record).result
        #expect(sixth.changedDocuments.map(\.externalID) == ["messages:+15550100:2026-08-24:0"])
        #expect(sixth.changedDocuments.first?.text.contains("Reply on Monday") == false)
    }

    @Test("The day boundary stays in the zone of the first sync")
    func keepsTheFirstSyncsTimeZone() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try makeFixture()
        try fixture.addMessage(chats: [1], handle: 1, text: "Midday message", date: noon)
        // 14 hours ahead of UTC: the only zones where 12:00 UTC is already the next day.
        let kiritimati = try #require(TimeZone(identifier: "Pacific/Kiritimati"))
        var record = newRecord()

        let first = try connector(fixture, timeZone: kiritimati).scanReportingSummary(record: record).result
        #expect(first.changedDocuments.map(\.externalID) == ["messages:+15550100:2026-08-25:0"])
        #expect(first.changedDocuments.first?.metadata["day"] == "2026-08-25")
        #expect(first.changedDocuments.first?.metadata["date"] == "2026-08-24T12:00:00Z")
        // The document says which zone its day and clock times are in.
        #expect(first.changedDocuments.first?.metadata["timeZone"] == "Pacific/Kiritimati")
        #expect(first.changedDocuments.first?.text.contains("times in Pacific/Kiritimati") == true)
        #expect(first.changedDocuments.first?.text.contains("[02:00] +15550100: Midday message") == true)
        record = record.applying(first)

        // Later syncs follow the recorded zone rather than the system zone.
        let second = try connector(fixture, timeZone: nil).scanReportingSummary(record: record).result
        #expect(second.changedDocuments.isEmpty)
        #expect(second.presentExternalIDs == ["messages:+15550100:2026-08-25:0"])
    }

    @Test("A scan that runs out of budget indexes the newest days first and resumes later")
    func resumesAfterBudget() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try makeFixture()
        for day in 0..<4 {
            try fixture.addMessage(chats: [1], handle: 1, text: "Day \(day)", date: noon + Int64(day) * 86_400)
        }
        let connector = connector(fixture, timeZone: kolkata) { $0.maximumRebuiltConversationDaysPerScan = 3 }
        var record = newRecord()

        let first = try connector.scanReportingSummary(record: record)
        #expect(Set(first.result.changedDocuments.map(\.externalID)) == [
            "messages:+15550100:2026-08-27:0", "messages:+15550100:2026-08-26:0", "messages:+15550100:2026-08-25:0",
        ])
        #expect(first.summary.pendingConversationDays == 1)
        // The day not reached yet is listed too, so nothing indexed earlier leaves meanwhile.
        #expect(first.result.presentExternalIDs.count == 4)
        record = record.applying(first.result)

        let second = try connector.scanReportingSummary(record: record)
        #expect(second.result.changedDocuments.map(\.externalID) == ["messages:+15550100:2026-08-24:0"])
        #expect(second.summary.pendingConversationDays == 0)
        #expect(second.result.presentExternalIDs.count == 4)

        // Even with no time left, each scan indexes something.
        let exhausted = try self.connector(fixture, timeZone: kolkata) { $0.scanTimeBudget = .zero }
            .scanReportingSummary(record: newRecord())
        #expect(!exhausted.result.changedDocuments.isEmpty)
    }

    @Test("A very long message is shortened visibly and nothing is left out of its document")
    func truncatesLongMessagesWithoutDroppingAny() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try makeFixture()
        let huge = String(repeating: "long ", count: 2_000)  // 10,000 bytes
        try fixture.addMessage(chats: [1], handle: 1, text: "Short opener", date: noon)
        try fixture.addMessage(chats: [1], handle: 1, text: huge, date: noon + 1)
        try fixture.addMessage(chats: [1], handle: 1, text: String(repeating: "more ", count: 900), date: noon + 2)
        try fixture.addMessage(chats: [1], handle: 1, text: "After the long ones, one", date: noon + 3)
        try fixture.addMessage(chats: [1], handle: 1, text: "After the long ones, two", date: noon + 4)
        try fixture.addMessage(chats: [1], handle: 1, text: "Next part message", date: noon + 5)

        let defaults = MessagesConnector.Options()
        #expect(defaults.maximumMessageTextBytes == 4 * 1024)
        #expect(defaults.maximumRebuiltConversationDaysPerScan == 5_000)
        #expect(defaults.maximumRebuiltTextBytesPerScan == 64 * 1024 * 1024)

        let outcome = try connector(fixture, timeZone: kolkata) { $0.messagesPerDocument = 5 }
            .scanReportingSummary(record: newRecord())
        let documents = outcome.result.changedDocuments.sorted { $0.externalID < $1.externalID }

        #expect(documents.map(\.externalID) == ["messages:+15550100:2026-08-24:0", "messages:+15550100:2026-08-24:1"])
        let first = documents[0]
        let lines = first.text.components(separatedBy: "\n").filter { $0.hasPrefix("[") }
        #expect(lines.count == 5)
        #expect(lines[0].hasSuffix("Short opener"))
        #expect(lines[1].contains(": long long long"))
        #expect(lines[1].hasSuffix(" …[truncated]"))
        #expect(lines[1].utf8.count < 4 * 1024 + 64)
        #expect(lines[2].contains(": more more more"))
        #expect(lines[2].hasSuffix(" …[truncated]"))
        // The messages after the long ones are all still there.
        #expect(lines[3].hasSuffix("After the long ones, one"))
        #expect(lines[4].hasSuffix("After the long ones, two"))
        #expect(first.metadata["messageCount"] == "5")
        #expect(documents[1].text.contains("Next part message"))
        #expect(outcome.summary.truncatedMessages == 2)
        #expect(outcome.summary.rebuiltMessages == 6)
        #expect(MessagesConnector.logLine(for: outcome.summary).contains("truncated_lines 2"))
        #expect(!MessagesConnector.logLine(for: outcome.summary).contains("omitted"))
    }

    @Test("Every message of a long, chatty day is indexed across its parts, with stable identifiers")
    func indexesEveryMessageOfALongDay() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try makeFixture()
        // 130 messages in one day: short ones, long ones near the line limit, a few over it,
        // attributed-body-only ones, and rows the skip rules remove.
        var expected: [String] = []
        for index in 0..<130 {
            let marker = "msg-\(String(format: "%03d", index))"
            let date = noon + Int64(index) * 20
            switch index % 10 {
            case 3:
                let text = marker + " " + String(repeating: "chatty ", count: 500)  // ~3.5 KiB, under the limit
                try fixture.addMessage(chats: [1], handle: 1, text: text, date: date)
            case 6:
                let text = marker + " " + String(repeating: "verylong ", count: 700)  // ~6 KiB, over the limit
                try fixture.addMessage(chats: [1], fromMe: true, text: text, date: date)
            case 8:
                try fixture.addMessage(
                    chats: [1], handle: 1,
                    attributedBody: MessagesLibraryFixture.attributedBody(marker + " from the attributed body"),
                    date: date
                )
            default:
                try fixture.addMessage(chats: [1], handle: 1, fromMe: index % 2 == 0, text: marker + " short", date: date)
            }
            expected.append(marker)
            if index % 13 == 0 {
                // Skipped by rule, and must not disturb anything else.
                try fixture.addMessage(chats: [1], handle: 1, text: "Liked a message", date: date + 1, associatedMessageType: 2_000)
                try fixture.addMessage(chats: [1], handle: 1, text: nil, date: date + 2)
            }
        }
        let connector = connector(fixture)
        var record = newRecord()

        let first = try connector.scanReportingSummary(record: record)
        let documents = first.result.changedDocuments.sorted {
            (Int($0.externalID.split(separator: ":").last ?? "") ?? 0) < (Int($1.externalID.split(separator: ":").last ?? "") ?? 0)
        }
        let expectedIDs = (0..<7).map { "messages:+15550100:2026-08-24:\($0)" }
        #expect(documents.map(\.externalID) == expectedIDs)
        #expect(Set(first.result.presentExternalIDs) == Set(expectedIDs))

        // Every message appears exactly once, in order, across the parts.
        let allLines = documents.flatMap { $0.text.components(separatedBy: "\n").filter { $0.hasPrefix("[") } }
        #expect(allLines.count == 130)
        for (line, marker) in zip(allLines, expected) {
            #expect(line.contains(marker), "\(marker) is missing or out of order")
        }
        let joined = documents.map(\.text).joined(separator: "\n")
        for marker in expected {
            #expect(joined.components(separatedBy: marker).count == 2, "\(marker) should appear exactly once")
        }
        #expect(documents.map { $0.metadata["messageCount"] } == ["20", "20", "20", "20", "20", "20", "10"])
        #expect(first.summary.rebuiltMessages == 130)
        #expect(first.summary.truncatedMessages == 13)
        #expect(first.summary.decodedAttributedBodies == 13)
        #expect(first.summary.skippedReactions == 10)
        #expect(first.summary.skippedEmpty == 10)
        #expect(!joined.contains("Liked a message"))
        // The largest part stays within 20 lines of at most 4 KiB each.
        #expect(documents.allSatisfy { $0.text.utf8.count < 20 * (4 * 1024 + 128) })
        record = record.applying(first.result)

        // Unchanged: nothing rebuilt, same identifiers.
        let second = try connector.scanReportingSummary(record: record)
        #expect(second.result.changedDocuments.isEmpty)
        #expect(Set(second.result.presentExternalIDs) == Set(expectedIDs))

        // One more message at the end of the day: the same identifiers, and the last part gains it.
        try fixture.addMessage(chats: [1], handle: 1, text: "msg-130 late addition", date: noon + 130 * 20)
        let third = try connector.scanReportingSummary(record: record)
        #expect(Set(third.result.presentExternalIDs) == Set(expectedIDs))
        let lastPart = try #require(third.result.changedDocuments.first { $0.externalID == expectedIDs[6] })
        #expect(lastPart.text.contains("msg-130 late addition"))
        #expect(lastPart.metadata["messageCount"] == "11")
        // The earlier parts are rebuilt to identical content, so the index does not replace them.
        for (old, new) in zip(documents.prefix(6), third.result.changedDocuments.sorted { $0.externalID < $1.externalID }.prefix(6)) {
            #expect(old.externalID == new.externalID)
            #expect(old.contentHash == new.contentHash)
        }
    }

    @Test("One scan is bounded by text size, and after a format change the index never shrinks")
    func boundsAScanAndKeepsDocumentsAcrossAFormatChange() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try makeFixture()
        for day in 0..<3 {
            try fixture.addMessage(chats: [1], handle: 1, text: "Day \(day)", date: noon + Int64(day) * 86_400)
        }
        var record = newRecord()

        // A one-byte budget: one batch of conversation days per scan.
        let tiny = connector(fixture, timeZone: kolkata) {
            $0.maximumRebuiltTextBytesPerScan = 1
            $0.maximumRebuiltConversationDaysPerScan = 1
        }
        let first = try tiny.scanReportingSummary(record: record)
        #expect(first.result.changedDocuments.map(\.externalID) == ["messages:+15550100:2026-08-26:0"])
        #expect(first.summary.pendingConversationDays == 2)

        let all = try connector(fixture).scanReportingSummary(record: record).result
        #expect(all.presentExternalIDs.count == 3)
        record = record.applying(all)

        // The same state, as if written by an earlier document format.
        let stored = try #require(record.configuration.fileFingerprints[LibrarySyncState.storageKey])
        record.configuration.fileFingerprints[LibrarySyncState.storageKey] = FileFingerprint(
            byteCount: Int64(MessagesConnector.stateFormatVersion - 1),
            modifiedAt: nil,
            documentExternalIDs: stored.documentExternalIDs
        )
        let budgeted = connector(fixture, timeZone: nil) { $0.maximumRebuiltConversationDaysPerScan = 1 }
        var rebuilt: [String] = []
        for _ in 0..<3 {
            let outcome = try budgeted.scanReportingSummary(record: record)
            #expect(outcome.result.changedDocuments.count == 1)
            #expect(outcome.result.presentExternalIDs.count == 3)
            rebuilt += outcome.result.changedDocuments.map(\.externalID)
            record = record.applying(outcome.result)
        }
        // Newest first, in the zone the first sync recorded.
        #expect(rebuilt == [
            "messages:+15550100:2026-08-26:0", "messages:+15550100:2026-08-25:0", "messages:+15550100:2026-08-24:0",
        ])
        #expect(try budgeted.scanReportingSummary(record: record).result.changedDocuments.isEmpty)
    }

    @Test("A corrupt date value does not stop the sync")
    func survivesCorruptDates() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try makeFixture()
        try fixture.addMessage(chats: [1], handle: 1, text: "Normal message", date: noon)
        let corrupt = try fixture.addMessage(chats: [1], handle: 1, text: "Corrupt minimum", date: noon)
        let huge = try fixture.addMessage(chats: [1], handle: 1, text: "Corrupt maximum", date: noon)
        try fixture.execute("UPDATE message SET date = -9223372036854775808 WHERE ROWID = \(corrupt);")
        try fixture.execute("UPDATE message SET date = 9223372036854775807 WHERE ROWID = \(huge);")

        let outcome = try connector(fixture).scanReportingSummary(record: newRecord())

        #expect(outcome.summary.rebuiltMessages == 3)
        #expect(outcome.result.changedDocuments.contains { $0.text.contains("Normal message") })
        #expect(outcome.result.changedDocuments.contains { $0.text.contains("Corrupt minimum") })
        #expect(outcome.result.changedDocuments.contains { $0.text.contains("Corrupt maximum") })
    }

    @Test("A message joined to two chats is indexed once, and threads with one person are one conversation")
    func deduplicatesAndMergesThreads() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try makeFixture()
        // The SMS thread with the same person as chat 1.
        try fixture.addChat(id: 3, identifier: "+15550100", service: "SMS", handles: [1])
        try fixture.addMessage(chats: [1, 3], handle: 1, text: "Joined to both threads", date: noon)
        try fixture.addMessage(chats: [3], handle: 1, text: "Sent as a text message", date: noon + 60)
        // A message with no chat row is grouped by its handle.
        try fixture.addMessage(chats: [], handle: 2, text: "Orphaned message", date: noon)

        let documents = try connector(fixture).scanReportingSummary(record: newRecord()).result.changedDocuments
        let thread = try #require(documents.first { $0.externalID == "messages:+15550100:2026-08-24:0" })

        #expect(documents.count == 2)
        #expect(thread.text.components(separatedBy: "Joined to both threads").count == 2)
        #expect(thread.text.contains("Sent as a text message"))
        #expect(thread.metadata["messageCount"] == "2")
        let orphan = try #require(documents.first { $0.externalID == "messages:handle:anna@fixture.example:2026-08-24:0" })
        #expect(orphan.title == "Messages with anna@fixture.example on 24 August 2026")
        #expect(orphan.text.contains("[17:30] anna@fixture.example: Orphaned message"))
    }

    @Test("An older database without the newer columns is still read")
    func readsOlderSchema() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let url = directory.appendingPathComponent("chat.db")
        let database = try FixtureSQLiteDatabase(url: url)
        // No attributedBody, item_type, associated_message_type, edit columns or chat tables.
        try database.execute("""
            CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT NOT NULL);
            CREATE TABLE message (ROWID INTEGER PRIMARY KEY, guid TEXT, text TEXT, handle_id INTEGER, date INTEGER, is_from_me INTEGER);
            INSERT INTO handle VALUES (1, '+15550100');
            INSERT INTO message VALUES (1, 'g1', 'From the old schema', 1, \(noon - MessagesLibraryFixture.appleEpochOffset), 0);
            INSERT INTO message VALUES (2, 'g2', NULL, 1, \(noon - MessagesLibraryFixture.appleEpochOffset + 1), 0);
            """)
        database.close()
        var options = MessagesConnector.Options()
        options.timeZone = kolkata

        let outcome = try MessagesConnector(databaseURL: url, options: options).scanReportingSummary(record: newRecord())

        #expect(outcome.result.changedDocuments.map(\.title) == ["Messages with +15550100 on 24 August 2026"])
        #expect(outcome.result.changedDocuments.first?.text.contains("[17:30] +15550100: From the old schema") == true)
        #expect(outcome.summary.skippedEmpty == 1)
    }

    @Test("A busy database is reported as a wait that will be retried")
    func reportsABusyDatabaseCalmly() {
        let error = MessagesConnector.connectorError(for: .locked)
        #expect(error == .sourceUnavailable(
            "The Messages database was busy. Your indexed messages are unchanged and NotchBrain will try again at the next sync."
        ))
        #expect(error.localizedDescription.localizedCaseInsensitiveContains("quit") == false)
        #expect(MessagesConnector.connectorError(for: .unreadable) == .sourceUnavailable("Messages history could not be read."))
    }

    @Test("A missing or unrecognised database is reported, not indexed as empty")
    func reportsUnavailableDatabases() throws {
        defer { LocalLibraryFixture.remove(directory) }
        #expect(throws: ConnectorError.sourceUnavailable("Messages history is unavailable on this Mac.")) {
            try MessagesConnector(databaseURL: directory.appendingPathComponent("missing.db"))
                .scanReportingSummary(record: newRecord())
        }
        let url = directory.appendingPathComponent("other.db")
        let database = try FixtureSQLiteDatabase(url: url)
        try database.execute("CREATE TABLE unrelated (id INTEGER PRIMARY KEY);")
        database.close()
        #expect(throws: ConnectorError.sourceUnavailable("Messages history could not be read.")) {
            try MessagesConnector(databaseURL: url).scanReportingSummary(record: newRecord())
        }
    }

    @Test("Messages indexed before this connector kept state stay searchable until their day is rebuilt")
    func keepsLegacyDocumentsUntilTheirDayIsRebuilt() async throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try makeFixture()
        var rowsByDay: [Int: [Int64]] = [:]
        for day in 0..<4 {
            let date = noon + Int64(day) * 86_400
            rowsByDay[day, default: []].append(try fixture.addMessage(chats: [1], handle: 1, text: "Day \(day)", date: date))
            rowsByDay[day, default: []].append(
                try fixture.addMessage(chats: [1], fromMe: true, text: "Reply \(day)", date: date + 60)
            )
        }

        let database = try NotchBrainDatabase(url: directory.appendingPathComponent("index.sqlite"))
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("sources.json"),
            database: database
        )
        let connector = connector(fixture, timeZone: kolkata) { $0.maximumRebuiltConversationDaysPerScan = 2 }
        let coordinator = LocalSourceCoordinator(repository: repository, connectors: [connector])
        let record = try await coordinator.create(kind: .messages, displayName: "Messages", configuration: .init())

        // The index as the earlier connector left it: one document per message,
        // named by its GUID, and no sync state. One message is gone from Messages.
        let legacyIDs = rowsByDay.values.flatMap { $0 }.map { "message-guid-\($0)" } + ["message-guid-999"]
        let legacy = legacyIDs.map { externalID in
            ConnectorDocument(connectorID: record.id, externalID: externalID, title: "Legacy \(externalID)", text: "Old", sourceLabel: "Messages")
        }
        let seeded = try #require(await repository.record(id: record.id))
        _ = try await repository.commitSourceGeneration(record: seeded, documents: legacy)

        func titles() async -> [String] {
            await repository.documents(for: record.id).map(\.title).sorted()
        }
        let olderDays = (rowsByDay[0]! + rowsByDay[1]!).map { "Legacy message-guid-\($0)" }

        // The two newest days are rebuilt; the messages of the two older days keep their old documents.
        let first = try await coordinator.sync(id: record.id)
        #expect(first.status == .ready)
        #expect(await titles() == (olderDays + [
            "Messages with +15550100 on 26 August 2026", "Messages with +15550100 on 27 August 2026",
        ]).sorted())

        // Once every day is rebuilt, no old document is left.
        let second = try await coordinator.sync(id: record.id)
        #expect(second.documentCount == 4)
        #expect(await titles() == (0..<4).map { "Messages with +15550100 on \(24 + $0) August 2026" })
        let stored = try #require(await repository.record(id: record.id))
        let state = LibrarySyncState(
            fileFingerprints: stored.configuration.fileFingerprints,
            formatVersion: MessagesConnector.stateFormatVersion
        )
        #expect(state.attributes[MessagesConnector.legacyBackfillAttribute] == nil)
    }

    @Test("Conversation documents reach the committed index with dates, and later syncs keep them")
    func coordinatorCommitsConversationDocuments() async throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try makeFixture()
        try fixture.addMessage(chats: [1], handle: 1, text: "First day", date: noon)
        try fixture.addMessage(
            chats: [1], handle: 1,
            attributedBody: MessagesLibraryFixture.attributedBody("Second day, attributed body only"),
            date: noon + 86_400
        )
        try fixture.addMessage(chats: [2], handle: 2, text: "Group day", date: noon)

        let database = try NotchBrainDatabase(url: directory.appendingPathComponent("index.sqlite"))
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("sources.json"),
            database: database
        )
        let coordinator = LocalSourceCoordinator(repository: repository, connectors: [connector(fixture)])
        let record = try await coordinator.create(kind: .messages, displayName: "Messages", configuration: .init())

        let first = try await coordinator.sync(id: record.id)
        #expect(first.status == .ready)
        #expect(first.documentCount == 3)
        let documents = await repository.documents(for: record.id)
        #expect(documents.allSatisfy { $0.createdAt != nil && $0.modifiedAt != nil })
        #expect(documents.contains { $0.text.contains("Second day, attributed body only") })

        try fixture.execute("DELETE FROM message WHERE ROWID IN (SELECT message_id FROM chat_message_join WHERE chat_id = 2);")
        let second = try await coordinator.sync(id: record.id)
        #expect(second.documentCount == 2)
        #expect(await repository.verifiedIndexHealth(for: record.id)?.documentCount == 2)
        let remaining = await repository.documents(for: record.id).map(\.title).sorted()
        #expect(remaining == [
            "Messages with +15550100 on 24 August 2026", "Messages with +15550100 on 25 August 2026",
        ])
    }
}

final class LibraryProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [SyncProgress] = []

    var recorded: [SyncProgress] { lock.withLock { values } }
    func record(_ progress: SyncProgress) { lock.withLock { values.append(progress) } }
}

import Foundation
import Testing
@testable import NotchBrain

@Suite("Apple Mail local store connector")
struct AppleMailLocalStoreConnectorTests {
    private let directory: URL
    private let kolkata: TimeZone

    init() throws {
        directory = try LocalLibraryFixture.temporaryDirectory()
        kolkata = try #require(TimeZone(identifier: "Asia/Kolkata"))
    }

    private func connector(
        _ fixture: MailStoreFixture,
        configure: (inout AppleMailLocalStoreConnector.Options) -> Void = { _ in }
    ) -> AppleMailLocalStoreConnector {
        var options = AppleMailLocalStoreConnector.Options()
        options.timeZone = kolkata
        configure(&options)
        let databaseURL = fixture.databaseURL
        return AppleMailLocalStoreConnector(
            databaseLocator: { databaseURL },
            options: options,
            sqliteOptions: LocalSQLiteAccess.Options(
                busyTimeoutMilliseconds: 50,
                snapshotParentDirectory: directory.appendingPathComponent("snapshots", isDirectory: true)
            )
        )
    }

    private func newRecord() -> ConnectorRecord {
        ConnectorRecord(kind: .appleMail, displayName: "Apple Mail", configuration: .init())
    }

    @Test("Sender, recipients, subject, dates and the full body come from the current Mail schema")
    func indexesFullMessageFromCurrentSchema() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory)
        try fixture.addMailbox(id: 1, path: "INBOX")
        // `sender_addresses` is empty, as it mostly is in a real store: the
        // sender must come from `addresses` through `messages.sender`.
        try fixture.addMessage(rowID: 1, subject: "Earlier note", sender: .init("other@fixture.example", "Other Person"))
        try fixture.addMessage(
            rowID: 204_307,
            subject: "Launch review notes",
            subjectPrefix: "Re: ",
            sender: .init("anna@fixture.example", "Anna Example"),
            to: [.init("reader@fixture.example", "Reader Person"), .init("team@fixture.example")],
            cc: [.init("lead@fixture.example", "Lead Person")],
            summary: "Short preview that must not replace the body",
            received: 1_787_572_809,
            sent: 1_787_572_700,
            messageIDHeader: "<launch-review@fixture.example>"
        )
        let paragraphs = (1...40).map { "Paragraph \($0): the launch review covered milestone \($0) in detail and assigned an owner." }
        try fixture.writeMessageFile(
            rowID: 204_307,
            message: MailStoreFixture.plainMessage(body: paragraphs.joined(separator: "\n\n"))
        )

        let outcome = try connector(fixture).scanReportingSummary(record: newRecord())
        let document = try #require(outcome.result.changedDocuments.first { $0.title == "Re: Launch review notes" })

        #expect(document.externalID == "<launch-review@fixture.example>")
        #expect(document.sourceLabel == "Apple Mail")
        #expect(document.text.contains("Subject: Re: Launch review notes"))
        #expect(document.text.contains("From: Anna Example <anna@fixture.example>"))
        #expect(document.text.contains("To: Reader Person <reader@fixture.example>, team@fixture.example"))
        #expect(document.text.contains("Cc: Lead Person <lead@fixture.example>"))
        #expect(document.text.contains("Date: Monday, 24 August 2026 17:30 (2026-08-24T17:30:09+05:30)"))
        #expect(document.text.contains("Mailbox: Inbox"))
        #expect(document.text.contains(paragraphs[0]))
        #expect(document.text.contains(paragraphs[39]))
        #expect(!document.text.contains("Short preview"))
        #expect(!document.text.contains("plist"))

        #expect(document.metadata["sender"] == "anna@fixture.example")
        #expect(document.metadata["senderName"] == "Anna Example")
        #expect(document.metadata["mailbox"] == "Inbox")
        #expect(document.metadata["mailboxKind"] == "inbox")
        #expect(document.metadata["messageID"] == "<launch-review@fixture.example>")
        #expect(document.metadata["content"] == "full")
        // Metadata dates are UTC instants in one fixed format, comparable as text.
        #expect(document.metadata["date"] == "2026-08-24T12:00:09Z")
        #expect(document.metadata["sentDate"] == "2026-08-24T11:58:20Z")
        #expect(document.modifiedAt == Date(timeIntervalSince1970: 1_787_572_809))
        #expect(document.createdAt == Date(timeIntervalSince1970: 1_787_572_700))
        #expect(try Date(#require(document.metadata["date"]), strategy: .iso8601) == document.modifiedAt)

        // A real body now spans several retrieval chunks.
        let chunks = DocumentChunker().chunks(
            for: StoredDocument(
                sourceID: document.connectorID,
                externalID: document.externalID,
                title: document.title,
                text: document.text,
                sourceLabel: document.sourceLabel
            )
        )
        #expect(chunks.count >= 3)

        #expect(outcome.summary.eligibleMessages == 2)
        #expect(outcome.summary.fullBodies == 1)
        #expect(outcome.summary.headersOnly == 1)
        #expect(Set(outcome.result.presentExternalIDs) == ["<launch-review@fixture.example>", "mail-row-1"])
    }

    @Test("Trash, Junk and Drafts are left out and the mailbox name is recorded")
    func appliesMailboxPolicy() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory)
        let mailboxes: [(Int64, String)] = [
            (1, "INBOX"), (2, "Sent Messages"), (3, "Archive"), (4, "Projects/Receipts"),
            (5, "[Gmail]/Trash"), (6, "Deleted Messages"), (7, "Junk"), (8, "[Gmail]/Spam"),
            (9, "Drafts"), (10, "Trash/Old"), (11, "[Gmail]/All Mail"), (12, "deleted items"),
        ]
        for (id, path) in mailboxes {
            try fixture.addMailbox(id: id, path: path)
            try fixture.addMessage(rowID: id * 10, mailbox: id, subject: "In \(path)", summary: "Preview \(id)")
        }
        try fixture.addMessage(rowID: 500, mailbox: 1, subject: "Flagged deleted", summary: "Gone", deleted: true)

        let outcome = try connector(fixture).scanReportingSummary(record: newRecord())
        let documents = outcome.result.changedDocuments
        let byTitle = Dictionary(uniqueKeysWithValues: documents.map { ($0.title, $0) })

        #expect(Set(byTitle.keys) == [
            "In INBOX", "In Sent Messages", "In Archive", "In Projects/Receipts", "In [Gmail]/All Mail",
        ])
        #expect(byTitle["In INBOX"]?.metadata["mailbox"] == "Inbox")
        #expect(byTitle["In Sent Messages"]?.metadata["mailboxKind"] == "sent")
        #expect(byTitle["In Archive"]?.metadata["mailboxKind"] == "archive")
        #expect(byTitle["In Projects/Receipts"]?.metadata["mailbox"] == "Receipts")
        #expect(byTitle["In Projects/Receipts"]?.metadata["mailboxKind"] == "user")
        #expect(byTitle["In [Gmail]/All Mail"]?.metadata["mailbox"] == "All Mail")
        #expect(outcome.summary.skippedExcludedMailboxes == 7)
        #expect(outcome.summary.eligibleMessages == 5)
        #expect(Set(outcome.result.presentExternalIDs) == Set(documents.map(\.externalID)))
    }

    @Test("Mailbox URLs are classified case-insensitively")
    func classifiesMailboxes() {
        let cases: [(String, MailMailbox.Kind)] = [
            ("imap://account/INBOX", .inbox),
            ("imap://account/Inbox/Receipts", .user),
            ("imap://account/%5BGmail%5D/Sent%20Mail", .sent),
            ("ews://account/Sent%20Items", .sent),
            ("imap://account/%5BGmail%5D/All%20Mail", .archive),
            ("imap://account/TRASH", .trash),
            ("imap://account/%5BGmail%5D/Bin", .trash),
            ("ews://account/Deleted%20Items/Old", .trash),
            ("imap://account/Junk%20E-mail", .junk),
            ("imap://account/SPAM", .junk),
            ("imap://account/drafts", .drafts),
            ("local://account/Deleted%20scenes", .user),
            ("", .user),
        ]
        for (url, kind) in cases {
            #expect(MailMailbox(url: url).kind == kind, "\(url)")
        }
        let nested = MailMailbox(url: "imap://ACCOUNT-ID/%5BGmail%5D/All%20Mail")
        #expect(nested.account == "ACCOUNT-ID")
        #expect(nested.pathComponents == ["[Gmail]", "All Mail"])
        #expect(nested.name == "All Mail")
    }

    @Test("A missing message file falls back to the preview, and a partial file is used")
    func fallsBackWhenTheBodyIsNotStored() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory)
        try fixture.addMailbox(id: 1, path: "INBOX")
        try fixture.addMessage(rowID: 10, subject: "Preview only", summary: "Mail kept only this preview line.", received: 1_700_000_300)
        try fixture.addMessage(rowID: 11, subject: "Partial download", summary: "Preview of partial", received: 1_700_000_200)
        try fixture.addMessage(rowID: 12, subject: "Nothing stored", received: 1_700_000_100)
        try fixture.writeMessageFile(
            rowID: 11,
            message: MailStoreFixture.plainMessage(body: "Text of the partially downloaded message."),
            partial: true
        )

        let outcome = try connector(fixture).scanReportingSummary(record: newRecord())
        let byTitle = Dictionary(uniqueKeysWithValues: outcome.result.changedDocuments.map { ($0.title, $0) })

        #expect(byTitle["Preview only"]?.text.contains("Mail kept only this preview line.") == true)
        #expect(byTitle["Preview only"]?.metadata["content"] == "preview")
        #expect(byTitle["Partial download"]?.text.contains("Text of the partially downloaded message.") == true)
        #expect(byTitle["Partial download"]?.text.contains("Preview of partial") == false)
        #expect(byTitle["Partial download"]?.metadata["content"] == "partial")
        #expect(byTitle["Nothing stored"]?.text.contains("No message text is stored on this Mac") == true)
        #expect(byTitle["Nothing stored"]?.metadata["content"] == "headers")
        #expect(byTitle["Nothing stored"]?.text.contains("From: Unknown sender") == true)
        #expect(outcome.summary.previewOnly == 1)
        #expect(outcome.summary.partialBodies == 1)
        #expect(outcome.summary.headersOnly == 1)
        #expect(outcome.result.changedDocuments.map(\.title) == ["Preview only", "Partial download", "Nothing stored"])
    }

    @Test("The cap keeps the newest messages by date, whatever their row order")
    func keepsNewestWithinTheCap() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory)
        try fixture.addMailbox(id: 1, path: "INBOX")
        // The highest ROWID is the oldest message, as after an account re-download.
        try fixture.addMessage(rowID: 1, subject: "Newest", summary: "a", received: 1_700_000_300)
        try fixture.addMessage(rowID: 2, subject: "Middle", summary: "b", received: 1_700_000_200)
        try fixture.addMessage(rowID: 3, subject: "Oldest", summary: "c", received: 1_700_000_100)

        let outcome = try connector(fixture) { $0.messageLimit = 2 }.scanReportingSummary(record: newRecord())

        #expect(outcome.result.changedDocuments.map(\.title) == ["Newest", "Middle"])
        #expect(outcome.summary.skippedBeyondLimit == 1)
    }

    @Test("A second sync rebuilds nothing; new, trashed and newly downloaded mail are reconciled")
    func syncsIncrementally() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory)
        try fixture.addMailbox(id: 1, path: "INBOX")
        try fixture.addMailbox(id: 2, path: "Trash")
        try fixture.addMessage(rowID: 1, subject: "First", summary: "First preview", received: 1_700_000_100)
        try fixture.addMessage(rowID: 2, subject: "Second", summary: "Second preview", received: 1_700_000_200)
        let firstFile = try fixture.writeMessageFile(rowID: 1, message: MailStoreFixture.plainMessage(body: "First body."))
        let connector = connector(fixture)
        var record = newRecord()

        let first = try connector.scanReportingSummary(record: record).result
        #expect(first.changedDocuments.count == 2)
        record = record.applying(first)

        // Nothing changed: no documents, and message files are not read again.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: firstFile.path)
        let second = try connector.scanReportingSummary(record: record)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: firstFile.path)
        #expect(second.result.changedDocuments.isEmpty)
        #expect(Set(second.result.presentExternalIDs) == ["mail-row-1", "mail-row-2"])
        #expect(second.result.fingerprints == record.configuration.fileFingerprints)
        #expect(second.summary.rebuiltMessages == 0)

        // New mail rebuilds only itself.
        try fixture.addMessage(rowID: 3, subject: "Third", summary: "Third preview", received: 1_700_000_300)
        let third = try connector.scanReportingSummary(record: record).result
        #expect(third.changedDocuments.map(\.title) == ["Third"])
        #expect(Set(third.presentExternalIDs) == ["mail-row-1", "mail-row-2", "mail-row-3"])
        record = record.applying(third)

        // A body that arrives later replaces the preview.
        try fixture.writeMessageFile(rowID: 2, message: MailStoreFixture.plainMessage(body: "Second body, downloaded later."))
        let fourth = try connector.scanReportingSummary(record: record).result
        #expect(fourth.changedDocuments.map(\.title) == ["Second"])
        #expect(fourth.changedDocuments.first?.text.contains("Second body, downloaded later.") == true)
        #expect(fourth.changedDocuments.first?.metadata["content"] == "full")
        record = record.applying(fourth)

        // Moving a message to Trash removes it from the index without rebuilding anything.
        try fixture.execute("UPDATE messages SET mailbox = 2 WHERE ROWID = 1;")
        let fifth = try connector.scanReportingSummary(record: record).result
        #expect(fifth.changedDocuments.isEmpty)
        #expect(Set(fifth.presentExternalIDs) == ["mail-row-2", "mail-row-3"])
        record = record.applying(fifth)

        // A changed envelope (moved between indexed mailboxes) rebuilds the document.
        try fixture.addMailbox(id: 3, path: "Archive")
        try fixture.execute("UPDATE messages SET mailbox = 3 WHERE ROWID = 3;")
        let sixth = try connector.scanReportingSummary(record: record).result
        #expect(sixth.changedDocuments.map(\.title) == ["Third"])
        #expect(sixth.changedDocuments.first?.metadata["mailbox"] == "Archive")
    }

    @Test("A scan that runs out of budget indexes the newest mail first and resumes later")
    func resumesAfterBudget() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory)
        try fixture.addMailbox(id: 1, path: "INBOX")
        for index in 1...5 {
            try fixture.addMessage(rowID: Int64(index), subject: "Message \(index)", summary: "p", received: 1_700_000_000 + Int64(index))
        }
        let connector = connector(fixture) { $0.maximumRebuiltMessagesPerScan = 2 }
        var record = newRecord()

        let first = try connector.scanReportingSummary(record: record)
        #expect(first.result.changedDocuments.map(\.title) == ["Message 5", "Message 4"])
        #expect(first.summary.pendingMessages == 3)
        #expect(first.result.presentExternalIDs.count == 2)
        record = record.applying(first.result)

        let second = try connector.scanReportingSummary(record: record)
        #expect(second.result.changedDocuments.map(\.title) == ["Message 3", "Message 2"])
        #expect(second.result.presentExternalIDs.count == 4)
        record = record.applying(second.result)

        let third = try connector.scanReportingSummary(record: record)
        #expect(third.result.changedDocuments.map(\.title) == ["Message 1"])
        #expect(third.summary.pendingMessages == 0)
        #expect(third.result.presentExternalIDs.count == 5)
    }

    @Test("An exhausted time budget still makes progress")
    func timeBudgetAlwaysIndexesSomething() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory)
        try fixture.addMailbox(id: 1, path: "INBOX")
        for index in 1...3 {
            try fixture.addMessage(rowID: Int64(index), subject: "Message \(index)", summary: "p", received: 1_700_000_000 + Int64(index))
        }

        let outcome = try connector(fixture) { $0.scanTimeBudget = .zero }.scanReportingSummary(record: newRecord())

        #expect(outcome.result.changedDocuments.map(\.title) == ["Message 3"])
        #expect(outcome.summary.pendingMessages == 2)
    }

    @Test("Copies of one message in several mailboxes become one document")
    func mergesCopiesOfOneMessage() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory)
        try fixture.addMailbox(id: 1, path: "[Gmail]/All Mail")
        try fixture.addMailbox(id: 2, path: "INBOX")
        try fixture.addMessage(rowID: 1_500, mailbox: 1, subject: "Shared", messageIDHeader: "<shared@fixture.example>")
        try fixture.addMessage(rowID: 1_501, mailbox: 2, subject: "Shared", messageIDHeader: "<shared@fixture.example>")
        try fixture.addMessage(rowID: 1_502, mailbox: 2, subject: "Shared", messageIDHeader: "<different@fixture.example>")
        // Only the All Mail copy has a message file.
        try fixture.writeMessageFile(
            rowID: 1_500,
            mailboxPath: "[Gmail]/All Mail",
            message: MailStoreFixture.plainMessage(body: "Body stored once, under All Mail.")
        )

        let documents = try connector(fixture).scanReportingSummary(record: newRecord()).result.changedDocuments
        let shared = try #require(documents.first { $0.externalID == "<shared@fixture.example>" })

        #expect(documents.count == 2)
        #expect(shared.metadata["mailbox"] == "Inbox")
        #expect(shared.text.contains("Body stored once, under All Mail."))
    }

    @Test("A store without the optional tables still indexes what it has")
    func degradesWithoutOptionalTables() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory, schema: .minimal)
        try fixture.addMessage(rowID: 7, subject: "Minimal schema", sender: .init("anna@fixture.example", "Anna Example"), received: 1_700_000_000)

        let outcome = try connector(fixture).scanReportingSummary(record: newRecord())
        let document = try #require(outcome.result.changedDocuments.first)

        #expect(outcome.result.changedDocuments.count == 1)
        #expect(document.title == "Minimal schema")
        #expect(document.externalID == "mail-row-7")
        #expect(document.text.contains("From: Anna Example <anna@fixture.example>"))
        #expect(!document.text.contains("To:"))
        #expect(document.metadata["mailbox"] == "Mailbox")
        #expect(document.metadata["content"] == "headers")
        #expect(document.modifiedAt == Date(timeIntervalSince1970: 1_700_000_000))
        #expect(outcome.summary.skippedExcludedMailboxes == 0)
    }

    @Test("A schema whose sender column references sender groups resolves the address through them")
    func followsSenderGroupForeignKey() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory, schema: .senderGroups)
        try fixture.addMailbox(id: 1, path: "INBOX")
        try fixture.addMailbox(id: 2, path: "Junk")
        try fixture.addMessage(rowID: 1, mailbox: 1, subject: "Grouped sender", sender: .init("anna@fixture.example", "Anna Example"))
        try fixture.addMessage(rowID: 2, mailbox: 2, subject: "Junk mail", sender: .init("spam@fixture.example"))

        let documents = try connector(fixture).scanReportingSummary(record: newRecord()).result.changedDocuments

        #expect(documents.map(\.title) == ["Grouped sender"])
        #expect(documents.first?.metadata["sender"] == "anna@fixture.example")
    }

    @Test("When the index has no sender or recipients the message headers fill them in")
    func usesMessageHeadersWhenTheIndexHasNone() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory)
        try fixture.addMailbox(id: 1, path: "INBOX")
        try fixture.addMessage(rowID: 4, subject: "Header fallback")
        try fixture.writeMessageFile(rowID: 4, message: MailStoreFixture.plainMessage(body: "Body."))

        let document = try #require(try connector(fixture).scanReportingSummary(record: newRecord()).result.changedDocuments.first)

        #expect(document.text.contains("From: Fixture Sender <sender@fixture.example>"))
        #expect(document.text.contains("To: reader@fixture.example"))
        #expect(document.metadata["sender"] == "sender@fixture.example")
    }

    @Test("A message file macOS refuses to read reports the source as needing permission")
    func deniedMessageFileIsAPermissionError() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory)
        try fixture.addMailbox(id: 1, path: "INBOX")
        try fixture.addMessage(rowID: 1, subject: "Denied", summary: "Preview")
        let file = try fixture.writeMessageFile(rowID: 1, message: MailStoreFixture.plainMessage(body: "Body."))
        try LocalLibraryFixture.revokeAccess(to: file)

        #expect(throws: ConnectorError.permissionDenied(
            "NotchBrain needs Full Disk Access to read Apple Mail. Enable it in System Settings, then reauthorize."
        )) {
            try connector(fixture).scanReportingSummary(record: newRecord())
        }
    }

    @Test("A mailbox folder macOS refuses to list reports the source as needing permission")
    func deniedMailboxFolderIsAPermissionError() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory)
        try fixture.addMailbox(id: 1, path: "INBOX")
        try fixture.addMessage(rowID: 1, subject: "Denied", summary: "Preview")
        try fixture.writeMessageFile(rowID: 1, message: MailStoreFixture.plainMessage(body: "Body."))
        try LocalLibraryFixture.revokeAccess(to: fixture.mailboxFolder(path: "INBOX"))

        #expect(throws: ConnectorError.permissionDenied(
            "NotchBrain needs Full Disk Access to read Apple Mail. Enable it in System Settings, then reauthorize."
        )) {
            try connector(fixture).scanReportingSummary(record: newRecord())
        }
    }

    @Test("An unreadable Envelope Index is a permission error and a missing store is unavailable")
    func reportsStoreLevelFailures() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory)
        try fixture.addMailbox(id: 1, path: "INBOX")
        try fixture.addMessage(rowID: 1, subject: "Denied", summary: "Preview")
        try LocalLibraryFixture.revokeAccess(to: fixture.databaseURL)

        #expect(throws: ConnectorError.permissionDenied(
            "NotchBrain needs Full Disk Access to read Apple Mail. Enable it in System Settings, then reauthorize."
        )) {
            try connector(fixture).scanReportingSummary(record: newRecord())
        }
        #expect(throws: ConnectorError.sourceUnavailable("Apple Mail’s local index is unavailable on this Mac.")) {
            try AppleMailLocalStoreConnector(databaseLocator: { nil }).scanReportingSummary(record: newRecord())
        }
    }

    @Test("A busy Envelope Index is reported as a wait that will be retried")
    func reportsABusyDatabaseCalmly() {
        let error = AppleMailLocalStoreConnector.connectorError(for: .locked)
        #expect(error == .sourceUnavailable(
            "Apple Mail’s database was busy. Your indexed mail is unchanged and NotchBrain will try again at the next sync."
        ))
        #expect(error.localizedDescription.localizedCaseInsensitiveContains("quit") == false)
        // Other failures keep their specific wording.
        #expect(AppleMailLocalStoreConnector.connectorError(for: .unreadable) == .sourceUnavailable("Apple Mail could not be read."))
    }

    @Test("A database that is not an Envelope Index is reported, not indexed as empty")
    func rejectsUnknownDatabase() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let url = directory.appendingPathComponent("Envelope Index")
        let database = try FixtureSQLiteDatabase(url: url)
        try database.execute("CREATE TABLE unrelated (id INTEGER PRIMARY KEY);")
        database.close()

        #expect(throws: ConnectorError.sourceUnavailable("Apple Mail could not be read.")) {
            try AppleMailLocalStoreConnector(databaseLocator: { url }).scanReportingSummary(record: newRecord())
        }
    }

    @Test("Message files are found by mailbox and row, in either digit-folder order")
    func locatesMessageFiles() throws {
        defer { LocalLibraryFixture.remove(directory) }
        #expect(MailMessageFileLocator.digitFolders(for: 999) == [[]])
        #expect(MailMessageFileLocator.digitFolders(for: 204_307) == [["4", "0", "2"], ["2", "0", "4"]])
        #expect(MailMessageFileLocator.digitFolders(for: 7_123) == [["7"]])

        let fixture = try MailStoreFixture(directory: directory)
        let nested = MailMailbox(url: MailStoreFixture.mailboxURL("[Gmail]/All Mail"))
        let written = try fixture.writeMessageFile(
            rowID: 204_307,
            mailboxPath: "[Gmail]/All Mail",
            message: MailStoreFixture.plainMessage(body: "x")
        )
        var locator = MailMessageFileLocator(rootURL: fixture.rootURL)

        let found = try #require(try locator.file(mailbox: nested, rowID: 204_307))
        #expect(found.url.standardizedFileURL == written.standardizedFileURL)
        #expect(found.url.path.hasSuffix("All Mail.mbox/\(MailStoreFixture.store)/Data/4/0/2/Messages/204307.emlx"))
        #expect(!found.isPartial)
        #expect(try locator.file(mailbox: nested, rowID: 204_308) == nil)
        #expect(try locator.file(mailbox: MailMailbox(url: MailStoreFixture.mailboxURL("Missing")), rowID: 1) == nil)
        // A mailbox name can never walk out of the Mail store.
        #expect(try locator.file(mailbox: MailMailbox(url: "imap://\(MailStoreFixture.account)/..%2F..%2Fsecret"), rowID: 1) == nil)
        #expect(try locator.file(mailbox: MailMailbox(url: "imap://../INBOX"), rowID: 1) == nil)
    }

    @Test("Trashed mail leaves the committed index through the coordinator")
    func coordinatorReconcilesRemovedMail() async throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory)
        try fixture.addMailbox(id: 1, path: "INBOX")
        try fixture.addMailbox(id: 2, path: "Trash")
        try fixture.addMessage(rowID: 1, subject: "Keep one", summary: "Preview one", received: 1_700_000_100)
        try fixture.addMessage(rowID: 2, subject: "Keep two", summary: "Preview two", received: 1_700_000_200)
        try fixture.addMessage(rowID: 3, subject: "Will be trashed", summary: "Preview three", received: 1_700_000_300)
        try fixture.addMessage(rowID: 4, mailbox: 2, subject: "Already trashed", summary: "Preview four")

        let database = try NotchBrainDatabase(url: directory.appendingPathComponent("index.sqlite"))
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("sources.json"),
            database: database
        )
        let coordinator = LocalSourceCoordinator(repository: repository, connectors: [connector(fixture)])
        let record = try await coordinator.create(kind: .appleMail, displayName: "Apple Mail", configuration: .init())

        let first = try await coordinator.sync(id: record.id)
        #expect(first.status == .ready)
        #expect(first.documentCount == 3)
        #expect(await repository.verifiedIndexHealth(for: record.id)?.documentCount == 3)

        try fixture.execute("UPDATE messages SET mailbox = 2 WHERE ROWID = 3;")
        let second = try await coordinator.sync(id: record.id)

        #expect(second.documentCount == 2)
        let titles = await repository.documents(for: record.id).map(\.title).sorted()
        #expect(titles == ["Keep one", "Keep two"])
        #expect(await repository.verifiedIndexHealth(for: record.id)?.documentCount == 2)
        let dated = await repository.documents(for: record.id)
        #expect(dated.allSatisfy { $0.modifiedAt != nil && $0.createdAt != nil })
    }
}

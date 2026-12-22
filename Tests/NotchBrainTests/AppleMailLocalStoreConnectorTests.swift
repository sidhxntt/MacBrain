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

    @Test("Junk and Drafts are left out; Trash is indexed and labelled; the mailbox name is recorded")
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
            "In [Gmail]/Trash", "In Deleted Messages", "In Trash/Old", "In deleted items",
        ])
        #expect(byTitle["In INBOX"]?.metadata["mailbox"] == "Inbox")
        #expect(byTitle["In INBOX"]?.text.contains("Mailbox: Inbox\n") == true)
        #expect(byTitle["In Sent Messages"]?.metadata["mailboxKind"] == "sent")
        #expect(byTitle["In Archive"]?.metadata["mailboxKind"] == "archive")
        #expect(byTitle["In Projects/Receipts"]?.metadata["mailbox"] == "Receipts")
        #expect(byTitle["In Projects/Receipts"]?.metadata["mailboxKind"] == "user")
        #expect(byTitle["In [Gmail]/All Mail"]?.metadata["mailbox"] == "All Mail")
        #expect(byTitle["In [Gmail]/All Mail"]?.metadata["mailboxKind"] == "archive")

        // Trash is indexed, and both the metadata and the text say where the mail is.
        for title in ["In [Gmail]/Trash", "In Deleted Messages", "In Trash/Old", "In deleted items"] {
            #expect(byTitle[title]?.metadata["mailboxKind"] == "trash", "\(title)")
            #expect(byTitle[title]?.text.contains("(this email is in the Trash)") == true, "\(title)")
        }
        #expect(byTitle["In [Gmail]/Trash"]?.metadata["mailbox"] == "Trash")
        #expect(byTitle["In [Gmail]/Trash"]?.text.contains("Mailbox: Trash (this email is in the Trash)") == true)
        #expect(byTitle["In INBOX"]?.text.contains("in the Trash") == false)

        #expect(outcome.summary.envelopeRows == 13)
        #expect(outcome.summary.excludedDeletedFlag == 1)
        #expect(outcome.summary.excludedByMailboxKind == [.junk: 2, .drafts: 1])
        #expect(outcome.summary.skippedExcludedMailboxes == 3)
        #expect(outcome.summary.rowsByMailboxKind[.trash] == 4)
        #expect(outcome.summary.rowsByMailboxKind[.inbox] == 1)
        #expect(outcome.summary.eligibleMessages == 9)
        #expect(outcome.summary.indexedMessages == 9)
        #expect(Set(outcome.result.presentExternalIDs) == Set(documents.map(\.externalID)))
    }

    @Test("The mailbox policy is one value: excluding Trash is a one-line change")
    func mailboxPolicyIsConfigurable() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory)
        try fixture.addMailbox(id: 1, path: "INBOX")
        try fixture.addMailbox(id: 2, path: "Trash")
        try fixture.addMailbox(id: 3, path: "Drafts")
        try fixture.addMessage(rowID: 1, mailbox: 1, subject: "Kept", summary: "a")
        try fixture.addMessage(rowID: 2, mailbox: 2, subject: "Trashed", summary: "b")
        try fixture.addMessage(rowID: 3, mailbox: 3, subject: "Draft", summary: "c")

        #expect(MailboxPolicy.standard.excludedKinds == [.junk, .drafts])
        let strict = try connector(fixture) { $0.mailboxPolicy = MailboxPolicy(excludedKinds: [.trash, .junk, .drafts]) }
            .scanReportingSummary(record: newRecord())
        #expect(strict.result.changedDocuments.map(\.title) == ["Kept"])
        #expect(strict.summary.excludedByMailboxKind == [.trash: 1, .drafts: 1])

        let everything = try connector(fixture) { $0.mailboxPolicy = MailboxPolicy(excludedKinds: []) }
            .scanReportingSummary(record: newRecord())
        #expect(Set(everything.result.changedDocuments.map(\.title)) == ["Kept", "Trashed", "Draft"])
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
            // The special-use folders of the common providers.
            ("imap://account/%5BGmail%5D/Trash", .trash),
            ("imap://account/Deleted%20Messages", .trash),
            ("ews://account/Deleted%20Items", .trash),
            ("imap://account/Bin", .trash),
            ("imap://account/%5BGmail%5D/Spam", .junk),
            ("ews://account/Junk%20E-mail", .junk),
            ("imap://account/Bulk%20Mail", .junk),
            ("imap://account/Junk", .junk),
            ("imap://account/Drafts", .drafts),
            ("imap://account/%5BGmail%5D/Drafts", .drafts),
            ("imap://account/%5BGmail%5D/Sent%20Mail", .sent),
            ("imap://account/Sent%20Messages", .sent),
            ("imap://account/%5BGoogle%20Mail%5D/All%20Mail", .archive),
            ("imap://account/%5BGmail%5D/Important", .user),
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
        // Headers only: no placeholder sentence is put into the indexed text.
        #expect(byTitle["Nothing stored"]?.text.hasSuffix("Mailbox: Inbox") == true)
        #expect(byTitle["Nothing stored"]?.text.contains("No message text") == false)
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

    @Test("A second sync rebuilds nothing; new, moved, junked and newly downloaded mail are reconciled")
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

        // Moving a message to Trash keeps it, relabelled.
        try fixture.execute("UPDATE messages SET mailbox = 2 WHERE ROWID = 1;")
        let fifth = try connector.scanReportingSummary(record: record).result
        #expect(fifth.changedDocuments.map(\.title) == ["First"])
        #expect(fifth.changedDocuments.first?.metadata["mailboxKind"] == "trash")
        #expect(fifth.changedDocuments.first?.text.contains("(this email is in the Trash)") == true)
        #expect(Set(fifth.presentExternalIDs) == ["mail-row-1", "mail-row-2", "mail-row-3"])
        record = record.applying(fifth)

        // Moving it on to Junk removes it from the index without rebuilding anything.
        try fixture.addMailbox(id: 4, path: "Junk")
        try fixture.execute("UPDATE messages SET mailbox = 4 WHERE ROWID = 1;")
        let sixth = try connector.scanReportingSummary(record: record).result
        #expect(sixth.changedDocuments.isEmpty)
        #expect(Set(sixth.presentExternalIDs) == ["mail-row-2", "mail-row-3"])
        record = record.applying(sixth)

        // So does Mail flagging a message deleted.
        try fixture.execute("UPDATE messages SET deleted = 1 WHERE ROWID = 2;")
        let seventh = try connector.scanReportingSummary(record: record).result
        #expect(seventh.changedDocuments.isEmpty)
        #expect(seventh.presentExternalIDs == ["mail-row-3"])
        record = record.applying(seventh)

        // A changed envelope (moved between indexed mailboxes) rebuilds the document.
        try fixture.addMailbox(id: 3, path: "Archive")
        try fixture.execute("UPDATE messages SET mailbox = 3 WHERE ROWID = 3;")
        let eighth = try connector.scanReportingSummary(record: record).result
        #expect(eighth.changedDocuments.map(\.title) == ["Third"])
        #expect(eighth.changedDocuments.first?.metadata["mailbox"] == "Archive")
    }

    @Test("Checking the envelope and reading each message are reported to the sync watchdog")
    func beatsWhileCheckingAndReadingMail() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory)
        try fixture.addMailbox(id: 1, path: "INBOX")
        for index in 1...3 {
            try fixture.addMessage(rowID: Int64(index), subject: "Message \(index)", summary: "p", received: 1_700_000_000 + Int64(index))
        }
        let recorder = LibraryProgressRecorder()
        let heartbeat = SyncHeartbeat { if let progress = $0 { recorder.record(progress) } }

        _ = try SyncHeartbeat.$current.withValue(heartbeat) {
            try connector(fixture).scanReportingSummary(record: newRecord())
        }

        #expect(recorder.recorded.contains(SyncProgress(activity: "Checking mail", completed: 0, total: 3)))
        #expect(recorder.recorded.filter { $0.activity == "Reading mail" }.map(\.completed) == [0, 1, 2])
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
        // Mail not reached yet is listed too, so nothing indexed earlier leaves meanwhile.
        #expect(first.result.presentExternalIDs.count == 5)
        record = record.applying(first.result)

        let second = try connector.scanReportingSummary(record: record)
        #expect(second.result.changedDocuments.map(\.title) == ["Message 3", "Message 2"])
        #expect(second.result.presentExternalIDs.count == 5)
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

    @Test("One scan is bounded by message count and by text size, and the next sync continues")
    func boundsWhatOneScanRebuilds() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let defaults = AppleMailLocalStoreConnector.Options()
        #expect(defaults.maximumRebuiltMessagesPerScan == 2_000)
        #expect(defaults.maximumRebuiltTextBytesPerScan == 64 * 1024 * 1024)

        let fixture = try MailStoreFixture(directory: directory)
        try fixture.addMailbox(id: 1, path: "INBOX")
        for index in 1...4 {
            try fixture.addMessage(rowID: Int64(index), subject: "Message \(index)", summary: String(repeating: "x", count: 400), received: 1_700_000_000 + Int64(index))
        }
        // Each document is a little over 400 bytes, so two reach a 600-byte budget.
        let connector = connector(fixture) { $0.maximumRebuiltTextBytesPerScan = 600 }
        var record = newRecord()

        let first = try connector.scanReportingSummary(record: record)
        #expect(first.result.changedDocuments.map(\.title) == ["Message 4", "Message 3"])
        #expect(first.summary.pendingMessages == 2)
        record = record.applying(first.result)

        let second = try connector.scanReportingSummary(record: record)
        #expect(second.result.changedDocuments.map(\.title) == ["Message 2", "Message 1"])
        #expect(second.result.presentExternalIDs.count == 4)
    }

    @Test("After a format change the index never shrinks while it is rebuilt")
    func keepsDocumentsPresentAcrossAFormatChange() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory)
        try fixture.addMailbox(id: 1, path: "INBOX")
        for index in 1...3 {
            try fixture.addMessage(rowID: Int64(index), subject: "Message \(index)", summary: "p", received: 1_700_000_000 + Int64(index))
        }
        var record = newRecord()
        let initial = try connector(fixture).scanReportingSummary(record: record).result
        #expect(initial.presentExternalIDs.count == 3)
        record = record.applying(initial)

        // The same state, as if written by an earlier document format.
        let stored = try #require(record.configuration.fileFingerprints[LibrarySyncState.storageKey])
        record.configuration.fileFingerprints[LibrarySyncState.storageKey] = FileFingerprint(
            byteCount: Int64(AppleMailLocalStoreConnector.stateFormatVersion - 1),
            modifiedAt: nil,
            documentExternalIDs: stored.documentExternalIDs
        )
        let budgeted = connector(fixture) { $0.maximumRebuiltMessagesPerScan = 1 }

        // Every document is rebuilt, one per scan, and all three stay present throughout.
        var rebuiltTitles: [String] = []
        for _ in 0..<3 {
            let outcome = try budgeted.scanReportingSummary(record: record)
            #expect(outcome.result.changedDocuments.count == 1)
            #expect(Set(outcome.result.presentExternalIDs) == ["mail-row-1", "mail-row-2", "mail-row-3"])
            rebuiltTitles += outcome.result.changedDocuments.map(\.title)
            record = record.applying(outcome.result)
        }
        #expect(rebuiltTitles == ["Message 3", "Message 2", "Message 1"])
        #expect(try budgeted.scanReportingSummary(record: record).result.changedDocuments.isEmpty)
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

        let outcome = try connector(fixture).scanReportingSummary(record: newRecord())
        let documents = outcome.result.changedDocuments
        let shared = try #require(documents.first { $0.externalID == "<shared@fixture.example>" })

        #expect(documents.count == 2)
        #expect(outcome.summary.collapsedCopies == 1)
        #expect(outcome.summary.eligibleMessages == 2)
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

    @Test("A message file macOS refuses to read is indexed from its preview and retried")
    func aDeniedMessageFileFallsBackAndIsRetried() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory)
        try fixture.addMailbox(id: 1, path: "INBOX")
        try fixture.addMessage(rowID: 1, subject: "Denied", summary: "Preview of the denied message", received: 1_700_000_100)
        try fixture.addMessage(rowID: 2, subject: "Readable", summary: "Preview", received: 1_700_000_200)
        let denied = try fixture.writeMessageFile(rowID: 1, message: MailStoreFixture.plainMessage(body: "Body that arrives once readable."))
        try fixture.writeMessageFile(rowID: 2, message: MailStoreFixture.plainMessage(body: "Readable body."))
        try LocalLibraryFixture.revokeAccess(to: denied)
        let connector = connector(fixture)
        var record = newRecord()

        // The source keeps working: the denied message is indexed from its preview and counted.
        let first = try connector.scanReportingSummary(record: record)
        let byTitle = Dictionary(uniqueKeysWithValues: first.result.changedDocuments.map { ($0.title, $0) })
        #expect(byTitle["Denied"]?.text.contains("Preview of the denied message") == true)
        #expect(byTitle["Denied"]?.metadata["content"] == "preview")
        #expect(byTitle["Readable"]?.metadata["content"] == "full")
        #expect(first.summary.unreadableFiles == 1)
        #expect(first.summary.permissionDeniedFiles == 1)
        record = record.applying(first.result)

        // Still denied: the read is tried again, but nothing is re-indexed.
        let second = try connector.scanReportingSummary(record: record)
        #expect(second.result.changedDocuments.isEmpty)
        #expect(Set(second.result.presentExternalIDs) == ["mail-row-1", "mail-row-2"])
        #expect(second.summary.permissionDeniedFiles == 1)
        record = record.applying(second.result)

        // Readable again: the body replaces the preview.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: denied.path)
        let third = try connector.scanReportingSummary(record: record)
        #expect(third.result.changedDocuments.map(\.title) == ["Denied"])
        #expect(third.result.changedDocuments.first?.text.contains("Body that arrives once readable.") == true)
        #expect(third.summary.unreadableFiles == 0)
        record = record.applying(third.result)
        #expect(try connector.scanReportingSummary(record: record).result.changedDocuments.isEmpty)
    }

    @Test("A message file that cannot be read for another reason is retried, not stored as final")
    func anUnreadableMessageFileIsRetried() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory)
        try fixture.addMailbox(id: 1, path: "INBOX")
        try fixture.addMessage(rowID: 1, subject: "Broken", summary: "Preview of the broken message")
        // Something that is not a regular file sits where the message should be.
        let path = try fixture.writeMessageFile(rowID: 1, message: Data())
        try FileManager.default.removeItem(at: path)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        let connector = connector(fixture)
        var record = newRecord()

        let first = try connector.scanReportingSummary(record: record)
        #expect(first.result.changedDocuments.first?.metadata["content"] == "preview")
        #expect(first.summary.unreadableFiles == 1)
        #expect(first.summary.permissionDeniedFiles == 0)
        record = record.applying(first.result)
        #expect(try connector.scanReportingSummary(record: record).result.changedDocuments.isEmpty)

        try FileManager.default.removeItem(at: path)
        try fixture.writeMessageFile(rowID: 1, message: MailStoreFixture.plainMessage(body: "Repaired body."))
        let repaired = try connector.scanReportingSummary(record: record)
        #expect(repaired.result.changedDocuments.first?.text.contains("Repaired body.") == true)
        #expect(repaired.result.changedDocuments.first?.metadata["content"] == "full")
    }

    @Test("A mailbox folder macOS refuses to list falls back to previews and is counted")
    func aDeniedMailboxFolderFallsBack() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory)
        try fixture.addMailbox(id: 1, path: "INBOX")
        try fixture.addMessage(rowID: 1, subject: "Denied folder", summary: "Preview")
        try fixture.writeMessageFile(rowID: 1, message: MailStoreFixture.plainMessage(body: "Body behind the folder."))
        let folder = fixture.mailboxFolder(path: "INBOX")
        try LocalLibraryFixture.revokeAccess(to: folder)
        let connector = connector(fixture)
        var record = newRecord()

        let first = try connector.scanReportingSummary(record: record)
        #expect(first.result.changedDocuments.first?.metadata["content"] == "preview")
        #expect(first.summary.permissionDeniedLookups == 1)
        #expect(first.summary.unresolvedMailboxes == 1)
        record = record.applying(first.result)

        // Once the folder can be listed the body is found and replaces the preview.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        let second = try connector.scanReportingSummary(record: record)
        #expect(second.result.changedDocuments.first?.text.contains("Body behind the folder.") == true)
        #expect(second.summary.unresolvedMailboxes == 0)
    }

    @Test("The source needs permission only when every message file is refused", arguments: [
        (deniedFiles: 20, readableFiles: 0, fails: true),
        (deniedFiles: 19, readableFiles: 0, fails: false),
        (deniedFiles: 20, readableFiles: 1, fails: false),
    ])
    func systematicDenialIsAPermissionError(deniedFiles: Int, readableFiles: Int, fails: Bool) throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory)
        try fixture.addMailbox(id: 1, path: "INBOX")
        try fixture.execute("BEGIN;")
        for index in 1...(deniedFiles + readableFiles) {
            try fixture.addMessage(rowID: Int64(index), subject: "Message \(index)", summary: "Preview", received: 1_700_000_000 + Int64(index))
        }
        try fixture.execute("COMMIT;")
        for index in 1...(deniedFiles + readableFiles) {
            let file = try fixture.writeMessageFile(rowID: Int64(index), message: MailStoreFixture.plainMessage(body: "Body \(index)."))
            if index <= deniedFiles { try LocalLibraryFixture.revokeAccess(to: file) }
        }

        if fails {
            #expect(throws: ConnectorError.permissionDenied(
                "NotchBrain needs Full Disk Access to read Apple Mail. Enable it in System Settings, then reauthorize."
            )) {
                try connector(fixture).scanReportingSummary(record: newRecord())
            }
        } else {
            let outcome = try connector(fixture).scanReportingSummary(record: newRecord())
            #expect(outcome.result.changedDocuments.count == deniedFiles + readableFiles)
            #expect(outcome.summary.permissionDeniedFiles == deniedFiles)
            #expect(outcome.summary.fullBodies == readableFiles)
        }
    }

    @Test("Files refused later do not fail a source whose earlier mail is still readable")
    func laterDenialsDoNotFailAWorkingSource() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory)
        try fixture.addMailbox(id: 1, path: "INBOX")
        try fixture.addMessage(rowID: 1, subject: "Old readable", summary: "Preview", received: 1_700_000_000)
        try fixture.writeMessageFile(rowID: 1, message: MailStoreFixture.plainMessage(body: "Old body."))
        let connector = connector(fixture)
        var record = newRecord()
        record = record.applying(try connector.scanReportingSummary(record: record).result)

        for index in 2...21 {
            try fixture.addMessage(rowID: Int64(index), subject: "New \(index)", summary: "Preview", received: 1_700_000_000 + Int64(index))
            let file = try fixture.writeMessageFile(rowID: Int64(index), message: MailStoreFixture.plainMessage(body: "Body."))
            try LocalLibraryFixture.revokeAccess(to: file)
        }

        // Twenty refused files and nothing read in this scan, but the store is plainly still readable.
        let outcome = try connector.scanReportingSummary(record: record)
        #expect(outcome.summary.permissionDeniedFiles == 20)
        #expect(outcome.result.changedDocuments.count == 20)
        #expect(outcome.result.presentExternalIDs.count == 21)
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

    @Test("The scan log line carries counts only")
    func logLineHasCountsAndNoContent() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory)
        try fixture.addMailbox(id: 1, path: "INBOX")
        try fixture.addMailbox(id: 2, path: "Junk")
        try fixture.addMailbox(id: 3, path: "Trash")
        try fixture.addMailbox(id: 4, path: "SecretProjectFolder")
        try fixture.addMessage(rowID: 1, mailbox: 1, subject: "ConfidentialSubject", sender: .init("private@fixture.example", "PrivateName"), summary: "ConfidentialPreview")
        try fixture.addMessage(rowID: 2, mailbox: 2, subject: "Junk", summary: "x")
        try fixture.addMessage(rowID: 3, mailbox: 3, subject: "Binned", summary: "x")
        try fixture.addMessage(rowID: 4, mailbox: 4, subject: "Filed", summary: "x")
        try fixture.writeMessageFile(rowID: 1, message: MailStoreFixture.plainMessage(body: "ConfidentialBody"))

        let summary = try connector(fixture).scanReportingSummary(record: newRecord()).summary
        let line = AppleMailLocalStoreConnector.logLine(for: summary)

        for expected in [
            "Mail scan: envelope_rows 4", "rows_inbox 1", "rows_trash 1", "rows_junk 1", "rows_user 1",
            "excluded_junk 1", "excluded_trash 0", "excluded_drafts 0", "excluded_deleted_flag 0",
            "eligible 3", "indexed 3", "rebuilt 3", "full 1", "partial 0", "preview 2", "headers_only 0",
            "unreadable_files 0", "unresolved_mailboxes 2", "collapsed_copies 0", "elapsed_ms ",
        ] {
            #expect(line.contains(expected), "missing \(expected) in: \(line)")
        }
        for secret in [
            "Confidential", "private@", "PrivateName", "SecretProjectFolder", MailStoreFixture.account,
            directory.lastPathComponent, "/",
        ] {
            #expect(!line.contains(secret), "\(secret) leaked into the log line")
        }
        #expect(summary.elapsedMilliseconds >= 0)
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

        let located = locator.file(mailbox: nested, rowID: 204_307)
        let found = try #require(located)
        #expect(found.url.standardizedFileURL == written.standardizedFileURL)
        #expect(found.url.path.hasSuffix("All Mail.mbox/\(MailStoreFixture.store)/Data/4/0/2/Messages/204307.emlx"))
        #expect(!found.isPartial)
        let otherRow = locator.file(mailbox: nested, rowID: 204_308)
        #expect(otherRow == nil)
        #expect(locator.unresolvedMailboxCount == 0)
        let missingMailbox = locator.file(mailbox: MailMailbox(url: MailStoreFixture.mailboxURL("Missing")), rowID: 1)
        #expect(missingMailbox == nil)
        #expect(locator.unresolvedMailboxCount == 1)
        // A mailbox name can never walk out of the Mail store.
        let escaping = locator.file(
            mailbox: MailMailbox(url: "imap://\(MailStoreFixture.account)/..%2F..%2Fsecret"),
            rowID: 1
        )
        #expect(escaping == nil)
        let escapingAccount = locator.file(mailbox: MailMailbox(url: "imap://../INBOX"), rowID: 1)
        #expect(escapingAccount == nil)
        #expect(locator.permissionDeniedLookups == 0)
    }

    /// Indexes rows `1...count` (`Denied <n>`, newest last) with every message file refused.
    private func indexDeniedMessages(
        _ fixture: MailStoreFixture,
        count: Int
    ) throws -> (record: ConnectorRecord, files: [Int64: URL]) {
        var files: [Int64: URL] = [:]
        for index in 1...count {
            let rowID = Int64(index)
            try fixture.addMessage(rowID: rowID, subject: "Denied \(index)", summary: "Preview \(index)", received: 1_700_000_000 + rowID * 10)
            let file = try fixture.writeMessageFile(rowID: rowID, message: MailStoreFixture.plainMessage(body: "Body \(index)."))
            try LocalLibraryFixture.revokeAccess(to: file)
            files[rowID] = file
        }
        let first = try connector(fixture).scanReportingSummary(record: newRecord())
        #expect(first.result.changedDocuments.count == count)
        #expect(first.result.changedDocuments.allSatisfy { $0.metadata["content"] == "preview" })
        return (newRecord().applying(first.result), files)
    }

    @Test("Retries that fail again do not use up the allowance for mail that is not indexed yet")
    func failedRetriesDoNotTakeTheMessageAllowance() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory)
        try fixture.addMailbox(id: 1, path: "INBOX")
        var (record, _) = try indexDeniedMessages(fixture, count: 5)
        // Older than every unreadable message, and not indexed yet.
        try fixture.addMessage(rowID: 6, subject: "Older readable", summary: "p", received: 1_600_000_000)
        try fixture.writeMessageFile(rowID: 6, message: MailStoreFixture.plainMessage(body: "Readable body."))

        let connector = connector(fixture) {
            $0.maximumRebuiltMessagesPerScan = 2
            $0.maximumRetryAttemptsPerScan = 3
        }
        let outcome = try connector.scanReportingSummary(record: record)

        // Five retries, more than the two-message allowance: the new message is still indexed.
        #expect(outcome.result.changedDocuments.map(\.title) == ["Older readable"])
        #expect(outcome.summary.pendingMessages == 0)
        #expect(outcome.summary.retryAttempts == 3)
        #expect(outcome.summary.pendingRetries == 2)
        #expect(outcome.summary.permissionDeniedFiles == 3)
        #expect(Set(outcome.result.presentExternalIDs) == Set((1...6).map { "mail-row-\($0)" }))
        record = record.applying(outcome.result)
        #expect(try connector.scanReportingSummary(record: record).result.changedDocuments.isEmpty)
    }

    @Test("Unreadable files are retried in rotation, so each one gets its turn")
    func retriesRotateAcrossScans() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory)
        try fixture.addMailbox(id: 1, path: "INBOX")
        var (record, files) = try indexDeniedMessages(fixture, count: 5)
        let connector = connector(fixture) { $0.maximumRetryAttemptsPerScan = 2 }
        func makeReadable(_ rowID: Int64) throws {
            let file = try #require(files[rowID])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }

        // Rows 5 and 4 are tried; still refused.
        let first = try connector.scanReportingSummary(record: record)
        #expect(first.result.changedDocuments.isEmpty)
        #expect(first.summary.retryAttempts == 2)
        #expect(first.summary.pendingRetries == 3)
        record = record.applying(first.result)

        // Rows 3 and 2 are next. Row 1 is readable too but waits for its turn.
        try makeReadable(3)
        try makeReadable(1)
        let second = try connector.scanReportingSummary(record: record)
        #expect(second.result.changedDocuments.map(\.title) == ["Denied 3"])
        #expect(second.result.changedDocuments.first?.text.contains("Body 3.") == true)
        record = record.applying(second.result)

        // The rotation continues after row 2, at row 1, although row 3 left the list.
        let third = try connector.scanReportingSummary(record: record)
        #expect(third.result.changedDocuments.map(\.title) == ["Denied 1"])
        #expect(third.summary.retryAttempts == 2)
        #expect(third.summary.pendingRetries == 2)
        record = record.applying(third.result)

        // Row 5 was tried with row 1, so rows 4 and 2 come next.
        try makeReadable(4)
        let fourth = try connector.scanReportingSummary(record: record)
        #expect(fourth.result.changedDocuments.map(\.title) == ["Denied 4"])
        #expect(Set(fourth.result.presentExternalIDs) == Set((1...5).map { "mail-row-\($0)" }))
    }

    @Test("Mail indexed before this connector kept state stays searchable until a scan rebuilds it")
    func keepsLegacyDocumentsUntilTheyAreRebuilt() async throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory)
        try fixture.addMailbox(id: 1, path: "INBOX")
        try fixture.addMailbox(id: 3, path: "Junk")
        for index in 1...5 {
            try fixture.addMessage(
                rowID: Int64(index), subject: "Message \(index)", summary: "Preview \(index)",
                received: 1_700_000_000 + Int64(index), messageIDHeader: "<m\(index)@fixture.example>"
            )
        }
        try fixture.addMessage(rowID: 6, mailbox: 3, subject: "Junk", summary: "p", messageIDHeader: "<junk@fixture.example>")
        // The old index found the header through `message_id`, which matches
        // nothing for row 2, so it named that document `mail-row-2`.
        try fixture.execute("UPDATE message_global_data SET message_id = 0 WHERE ROWID = 5002;")

        let database = try NotchBrainDatabase(url: directory.appendingPathComponent("index.sqlite"))
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("sources.json"),
            database: database
        )
        let connector = connector(fixture) { $0.maximumRebuiltMessagesPerScan = 2 }
        let coordinator = LocalSourceCoordinator(repository: repository, connectors: [connector])
        let record = try await coordinator.create(kind: .appleMail, displayName: "Apple Mail", configuration: .init())

        // The index as the earlier connector left it: one document per row, no sync state.
        let legacyIDs = ["<m1@fixture.example>", "mail-row-2", "<m3@fixture.example>", "<m4@fixture.example>",
                         "<m5@fixture.example>", "<junk@fixture.example>", "<long-gone@fixture.example>"]
        let legacy = legacyIDs.map { externalID in
            ConnectorDocument(
                connectorID: record.id, externalID: externalID, title: "Legacy \(externalID)",
                text: "From: Unknown sender", sourceLabel: "Apple Mail"
            )
        }
        let seeded = try #require(await repository.record(id: record.id))
        _ = try await repository.commitSourceGeneration(record: seeded, documents: legacy)
        #expect(await repository.record(id: record.id)?.documentCount == 7)

        func titles() async -> [String] {
            await repository.documents(for: record.id).map(\.title).sorted()
        }

        // Two messages rebuilt; the three not reached keep their old documents.
        // Mail no longer indexed (Junk, gone from Mail) leaves.
        let first = try await coordinator.sync(id: record.id)
        #expect(first.status == .ready)
        #expect(await titles() == [
            "Legacy <m1@fixture.example>", "Legacy <m3@fixture.example>", "Legacy mail-row-2", "Message 4", "Message 5",
        ])

        // Row 2 is rebuilt under its header; its old document goes with no duplicate.
        _ = try await coordinator.sync(id: record.id)
        #expect(await titles() == ["Legacy <m1@fixture.example>", "Message 2", "Message 3", "Message 4", "Message 5"])

        let third = try await coordinator.sync(id: record.id)
        #expect(await titles() == ["Message 1", "Message 2", "Message 3", "Message 4", "Message 5"])
        #expect(third.documentCount == 5)
        let stored = try #require(await repository.record(id: record.id))
        let state = LibrarySyncState(
            fileFingerprints: stored.configuration.fileFingerprints,
            formatVersion: AppleMailLocalStoreConnector.stateFormatVersion
        )
        #expect(state.attributes[AppleMailLocalStoreConnector.legacyBackfillAttribute] == nil)
    }

    @Test("Mail moved to Junk leaves the committed index through the coordinator, and Trash stays")
    func coordinatorReconcilesRemovedMail() async throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory)
        try fixture.addMailbox(id: 1, path: "INBOX")
        try fixture.addMailbox(id: 2, path: "Trash")
        try fixture.addMailbox(id: 3, path: "Junk")
        try fixture.addMessage(rowID: 1, subject: "Keep one", summary: "Preview one", received: 1_700_000_100)
        try fixture.addMessage(rowID: 2, subject: "Keep two", summary: "Preview two", received: 1_700_000_200)
        try fixture.addMessage(rowID: 3, subject: "Will be junked", summary: "Preview three", received: 1_700_000_300)
        try fixture.addMessage(rowID: 4, mailbox: 2, subject: "In the trash", summary: "Preview four")
        try fixture.addMessage(rowID: 5, mailbox: 3, subject: "Already junk", summary: "Preview five")

        let database = try NotchBrainDatabase(url: directory.appendingPathComponent("index.sqlite"))
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("sources.json"),
            database: database
        )
        let coordinator = LocalSourceCoordinator(repository: repository, connectors: [connector(fixture)])
        let record = try await coordinator.create(kind: .appleMail, displayName: "Apple Mail", configuration: .init())

        let first = try await coordinator.sync(id: record.id)
        #expect(first.status == .ready)
        #expect(first.documentCount == 4)
        #expect(await repository.verifiedIndexHealth(for: record.id)?.documentCount == 4)

        try fixture.execute("UPDATE messages SET mailbox = 3 WHERE ROWID = 3;")
        let second = try await coordinator.sync(id: record.id)

        #expect(second.documentCount == 3)
        let committed = await repository.documents(for: record.id)
        #expect(committed.map(\.title).sorted() == ["In the trash", "Keep one", "Keep two"])
        #expect(committed.first { $0.title == "In the trash" }?.metadata["mailboxKind"] == "trash")
        #expect(await repository.verifiedIndexHealth(for: record.id)?.documentCount == 3)
        #expect(committed.allSatisfy { $0.modifiedAt != nil && $0.createdAt != nil })
    }

    @Test("Budgeted scans resume from sync state kept in the index database, without re-embedding")
    func syncStateSurvivesTheFingerprintTableAcrossBudgetedScans() async throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fixture = try MailStoreFixture(directory: directory)
        try fixture.addMailbox(id: 1, path: "INBOX")
        for index in 1...6 {
            try fixture.addMessage(
                rowID: Int64(index), subject: "Message \(index)", summary: "Preview \(index)",
                received: 1_700_000_000 + Int64(index)
            )
        }
        // The two newest have files macOS refuses: indexed from the preview, retried later.
        for rowID: Int64 in [5, 6] {
            let file = try fixture.writeMessageFile(rowID: rowID, message: MailStoreFixture.plainMessage(body: "Body \(rowID)."))
            try LocalLibraryFixture.revokeAccess(to: file)
        }
        let databaseURL = directory.appendingPathComponent("index.sqlite")
        let model = "test-embed"
        let connector = connector(fixture) { $0.maximumRebuiltMessagesPerScan = 3 }

        // First process: a legacy document from the connector before this one,
        // then one budgeted scan, then an embedding pass.
        let sourceID: UUID
        let stateAfterFirstScan: [String: FileFingerprint]
        let firstPass = EmbeddingCounter()
        do {
            let database = try NotchBrainDatabase(url: databaseURL)
            let repository = LocalSourceRepository(fileURL: directory.appendingPathComponent("sources.json"), database: database)
            try await repository.bootstrap()
            let jobs = IndexingJobCoordinator(database: database)
            let coordinator = LocalSourceCoordinator(repository: repository, indexingJobs: jobs, connectors: [connector])
            let record = try await coordinator.create(kind: .appleMail, displayName: "Apple Mail", configuration: .init())
            sourceID = record.id
            _ = try await repository.commitSourceGeneration(
                record: try #require(await repository.record(id: record.id)),
                documents: [ConnectorDocument(
                    connectorID: record.id, externalID: "mail-row-1", title: "Legacy 1",
                    text: "From: Unknown sender", sourceLabel: "Apple Mail"
                )]
            )

            let first = try await coordinator.sync(id: record.id)
            #expect(first.status == .ready)
            #expect(await repository.documents(for: record.id).map(\.title).sorted()
                == ["Legacy 1", "Message 4", "Message 5", "Message 6"])
            stateAfterFirstScan = first.configuration.fileFingerprints
            let state = LibrarySyncState(fileFingerprints: stateAfterFirstScan, formatVersion: AppleMailLocalStoreConnector.stateFormatVersion)
            #expect(state.attributes[AppleMailLocalStoreConnector.legacyBackfillAttribute] == "1")
            #expect(state.entry(forKey: "mail-row-6")?.needsRetry == true)
            await jobs.processPending(using: firstPass, embeddingModel: model)
        }
        #expect(await firstPass.count == 4)
        // One packed entry in the table, nothing in the record's JSON.
        #expect(try RawSQLite.integer(
            "SELECT COUNT(*) FROM source_file_fingerprints WHERE source_id = '\(sourceID.uuidString)'",
            at: databaseURL
        ) == stateAfterFirstScan.count)
        #expect(try RawSQLite.integer(
            "SELECT instr(CAST(record_json AS TEXT), 'documentExternalIDs') FROM source_records",
            at: databaseURL
        ) == 0)

        // A new process reads the state back from the table and continues.
        let database = try NotchBrainDatabase(url: databaseURL)
        let repository = LocalSourceRepository(fileURL: directory.appendingPathComponent("sources.json"), database: database)
        try await repository.bootstrap()
        #expect(await repository.record(id: sourceID)?.configuration.fileFingerprints == stateAfterFirstScan)
        let jobs = IndexingJobCoordinator(database: database)
        let coordinator = LocalSourceCoordinator(repository: repository, indexingJobs: jobs, connectors: [connector])

        let second = try await coordinator.sync(id: sourceID)
        #expect(second.status == .ready)
        // The older mail this time; the legacy document is replaced by its rebuild.
        #expect(await repository.documents(for: sourceID).map(\.title).sorted()
            == (1...6).map { "Message \($0)" })
        let state = LibrarySyncState(fileFingerprints: second.configuration.fileFingerprints, formatVersion: AppleMailLocalStoreConnector.stateFormatVersion)
        #expect(state.attributes[AppleMailLocalStoreConnector.legacyBackfillAttribute] == nil)
        // The two refused files were tried again, and the rotation recorded.
        #expect(state.attributes[AppleMailLocalStoreConnector.retryCursorAttribute] != nil)
        #expect(state.entry(forKey: "mail-row-5")?.needsRetry == true)
        #expect(try await NotchBrainDatabase(url: databaseURL).connectorRecord(id: sourceID)?.configuration.fileFingerprints
            == second.configuration.fileFingerprints)

        // Only the three rebuilt messages need vectors.
        let secondPass = EmbeddingCounter()
        await jobs.processPending(using: secondPass, embeddingModel: model)
        #expect(await secondPass.count == 3)
        let coverage = try #require(try await database.embeddingCoverage(
            indexIdentifier: EmbeddingIndex.currentIdentifier(embeddingModel: model)
        )[sourceID])
        #expect(coverage.isComplete)
        #expect(coverage.embeddedChunkCount == 6)
    }
}

/// Embeds everything and counts the texts it was asked for.
private actor EmbeddingCounter: InferenceProvider {
    private(set) var count = 0

    nonisolated func status() async -> InferenceProviderStatus { .ready(models: []) }

    nonisolated func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] {
        count += input.count
        return input.map { _ in InferenceEmbedding(values: [0.6, 0.8]) }
    }

    func embeddingsOnce(model: String, input: [String]) async throws -> [InferenceEmbedding] {
        try await embeddings(model: model, input: input)
    }

    nonisolated func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

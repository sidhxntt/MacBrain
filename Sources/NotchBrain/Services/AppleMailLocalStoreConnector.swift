import Foundation
import os

/// One mailbox row of Mail's Envelope Index, classified from its URL
/// (for example `imap://ACCOUNT-UUID/%5BGmail%5D/All%20Mail`).
struct MailMailbox: Equatable, Sendable {
    enum Kind: String, Sendable {
        case inbox, sent, archive, user, trash, junk, drafts

        /// Trash, junk and drafts are left out of the index.
        var isIndexed: Bool {
            switch self {
            case .inbox, .sent, .archive, .user: true
            case .trash, .junk, .drafts: false
            }
        }

        /// Which copy to keep when one message sits in several mailboxes.
        fileprivate var preference: Int {
            switch self {
            case .inbox: 0
            case .sent: 1
            case .user: 2
            case .archive: 3
            case .trash, .junk, .drafts: 4
            }
        }
    }

    let url: String
    /// The URL host, which is the account's folder name in the Mail store.
    let account: String
    /// Percent-decoded mailbox path, outermost first.
    let pathComponents: [String]
    let kind: Kind

    private static let trashNames: Set<String> = ["trash", "bin", "deleted", "deleted messages", "deleted items"]
    private static let junkNames: Set<String> = [
        "junk", "spam", "junk e-mail", "junk email", "junk mail", "bulk", "bulk mail",
    ]
    private static let draftNames: Set<String> = ["drafts", "draft"]
    private static let sentNames: Set<String> = ["sent", "sent messages", "sent items", "sent mail"]
    private static let archiveNames: Set<String> = ["archive", "archives", "all mail"]

    init(url: String) {
        self.url = url
        var remainder = Substring(url)
        if let scheme = remainder.range(of: "://") {
            remainder = remainder[scheme.upperBound...]
        }
        let segments = remainder.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        account = segments.first.map { $0.removingPercentEncoding ?? $0 } ?? ""
        pathComponents = segments.dropFirst().map { $0.removingPercentEncoding ?? $0 }

        let lowered = pathComponents.map { $0.lowercased() }
        // A mailbox nested inside Trash, Junk or Drafts is excluded with its parent.
        if lowered.contains(where: Self.trashNames.contains) {
            kind = .trash
        } else if lowered.contains(where: Self.junkNames.contains) {
            kind = .junk
        } else if lowered.contains(where: Self.draftNames.contains) {
            kind = .drafts
        } else if let last = lowered.last, last == "inbox" {
            kind = .inbox
        } else if let last = lowered.last, Self.sentNames.contains(last) {
            kind = .sent
        } else if let last = lowered.last, Self.archiveNames.contains(last) {
            kind = .archive
        } else {
            kind = .user
        }
    }

    /// The name shown to the user and stored in document metadata.
    var name: String {
        guard let last = pathComponents.last, !last.isEmpty else { return "Mailbox" }
        return last.uppercased() == "INBOX" ? "Inbox" : last
    }
}

/// Counts for one Mail sync. Holds no message content, so it is safe to log.
struct AppleMailScanSummary: Equatable, Sendable {
    /// Messages in indexed mailboxes, after the newest-first cap and de-duplication.
    var eligibleMessages = 0
    /// Documents rebuilt by this scan.
    var rebuiltMessages = 0
    var fullBodies = 0
    var partialBodies = 0
    /// Messages indexed from Mail's preview because no message file is stored locally.
    var previewOnly = 0
    /// Messages with neither a local file nor a preview; indexed from headers only.
    var headersOnly = 0
    /// Message files that exist but could not be read or parsed.
    var unreadableFiles = 0
    /// Messages left out because they are in Trash, Junk or Drafts.
    var skippedExcludedMailboxes = 0
    /// Messages left out because they are older than the newest-first cap.
    var skippedBeyondLimit = 0
    /// Messages still waiting for a later sync because this scan ran out of time.
    var pendingMessages = 0
}

/// Reads Apple Mail's local store: the Envelope Index for headers and mailbox
/// placement, and the `.emlx` files for message bodies.
///
/// Every sync reconciles the whole envelope (cheap) so deleted and trashed
/// mail leaves the index, but only reads message files for mail that is new
/// or changed since the previous sync.
struct AppleMailLocalStoreConnector: FileBackedSourceConnector {
    struct Options: Sendable {
        /// Newest messages kept, so recent mail is always present.
        var messageLimit = 20_000
        var bodyLimit = MailMessageParser.defaultBodyLimit
        /// Bytes read from one message file. Text parts precede attachments.
        var maximumMessageFileBytes = 4 * 1024 * 1024
        /// A scan that runs longer stops rebuilding and resumes at the next
        /// sync, so a first sync of a large store cannot hit the sync timeout.
        var scanTimeBudget: Duration = .seconds(70)
        var maximumRebuiltMessagesPerScan = Int.max
        /// Zone for date text; nil uses the system zone.
        var timeZone: TimeZone?

        init() {}
    }

    /// Bump when the document format changes, to rebuild every document.
    static let stateFormatVersion = 1
    private static let sourceName = "Apple Mail"
    private static let logger = Logger(subsystem: "com.macbrain.app", category: "connectors")

    let kind: SourceConnectorKind = .appleMail
    let databaseLocator: @Sendable () -> URL?
    let options: Options
    let sqliteOptions: LocalSQLiteAccess.Options

    init(
        databaseLocator: @escaping @Sendable () -> URL? = { AppleMailStoreLocator.firstExistingDatabase() },
        options: Options = Options(),
        sqliteOptions: LocalSQLiteAccess.Options = LocalSQLiteAccess.Options()
    ) {
        self.databaseLocator = databaseLocator
        self.options = options
        self.sqliteOptions = sqliteOptions
    }

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        try await scan(record: record).changedDocuments
    }

    func scan(record: ConnectorRecord) async throws -> FileBackedSyncResult {
        let outcome = try scanReportingSummary(record: record)
        let summary = outcome.summary
        Self.logger.notice(
            "Mail scan: eligible \(summary.eligibleMessages, privacy: .public), rebuilt \(summary.rebuiltMessages, privacy: .public), full \(summary.fullBodies, privacy: .public), partial \(summary.partialBodies, privacy: .public), preview \(summary.previewOnly, privacy: .public), headers_only \(summary.headersOnly, privacy: .public), unreadable \(summary.unreadableFiles, privacy: .public), skipped_excluded_mailboxes \(summary.skippedExcludedMailboxes, privacy: .public), skipped_beyond_limit \(summary.skippedBeyondLimit, privacy: .public), pending \(summary.pendingMessages, privacy: .public)"
        )
        return outcome.result
    }

    /// `scan` plus the counts it logs.
    func scanReportingSummary(
        record: ConnectorRecord
    ) throws -> (result: FileBackedSyncResult, summary: AppleMailScanSummary) {
        guard let databaseURL = databaseLocator() else {
            throw ConnectorError.sourceUnavailable("Apple Mail’s local index is unavailable on this Mac.")
        }
        let deadline = ContinuousClock.now.advanced(by: options.scanTimeBudget)
        let timeZone = options.timeZone ?? .current
        let previousState = LibrarySyncState(
            fileFingerprints: record.configuration.fileFingerprints,
            formatVersion: Self.stateFormatVersion
        )

        // `.../Mail/V10/MailData/Envelope Index` -> `.../Mail/V10`
        let storeRootURL = databaseURL.deletingLastPathComponent().deletingLastPathComponent()
        let rebuildCap = max(0, options.maximumRebuiltMessagesPerScan)
        let messageLimit = options.messageLimit

        // One open of the Envelope Index: read the envelope, decide which
        // messages need rebuilding, and fetch recipients for just those.
        let plan: ScanPlan
        do {
            plan = try LocalSQLiteAccess.withDatabase(at: databaseURL, options: sqliteOptions) { connection in
                let envelope = try MailEnvelopeReader.snapshot(connection, messageLimit: messageLimit)
                var files = MailMessageFileLocator(rootURL: storeRootURL)
                var plan = ScanPlan(envelope: envelope)
                // The fingerprint covers the envelope values and which message
                // file exists, so a body that arrives later (or a partial
                // download that completes) rebuilds the document, and nothing else does.
                for item in envelope.items {
                    let file = try files.file(for: item)
                    let fingerprint = Self.fingerprint(of: item, file: file)
                    if let stored = previousState.entry(forKey: item.externalID),
                       stored.matches(fingerprint: fingerprint)
                    {
                        plan.unchanged.append((item.externalID, stored))
                    } else {
                        plan.pending.append(PendingMessage(item: item, file: file, fingerprint: fingerprint))
                    }
                }
                let rebuildLimit = min(plan.pending.count, rebuildCap)
                if envelope.hasRecipients, rebuildLimit > 0 {
                    plan.recipients = try MailEnvelopeReader.recipients(
                        connection,
                        rowIDs: plan.pending.prefix(rebuildLimit).map(\.item.primary.rowID),
                        schema: envelope.recipientSchema
                    )
                }
                return plan
            }
        } catch let failure as LocalLibraryReadFailure {
            throw Self.connectorError(for: failure)
        }
        let envelope = plan.envelope
        let pending = plan.pending
        let recipients = plan.recipients
        let rebuildLimit = min(pending.count, rebuildCap)

        var summary = AppleMailScanSummary()
        summary.eligibleMessages = envelope.items.count
        summary.skippedExcludedMailboxes = envelope.excludedMessageCount
        summary.skippedBeyondLimit = envelope.messagesBeyondLimit

        var newState = LibrarySyncState(formatVersion: Self.stateFormatVersion)
        var presentExternalIDs: [String] = []
        presentExternalIDs.reserveCapacity(envelope.items.count)
        for (externalID, entry) in plan.unchanged {
            newState.setEntry(entry, forKey: externalID)
            presentExternalIDs.append(externalID)
        }

        // Rebuild newest first, within the time budget.
        var documents: [ConnectorDocument] = []
        documents.reserveCapacity(rebuildLimit)
        for candidate in pending.prefix(rebuildLimit) {
            try Task.checkCancellation()
            if !documents.isEmpty, ContinuousClock.now >= deadline { break }
            let loaded: MailLoadedBody
            do {
                loaded = try loadBody(for: candidate.file)
            } catch let failure as LocalLibraryReadFailure {
                throw Self.connectorError(for: failure)
            }
            let item = candidate.item
            let status = Self.status(for: loaded, summary: item.primary.summary)
            switch status {
            case .full: summary.fullBodies += 1
            case .partial: summary.partialBodies += 1
            case .preview: summary.previewOnly += 1
            case .none: summary.headersOnly += 1
            }
            if loaded.wasUnreadable { summary.unreadableFiles += 1 }
            documents.append(
                Self.document(
                    connectorID: record.id,
                    item: item,
                    recipients: recipients[item.primary.rowID] ?? [],
                    content: loaded.content,
                    status: status,
                    timeZone: timeZone
                )
            )
            newState.setEntry(
                LibrarySyncState.Entry(fingerprint: candidate.fingerprint, status: status.rawValue),
                forKey: item.externalID
            )
            presentExternalIDs.append(item.externalID)
        }

        // Messages this scan had no time for keep their previous document, if any.
        for candidate in pending.dropFirst(documents.count) {
            summary.pendingMessages += 1
            if let stored = previousState.entry(forKey: candidate.item.externalID) {
                newState.setEntry(stored, forKey: candidate.item.externalID)
                presentExternalIDs.append(candidate.item.externalID)
            }
        }
        summary.rebuiltMessages = documents.count

        return (
            FileBackedSyncResult(
                changedDocuments: documents,
                presentExternalIDs: presentExternalIDs,
                fingerprints: newState.fileFingerprints
            ),
            summary
        )
    }

    /// What one read of the Envelope Index decided. Built inside the database
    /// closure, which only reads and may run twice.
    private struct ScanPlan {
        let envelope: MailEnvelopeSnapshot
        var unchanged: [(externalID: String, entry: LibrarySyncState.Entry)] = []
        var pending: [PendingMessage] = []
        var recipients: [Int64: [MailRecipient]] = [:]

        init(envelope: MailEnvelopeSnapshot) {
            self.envelope = envelope
        }
    }

    /// Mail keeps its index open while it runs. A lock is short-lived and the
    /// next scheduled sync retries, so it is reported as a wait, not a fault.
    static func connectorError(for failure: LocalLibraryReadFailure) -> ConnectorError {
        if failure == .locked {
            return .sourceUnavailable(
                "Apple Mail’s database was busy. Your indexed mail is unchanged and NotchBrain will try again at the next sync."
            )
        }
        return failure.connectorError(source: sourceName)
    }

    private struct PendingMessage {
        let item: MailEnvelopeItem
        let file: MailMessageFile?
        let fingerprint: UInt64
    }

    private static func fingerprint(of item: MailEnvelopeItem, file: MailMessageFile?) -> UInt64 {
        var hasher = StableHasher()
        hasher.combine(Int64(bitPattern: item.fingerprint))
        hasher.combine(Int64(file.map { $0.isPartial ? 1 : 2 } ?? 0))
        return hasher.value
    }

    private func loadBody(for file: MailMessageFile?) throws -> MailLoadedBody {
        guard let file else { return MailLoadedBody(content: nil, isPartial: false, wasUnreadable: false) }
        do {
            let data = try LocalLibraryFileReader.prefix(
                ofFileAtPath: file.path,
                maximumBytes: options.maximumMessageFileBytes
            )
            let content = MailMessageParser.parse(
                MailMessageParser.messageData(fromEMLX: data),
                bodyLimit: options.bodyLimit
            )
            return MailLoadedBody(content: content, isPartial: file.isPartial, wasUnreadable: false)
        } catch LocalLibraryReadFailure.permissionDenied {
            // Without Full Disk Access every file fails the same way; report
            // the source as needing permission rather than indexing previews.
            throw LocalLibraryReadFailure.permissionDenied
        } catch LocalLibraryReadFailure.missing {
            // Mail moved or removed the file between the lookup and the read.
            return MailLoadedBody(content: nil, isPartial: false, wasUnreadable: false)
        } catch {
            return MailLoadedBody(content: nil, isPartial: false, wasUnreadable: true)
        }
    }

    private static func status(for loaded: MailLoadedBody, summary: String) -> MailBodyStatus {
        if let content = loaded.content, !content.body.isEmpty {
            return loaded.isPartial ? .partial : .full
        }
        return summary.isEmpty ? .none : .preview
    }

    static func document(
        connectorID: UUID,
        item: MailEnvelopeItem,
        recipients: [MailRecipient],
        content: MailMessageContent?,
        status: MailBodyStatus,
        timeZone: TimeZone
    ) -> ConnectorDocument {
        let row = item.primary
        let subject = nonEmptyMailText(row.subject) ?? nonEmptyMailText(content?.subject ?? "") ?? "Untitled email"

        var senderAddress = row.senderAddress
        var senderName = row.senderName
        if senderAddress.isEmpty, senderName.isEmpty, let from = content?.from {
            (senderName, senderAddress) = MailMessageParser.splitAddress(from)
        }
        let senderDisplay = MailRecipient.display(name: senderName, address: senderAddress) ?? "Unknown sender"

        var toLine = recipientLine(recipients.filter { $0.kind == .to })
        var ccLine = recipientLine(recipients.filter { $0.kind == .cc })
        if recipients.isEmpty {
            toLine = nonEmptyMailText(content?.to ?? "")
            ccLine = nonEmptyMailText(content?.cc ?? "")
        }

        let received = row.received ?? row.sent
        let sent = row.sent ?? row.received
        let receivedParts = received.map { ZonedDateParts(date: $0, timeZone: timeZone) }

        var lines = ["Subject: \(subject)", "From: \(senderDisplay)"]
        if let toLine { lines.append("To: \(toLine)") }
        if let ccLine { lines.append("Cc: \(ccLine)") }
        if let receivedParts {
            lines.append("Date: \(receivedParts.longDate) \(receivedParts.clockTime) (\(receivedParts.iso8601))")
        }
        lines.append("Mailbox: \(row.mailbox.name)")
        lines.append("")
        switch status {
        case .full, .partial:
            lines.append(content?.body ?? "")
        case .preview:
            lines.append(row.summary)
        case .none:
            lines.append("No message text is stored on this Mac for this email.")
        }

        var metadata: [String: String] = [
            "sender": senderAddress.isEmpty ? senderDisplay : senderAddress,
            "mailbox": row.mailbox.name,
            "mailboxKind": row.mailbox.kind.rawValue,
            "messageID": row.messageIDHeader,
            "content": status.metadataValue,
        ]
        if !senderName.isEmpty { metadata["senderName"] = senderName }
        if let toLine { metadata["recipients"] = toLine }
        if let received { metadata["date"] = ZonedDateParts.utcInstant(received) }
        if let sent { metadata["sentDate"] = ZonedDateParts.utcInstant(sent) }

        return ConnectorDocument(
            connectorID: connectorID,
            externalID: item.externalID,
            title: subject,
            text: lines.joined(separator: "\n"),
            sourceLabel: "Apple Mail",
            createdAt: sent,
            modifiedAt: received,
            metadata: metadata
        )
    }

    private static func recipientLine(_ recipients: [MailRecipient]) -> String? {
        guard !recipients.isEmpty else { return nil }
        let listed = recipients.prefix(12).compactMap { MailRecipient.display(name: $0.name, address: $0.address) }
        guard !listed.isEmpty else { return nil }
        let remaining = recipients.count - listed.count
        return listed.joined(separator: ", ") + (remaining > 0 ? " and \(remaining) more" : "")
    }
}

/// How much of a message's text the index holds. Stored as the sync-state status.
enum MailBodyStatus: UInt8, Sendable {
    /// Neither a message file nor a preview.
    case none = 0
    /// Mail's preview only.
    case preview = 1
    /// A partially downloaded message file.
    case partial = 2
    /// The complete message file.
    case full = 3

    var metadataValue: String {
        switch self {
        case .none: "headers"
        case .preview: "preview"
        case .partial: "partial"
        case .full: "full"
        }
    }
}

struct MailRecipient: Equatable, Sendable {
    enum Kind: Sendable { case to, cc, bcc }

    let kind: Kind
    let address: String
    let name: String

    static func display(name: String, address: String) -> String? {
        switch (name.isEmpty, address.isEmpty) {
        case (true, true): nil
        case (true, false): address
        case (false, true): name
        case (false, false): name == address ? address : "\(name) <\(address)>"
        }
    }
}

private struct MailLoadedBody {
    let content: MailMessageContent?
    let isPartial: Bool
    let wasUnreadable: Bool
}

/// One `messages` row of the Envelope Index with its joined values.
struct MailEnvelopeRow: Equatable, Sendable {
    let rowID: Int64
    let subject: String
    let senderAddress: String
    let senderName: String
    let summary: String
    let mailbox: MailMailbox
    let received: Date?
    let sent: Date?
    let messageIDHeader: String
}

/// One message to index. `rows` holds every copy of it in indexed mailboxes,
/// preferred copy first.
struct MailEnvelopeItem: Equatable, Sendable {
    let externalID: String
    let rows: [MailEnvelopeRow]

    var primary: MailEnvelopeRow { rows[0] }

    /// Changes when anything the document shows from the envelope changes.
    var fingerprint: UInt64 {
        var hasher = StableHasher()
        let row = primary
        hasher.combine(row.rowID)
        hasher.combine(row.subject)
        hasher.combine(row.senderAddress)
        hasher.combine(row.senderName)
        hasher.combine(row.summary)
        hasher.combine(row.mailbox.url)
        hasher.combine(Int64(row.received?.timeIntervalSince1970 ?? -1))
        hasher.combine(Int64(row.sent?.timeIntervalSince1970 ?? -1))
        return hasher.value
    }
}

struct MailEnvelopeSnapshot: Sendable {
    /// Newest first.
    var items: [MailEnvelopeItem]
    var hasRecipients: Bool
    var recipientSchema: MailEnvelopeReader.RecipientSchema
    var excludedMessageCount: Int
    var messagesBeyondLimit: Int
}

/// Queries the Envelope Index. Mail's schema changes between macOS releases,
/// so every join is built from the tables, columns and foreign keys that the
/// database actually has, and anything missing degrades to an empty value.
enum MailEnvelopeReader {
    struct RecipientSchema: Sendable {
        var hasType = false
        var hasPosition = false
        var hasComment = false
    }

    static func snapshot(_ connection: LocalSQLiteConnection, messageLimit: Int) throws -> MailEnvelopeSnapshot {
        let messages = try columns(of: "messages", connection)
        guard !messages.isEmpty else {
            // Not an Envelope Index this version understands.
            throw LocalLibraryReadFailure.unreadable
        }
        let foreignKeys = try foreignKeyTargets(of: "messages", connection)
        let subjects = try columns(of: "subjects", connection)
        let addresses = try columns(of: "addresses", connection)
        let summaries = try columns(of: "summaries", connection)
        let mailboxColumns = try columns(of: "mailboxes", connection)
        let globalData = try columns(of: "message_global_data", connection)
        let senderAddresses = try columns(of: "sender_addresses", connection)
        let recipientColumns = try columns(of: "recipients", connection)

        var joins: [String] = []

        // Subject: an integer reference to `subjects`, or text in old stores.
        var subjectExpression = "''"
        if messages.contains("subject") {
            if subjects.contains("subject") {
                subjectExpression = "COALESCE(s.subject, '')"
                joins.append("LEFT JOIN subjects s ON s.ROWID = m.subject")
            } else {
                subjectExpression = "COALESCE(m.subject, '')"
            }
        }
        let prefixExpression = messages.contains("subject_prefix") ? "COALESCE(m.subject_prefix, '')" : "''"

        // Sender: `messages.sender` references `addresses` directly. The
        // `senders`/`sender_addresses` tables group addresses into contacts
        // and are only used when the schema says `sender` points there.
        var senderAddressExpression = "''"
        var senderNameExpression = "''"
        if messages.contains("sender"), addresses.contains("address") {
            let nameColumn = addresses.contains("comment") ? "comment" : nil
            if foreignKeys["sender"] == "senders", senderAddresses.contains("sender"), senderAddresses.contains("address") {
                let lookup = "FROM sender_addresses sa JOIN addresses a ON a.ROWID = sa.address WHERE sa.sender = m.sender ORDER BY sa.address LIMIT 1"
                senderAddressExpression = "COALESCE((SELECT a.address \(lookup)), '')"
                if let nameColumn {
                    senderNameExpression = "COALESCE((SELECT a.\(nameColumn) \(lookup)), '')"
                }
            } else {
                senderAddressExpression = "COALESCE(a.address, '')"
                if let nameColumn { senderNameExpression = "COALESCE(a.\(nameColumn), '')" }
                joins.append("LEFT JOIN addresses a ON a.ROWID = m.sender")
            }
        }

        var summaryExpression = "''"
        if messages.contains("summary"), summaries.contains("summary") {
            summaryExpression = "COALESCE(su.summary, '')"
            joins.append("LEFT JOIN summaries su ON su.ROWID = m.summary")
        }

        // Message-ID header, used to recognise copies of one message.
        var headerExpression = "''"
        if globalData.contains("message_id_header") {
            if messages.contains("global_message_id") {
                headerExpression = "COALESCE(g.message_id_header, '')"
                joins.append("LEFT JOIN message_global_data g ON g.ROWID = m.global_message_id")
            } else if messages.contains("message_id"), globalData.contains("message_id") {
                headerExpression = "COALESCE(g.message_id_header, '')"
                joins.append("LEFT JOIN message_global_data g ON g.message_id = m.message_id AND m.message_id != 0")
            }
        }

        let receivedExpression = messages.contains("date_received") ? "m.date_received" : "NULL"
        let sentExpression = messages.contains("date_sent") ? "m.date_sent" : "NULL"
        let orderExpression = "COALESCE(\(receivedExpression), \(sentExpression), 0)"

        // Mailbox policy.
        var mailboxes: [Int64: MailMailbox] = [:]
        let filtersByMailbox = messages.contains("mailbox") && mailboxColumns.contains("url")
        if filtersByMailbox {
            try connection.forEachRow("SELECT ROWID, COALESCE(url, '') FROM mailboxes") { row in
                guard let rowID = Int64(row.text(0)) else { return }
                mailboxes[rowID] = MailMailbox(url: row.text(1))
            }
        }
        let indexedIDs = mailboxes.filter { $0.value.kind.isIndexed }.keys.sorted()
        let excludedIDs = mailboxes.filter { !$0.value.kind.isIndexed }.keys.sorted()

        var conditions: [String] = []
        if messages.contains("deleted") { conditions.append("COALESCE(m.deleted, 0) = 0") }
        var indexedConditions = conditions
        var excludedConditions = conditions
        if filtersByMailbox {
            // A message whose mailbox row is gone has no known placement; keep it out.
            indexedConditions.append("m.mailbox IN (\(indexedIDs.map(String.init).joined(separator: ",")))")
            excludedConditions.append("m.mailbox IN (\(excludedIDs.map(String.init).joined(separator: ",")))")
        }
        func whereClause(_ conditions: [String]) -> String {
            conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND ")
        }

        let mailboxExpression = messages.contains("mailbox") ? "COALESCE(m.mailbox, 0)" : "0"
        let query = """
            SELECT m.ROWID, \(subjectExpression), \(prefixExpression), \(senderAddressExpression),
                   \(senderNameExpression), \(summaryExpression), \(mailboxExpression),
                   \(receivedExpression), \(sentExpression), \(headerExpression)
            FROM messages m
            \(joins.joined(separator: "\n"))
            \(whereClause(indexedConditions))
            ORDER BY \(orderExpression) DESC, m.ROWID DESC
            LIMIT \(max(0, messageLimit))
            """

        let unknownMailbox = MailMailbox(url: "")
        var rows: [MailEnvelopeRow] = []
        try connection.forEachRow(query) { row in
            guard let rowID = Int64(row.text(0)) else { return }
            let subject = row.text(1).trimmingCharacters(in: .whitespacesAndNewlines)
            let prefix = row.text(2)
            let mailbox = Int64(row.text(6)).flatMap { mailboxes[$0] } ?? unknownMailbox
            rows.append(
                MailEnvelopeRow(
                    rowID: rowID,
                    subject: (prefix + subject).trimmingCharacters(in: .whitespacesAndNewlines),
                    senderAddress: row.text(3).trimmingCharacters(in: .whitespacesAndNewlines),
                    senderName: row.text(4).trimmingCharacters(in: .whitespacesAndNewlines),
                    summary: row.text(5).trimmingCharacters(in: .whitespacesAndNewlines),
                    mailbox: mailbox,
                    received: date(fromEpochSeconds: row.text(7)),
                    sent: date(fromEpochSeconds: row.text(8)),
                    messageIDHeader: row.text(9).trimmingCharacters(in: .whitespacesAndNewlines)
                )
            )
        }

        func count(_ conditions: [String]) throws -> Int {
            var value = 0
            try connection.forEachRow("SELECT count(*) FROM messages m \(whereClause(conditions))") { row in
                value = Int(row.text(0)) ?? 0
            }
            return value
        }
        let indexedTotal = try count(indexedConditions)
        let excludedTotal = filtersByMailbox ? try count(excludedConditions) : 0

        return MailEnvelopeSnapshot(
            items: items(from: rows),
            hasRecipients: recipientColumns.contains("message") && recipientColumns.contains("address")
                && addresses.contains("address"),
            recipientSchema: RecipientSchema(
                hasType: recipientColumns.contains("type"),
                hasPosition: recipientColumns.contains("position"),
                hasComment: addresses.contains("comment")
            ),
            excludedMessageCount: excludedTotal,
            messagesBeyondLimit: max(0, indexedTotal - rows.count)
        )
    }

    /// Groups copies of one message (same Message-ID header) into one item,
    /// keeping newest-first order by each item's first appearance.
    static func items(from rows: [MailEnvelopeRow]) -> [MailEnvelopeItem] {
        var order: [String] = []
        var grouped: [String: [MailEnvelopeRow]] = [:]
        for row in rows {
            let externalID = row.messageIDHeader.isEmpty ? "mail-row-\(row.rowID)" : row.messageIDHeader
            if grouped[externalID] == nil { order.append(externalID) }
            grouped[externalID, default: []].append(row)
        }
        return order.map { externalID in
            let copies = (grouped[externalID] ?? []).sorted { lhs, rhs in
                if lhs.mailbox.kind.preference != rhs.mailbox.kind.preference {
                    return lhs.mailbox.kind.preference < rhs.mailbox.kind.preference
                }
                return lhs.rowID > rhs.rowID
            }
            return MailEnvelopeItem(externalID: externalID, rows: copies)
        }
    }

    static func recipients(
        _ connection: LocalSQLiteConnection,
        rowIDs: [Int64],
        schema: RecipientSchema
    ) throws -> [Int64: [MailRecipient]] {
        var result: [Int64: [MailRecipient]] = [:]
        let typeExpression = schema.hasType ? "COALESCE(r.type, 0)" : "0"
        let nameExpression = schema.hasComment ? "COALESCE(a.comment, '')" : "''"
        let positionOrder = schema.hasPosition ? ", r.position" : ""
        var start = 0
        while start < rowIDs.count {
            let chunk = rowIDs[start..<min(start + 500, rowIDs.count)]
            start += 500
            let query = """
                SELECT r.message, \(typeExpression), COALESCE(a.address, ''), \(nameExpression)
                FROM recipients r JOIN addresses a ON a.ROWID = r.address
                WHERE r.message IN (\(chunk.map(String.init).joined(separator: ",")))
                ORDER BY r.message, \(typeExpression)\(positionOrder), r.ROWID
                """
            try connection.forEachRow(query) { row in
                guard let message = Int64(row.text(0)) else { return }
                let kind: MailRecipient.Kind
                switch row.text(1) {
                case "1": kind = .cc
                case "2": kind = .bcc
                default: kind = .to
                }
                result[message, default: []].append(
                    MailRecipient(
                        kind: kind,
                        address: row.text(2).trimmingCharacters(in: .whitespacesAndNewlines),
                        name: row.text(3).trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                )
            }
        }
        return result
    }

    /// Lowercased column names; empty when the table does not exist.
    private static func columns(of table: String, _ connection: LocalSQLiteConnection) throws -> Set<String> {
        var names = Set<String>()
        try connection.forEachRow("PRAGMA table_info(\(table))") { row in
            names.insert(row.text(1).lowercased())
        }
        return names
    }

    /// Declared foreign keys of a table: lowercased column -> referenced table.
    private static func foreignKeyTargets(
        of table: String,
        _ connection: LocalSQLiteConnection
    ) throws -> [String: String] {
        var targets: [String: String] = [:]
        try connection.forEachRow("PRAGMA foreign_key_list(\(table))") { row in
            targets[row.text(3).lowercased()] = row.text(2).lowercased()
        }
        return targets
    }

    /// Envelope dates are Unix epoch seconds; zero and NULL mean "unknown".
    private static func date(fromEpochSeconds text: String) -> Date? {
        guard let seconds = Double(text), seconds > 0 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }
}

struct MailMessageFile: Equatable, Sendable {
    let path: String
    /// A `.partial.emlx`: headers and text, with attachments not downloaded.
    let isPartial: Bool

    var url: URL { URL(fileURLWithPath: path) }
}

/// Finds a message's `.emlx` file from its mailbox URL and ROWID:
/// `<root>/<account>/<mailbox>.mbox/<store>/Data/<d>/<d>/<d>/Messages/<ROWID>.emlx`,
/// where the digit folders are the ROWID's thousands, least significant first.
///
/// Each mailbox folder is listed once per scan to find its store folder; no
/// other directory is enumerated. Paths are built as strings because this
/// runs for every message on every sync.
struct MailMessageFileLocator {
    let rootURL: URL
    /// Paths of the folders that hold a mailbox's `Data` folder, by mailbox URL.
    private var storeFoldersByMailboxURL: [String: [String]] = [:]

    init(rootURL: URL) {
        self.rootURL = rootURL
    }

    /// The file of the first copy of the message that has one. Throws
    /// `LocalLibraryReadFailure.permissionDenied` when macOS refuses the lookup.
    mutating func file(for item: MailEnvelopeItem) throws -> MailMessageFile? {
        var partial: MailMessageFile?
        for row in item.rows {
            guard let file = try file(mailbox: row.mailbox, rowID: row.rowID) else { continue }
            if !file.isPartial { return file }
            partial = partial ?? file
        }
        return partial
    }

    mutating func file(mailbox: MailMailbox, rowID: Int64) throws -> MailMessageFile? {
        guard rowID > 0 else { return nil }
        let stores = try storeFolders(for: mailbox)
        guard !stores.isEmpty else { return nil }
        let digitPaths = Self.digitFolders(for: rowID).map { $0.isEmpty ? "" : $0.joined(separator: "/") + "/" }
        var partial: MailMessageFile?
        for store in stores {
            for digits in digitPaths {
                let prefix = "\(store)/Data/\(digits)Messages/\(rowID)"
                let full = prefix + ".emlx"
                if try LocalLibraryFileReader.exists(atPath: full) { return MailMessageFile(path: full, isPartial: false) }
                if partial == nil {
                    let candidate = prefix + ".partial.emlx"
                    if try LocalLibraryFileReader.exists(atPath: candidate) {
                        partial = MailMessageFile(path: candidate, isPartial: true)
                    }
                }
            }
        }
        return partial
    }

    /// Digit folder paths to try: the documented order first, then the
    /// reverse, in case a store version nests them the other way round.
    static func digitFolders(for rowID: Int64) -> [[String]] {
        let thousands = rowID / 1_000
        guard thousands > 0 else { return [[]] }
        let mostSignificantFirst = String(thousands).map(String.init)
        let leastSignificantFirst = Array(mostSignificantFirst.reversed())
        return leastSignificantFirst == mostSignificantFirst
            ? [leastSignificantFirst]
            : [leastSignificantFirst, mostSignificantFirst]
    }

    private mutating func storeFolders(for mailbox: MailMailbox) throws -> [String] {
        if let cached = storeFoldersByMailboxURL[mailbox.url] { return cached }
        let folders = try resolveStoreFolders(for: mailbox)
        storeFoldersByMailboxURL[mailbox.url] = folders
        return folders
    }

    private func resolveStoreFolders(for mailbox: MailMailbox) throws -> [String] {
        // Never let a mailbox name walk out of the Mail store.
        let components = [mailbox.account] + mailbox.pathComponents
        guard !mailbox.account.isEmpty, !mailbox.pathComponents.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") && !$0.contains("\0") })
        else { return [] }

        var mailboxFolder = rootURL.appendingPathComponent(mailbox.account, isDirectory: true)
        for component in mailbox.pathComponents {
            mailboxFolder.appendPathComponent(component + ".mbox", isDirectory: true)
        }
        let entries: Set<String>
        do {
            entries = try LocalLibraryFile.entryNames(inDirectory: mailboxFolder)
        } catch LocalLibraryReadFailure.permissionDenied {
            throw LocalLibraryReadFailure.permissionDenied
        } catch {
            return []
        }
        let mailboxPath = mailboxFolder.path
        var folders: [String] = []
        if entries.contains("Data") { folders.append(mailboxPath) }
        for entry in entries.sorted() where !entry.hasPrefix(".") && !entry.hasSuffix(".mbox") && entry != "Data" {
            let candidate = "\(mailboxPath)/\(entry)"
            if try LocalLibraryFileReader.exists(atPath: candidate + "/Data") {
                folders.append(candidate)
            }
        }
        return folders
    }
}

enum AppleMailStoreLocator {
    /// Mail keeps one store per format version; the newest wins.
    static func firstExistingDatabase(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL? {
        let mailURL = home.appending(path: "Library/Mail")
        let candidates = (7...14).reversed().map {
            mailURL.appending(path: "V\($0)/MailData/Envelope Index")
        }
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }
}

private func nonEmptyMailText(_ value: String) -> String? {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}

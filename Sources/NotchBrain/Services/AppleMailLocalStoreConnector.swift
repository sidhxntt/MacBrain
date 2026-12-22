import Foundation
import os

/// One mailbox row of Mail's Envelope Index, classified from its URL
/// (for example `imap://ACCOUNT-UUID/%5BGmail%5D/All%20Mail`).
struct MailMailbox: Equatable, Sendable {
    enum Kind: String, CaseIterable, Sendable {
        case inbox, sent, archive, user, trash, junk, drafts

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

    // Names as they appear in mailbox URLs: the IMAP special-use folders of
    // iCloud, Gmail ("[Gmail]/Bin", "[Gmail]/Spam", "[Gmail]/All Mail"),
    // Exchange ("Deleted Items", "Junk E-mail", "Sent Items") and Yahoo
    // ("Bulk Mail"). Matching is by whole path component, lowercased.
    private static let trashNames: Set<String> = [
        "trash", "bin", "deleted", "deleted messages", "deleted items", "deleted mail",
    ]
    private static let junkNames: Set<String> = [
        "junk", "spam", "junk e-mail", "junk email", "junk mail", "bulk", "bulk mail", "bulk e-mail",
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
        // A mailbox nested inside Trash, Junk or Drafts is treated as its parent.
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

/// Which mailboxes are indexed. One value, so changing the policy is one line.
struct MailboxPolicy: Equatable, Sendable {
    /// Mailbox kinds whose mail is left out of the index.
    var excludedKinds: Set<MailMailbox.Kind>

    /// Junk and Drafts are left out. Trash is indexed and labelled as Trash,
    /// because for some stores it is where nearly all the mail is.
    static let standard = MailboxPolicy(excludedKinds: [.junk, .drafts])

    func indexes(_ kind: MailMailbox.Kind) -> Bool {
        !excludedKinds.contains(kind)
    }
}

/// Counts for one Mail sync. Holds no message content, names or paths, so it is safe to log.
struct AppleMailScanSummary: Equatable, Sendable {
    /// Every row of the Envelope Index `messages` table.
    var envelopeRows = 0
    /// Rows left out because Mail has flagged them deleted (expunged).
    var excludedDeletedFlag = 0
    /// Rows left out because their mailbox row is missing, so their placement is unknown.
    var excludedUnknownMailbox = 0
    /// Remaining rows by the kind of mailbox they are in, indexed or not.
    var rowsByMailboxKind: [MailMailbox.Kind: Int] = [:]
    /// Rows left out by the mailbox policy, by kind.
    var excludedByMailboxKind: [MailMailbox.Kind: Int] = [:]
    /// Rows left out because they are older than the newest-first cap.
    var skippedBeyondLimit = 0
    /// Rows folded into another row with the same Message-ID header.
    var collapsedCopies = 0
    /// Messages to index: rows in indexed mailboxes after the cap and after folding copies.
    var eligibleMessages = 0
    /// Documents in the index once this scan is committed.
    var indexedMessages = 0
    /// Documents rebuilt by this scan.
    var rebuiltMessages = 0
    var fullBodies = 0
    var partialBodies = 0
    /// Messages indexed from Mail's preview because no message text could be read.
    var previewOnly = 0
    /// Messages with neither readable text nor a preview; indexed from headers only.
    var headersOnly = 0
    /// Message files that exist but could not be read, for any reason.
    var unreadableFiles = 0
    /// The part of `unreadableFiles` that macOS refused.
    var permissionDeniedFiles = 0
    /// Folder or file lookups that macOS refused.
    var permissionDeniedLookups = 0
    /// Mailboxes whose folder in the Mail store could not be found or listed.
    var unresolvedMailboxes = 0
    /// Messages still waiting for a later sync because this scan reached its budget.
    var pendingMessages = 0
    /// Unreadable message files read again by this scan.
    var retryAttempts = 0
    /// Unreadable message files whose next attempt is left to a later scan.
    var pendingRetries = 0
    var elapsedMilliseconds = 0

    /// Messages left out by the mailbox policy, all kinds together.
    var skippedExcludedMailboxes: Int { excludedByMailboxKind.values.reduce(0, +) }
}

/// Reads Apple Mail's local store: the Envelope Index for headers and mailbox
/// placement, and the `.emlx` files for message bodies.
///
/// Every sync reconciles the whole envelope (cheap) so mail that is deleted
/// or moved to an excluded mailbox leaves the index, but only reads message
/// files for mail that is new or changed since the previous sync.
struct AppleMailLocalStoreConnector: FileBackedSourceConnector {
    struct Options: Sendable {
        /// Newest messages kept, so recent mail is always present.
        var messageLimit = 20_000
        var mailboxPolicy = MailboxPolicy.standard
        var bodyLimit = MailMessageParser.defaultBodyLimit
        /// Bytes read from one message file. Text parts precede attachments.
        var maximumMessageFileBytes = 4 * 1024 * 1024
        /// A scan that runs longer stops rebuilding and resumes at the next
        /// sync, so a first sync of a large store cannot hit the sync timeout.
        var scanTimeBudget: Duration = .seconds(70)
        /// Bounds on what one scan hands to the index, and so on its memory:
        /// whichever is reached first ends the scan, and the next sync continues.
        var maximumRebuiltMessagesPerScan = 2_000
        var maximumRebuiltTextBytesPerScan = 64 * 1024 * 1024
        /// Message files that could not be read earlier are tried again, this
        /// many per scan, in rotation. They have their own allowance so that
        /// retries never take the place of mail that is not indexed yet.
        var maximumRetryAttemptsPerScan = 500
        /// Zone for date text; nil uses the system zone.
        var timeZone: TimeZone?

        init() {}
    }

    /// The source is reported as needing permission only when this many
    /// message files were refused in one scan and none could be read. A few
    /// refused files (wrong ownership after a restore) are just unreadable.
    static let systematicDenialThreshold = 20
    /// ROWID of the last unreadable file retried, where the next scan's rotation continues.
    static let retryCursorAttribute = "retryCursor"
    /// Set while documents of the index written before this connector kept
    /// state may still be waiting for a scan to rebuild them.
    static let legacyBackfillAttribute = "legacyBackfill"

    /// Envelope items checked between two heartbeats.
    static let heartbeatItemInterval = 500
    /// The fingerprints are one packed sync state, and a budgeted scan lists
    /// messages it has not rebuilt yet as present.
    var fingerprintsListEveryPresentDocument: Bool { false }
    /// Bump when the document format changes, to rebuild every document.
    static let stateFormatVersion = 2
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
        Self.logger.notice("\(Self.logLine(for: outcome.summary), privacy: .public)")
        return outcome.result
    }

    /// The diagnostic line for one scan: counts only, no content, names or paths.
    static func logLine(for summary: AppleMailScanSummary) -> String {
        func rows(_ kind: MailMailbox.Kind) -> Int { summary.rowsByMailboxKind[kind] ?? 0 }
        func excluded(_ kind: MailMailbox.Kind) -> Int { summary.excludedByMailboxKind[kind] ?? 0 }
        return [
            "Mail scan: envelope_rows \(summary.envelopeRows)",
            "rows_inbox \(rows(.inbox))", "rows_sent \(rows(.sent))", "rows_archive \(rows(.archive))",
            "rows_user \(rows(.user))", "rows_trash \(rows(.trash))", "rows_junk \(rows(.junk))",
            "rows_drafts \(rows(.drafts))",
            "excluded_trash \(excluded(.trash))", "excluded_junk \(excluded(.junk))",
            "excluded_drafts \(excluded(.drafts))", "excluded_deleted_flag \(summary.excludedDeletedFlag)",
            "excluded_unknown_mailbox \(summary.excludedUnknownMailbox)",
            "beyond_limit \(summary.skippedBeyondLimit)", "collapsed_copies \(summary.collapsedCopies)",
            "eligible \(summary.eligibleMessages)", "indexed \(summary.indexedMessages)",
            "rebuilt \(summary.rebuiltMessages)", "full \(summary.fullBodies)",
            "partial \(summary.partialBodies)", "preview \(summary.previewOnly)",
            "headers_only \(summary.headersOnly)", "unreadable_files \(summary.unreadableFiles)",
            "denied_files \(summary.permissionDeniedFiles)", "denied_lookups \(summary.permissionDeniedLookups)",
            "unresolved_mailboxes \(summary.unresolvedMailboxes)", "pending \(summary.pendingMessages)",
            "retry_attempts \(summary.retryAttempts)", "pending_retries \(summary.pendingRetries)",
            "elapsed_ms \(summary.elapsedMilliseconds)",
        ].joined(separator: ", ")
    }

    /// `scan` plus the counts it logs.
    func scanReportingSummary(
        record: ConnectorRecord
    ) throws -> (result: FileBackedSyncResult, summary: AppleMailScanSummary) {
        guard let databaseURL = databaseLocator() else {
            throw ConnectorError.sourceUnavailable("Apple Mail’s local index is unavailable on this Mac.")
        }
        let startedAt = ContinuousClock.now
        let deadline = startedAt.advanced(by: options.scanTimeBudget)
        let timeZone = options.timeZone ?? .current
        let previousState = LibrarySyncState(
            fileFingerprints: record.configuration.fileFingerprints,
            formatVersion: Self.stateFormatVersion
        )

        // `.../Mail/V10/MailData/Envelope Index` -> `.../Mail/V10`
        let storeRootURL = databaseURL.deletingLastPathComponent().deletingLastPathComponent()
        let rebuildCap = max(0, options.maximumRebuiltMessagesPerScan)
        let messageLimit = options.messageLimit
        let policy = options.mailboxPolicy

        let retryCap = max(0, options.maximumRetryAttemptsPerScan)
        let storedRetryCursor = previousState.attributes[Self.retryCursorAttribute].flatMap { Int64($0) }
        // Documents exist that the stored state does not describe: the index
        // written before this connector kept state, or a state that was lost.
        let backfillsLegacy = (previousState.count == 0 && record.documentCount > 0)
            || previousState.attributes[Self.legacyBackfillAttribute] == "1"

        // One open of the Envelope Index and one read transaction, so the
        // rows and the counts describe the same moment: read the envelope,
        // decide which messages need rebuilding, fetch recipients for those.
        let plan: ScanPlan
        do {
            plan = try LocalSQLiteAccess.withDatabase(at: databaseURL, options: sqliteOptions) { connection in
                try connection.forEachRow("BEGIN") { _ in }
                defer { try? connection.forEachRow("ROLLBACK") { _ in } }

                let envelope = try MailEnvelopeReader.snapshot(connection, messageLimit: messageLimit, policy: policy)
                var files = MailMessageFileLocator(rootURL: storeRootURL)
                var plan = ScanPlan(envelope: envelope)
                var retries: [PendingMessage] = []
                // The fingerprint covers the envelope values and which message
                // file exists, so a body that arrives later (or a partial
                // download that completes) rebuilds the document, and nothing else does.
                for (index, item) in envelope.items.enumerated() {
                    // Each lookup may touch the disk. The sync watchdog needs
                    // a sign of life well inside its stall window.
                    if index.isMultiple(of: Self.heartbeatItemInterval) {
                        try Task.checkCancellation()
                        SyncHeartbeat.beat(SyncProgress(
                            activity: "Checking mail",
                            completed: index,
                            total: envelope.items.count
                        ))
                    }
                    let file = files.file(for: item)
                    let fingerprint = Self.fingerprint(of: item, file: file)
                    let stored = previousState.entry(forKey: item.externalID)
                    if let stored, stored.matches(fingerprint: fingerprint) {
                        if stored.needsRetry {
                            // Indexed from a fallback because its file could not be read: try again.
                            retries.append(PendingMessage(item: item, file: file, fingerprint: fingerprint, retrying: stored))
                        } else {
                            plan.unchanged.append((item.externalID, stored))
                            if let file, plan.readablePathSamples.count < 5 {
                                plan.readablePathSamples.append(file.path)
                            }
                        }
                    } else {
                        plan.fresh.append(PendingMessage(item: item, file: file, fingerprint: fingerprint, retrying: nil))
                    }
                }
                plan.permissionDeniedLookups = files.permissionDeniedLookups
                plan.unresolvedMailboxes = files.unresolvedMailboxCount

                // Retries are taken in rotation, so that with more unreadable
                // files than one scan retries, every one of them gets its turn.
                // The rotation follows ROWID, newest first, and continues after
                // the last one tried, so files that become readable (and leave
                // the list) or newly unreadable ones do not make it skip any.
                retries.sort { $0.item.primary.rowID > $1.item.primary.rowID }
                if !retries.isEmpty {
                    let start = storedRetryCursor.flatMap { cursor in
                        retries.firstIndex { $0.item.primary.rowID < cursor }
                    } ?? 0
                    let rotated = Array(retries[start...] + retries[..<start])
                    plan.retryWindow = Array(rotated.prefix(retryCap))
                    plan.deferredRetries = Array(rotated.dropFirst(retryCap))
                }

                // Identifiers the earlier index gave the messages this
                // connector has no state for, so their documents can be kept.
                if backfillsLegacy {
                    let untracked = plan.fresh
                        .filter { previousState.entry(forKey: $0.item.externalID) == nil }
                        .flatMap { $0.item.rows.map(\.rowID) }
                    plan.legacyExternalIDs = try MailEnvelopeReader.legacyExternalIDs(connection, rowIDs: untracked)
                }

                let freshLimit = min(plan.fresh.count, rebuildCap)
                let rowIDs = plan.fresh.prefix(freshLimit).map(\.item.primary.rowID)
                    + plan.retryWindow.map(\.item.primary.rowID)
                if envelope.hasRecipients, !rowIDs.isEmpty {
                    plan.recipients = try MailEnvelopeReader.recipients(
                        connection,
                        rowIDs: rowIDs,
                        schema: envelope.recipientSchema
                    )
                }
                return plan
            }
        } catch let failure as LocalLibraryReadFailure {
            throw Self.connectorError(for: failure)
        }
        let envelope = plan.envelope
        let recipients = plan.recipients
        let freshLimit = min(plan.fresh.count, rebuildCap)

        var summary = AppleMailScanSummary()
        summary.envelopeRows = envelope.totalRows
        summary.excludedDeletedFlag = envelope.deletedFlagRows
        summary.excludedUnknownMailbox = envelope.unknownMailboxRows
        summary.rowsByMailboxKind = envelope.rowsByMailboxKind
        summary.excludedByMailboxKind = envelope.rowsByMailboxKind.filter { !policy.indexes($0.key) && $0.value > 0 }
        summary.skippedBeyondLimit = envelope.messagesBeyondLimit
        summary.collapsedCopies = envelope.collapsedCopies
        summary.eligibleMessages = envelope.items.count
        summary.permissionDeniedLookups = plan.permissionDeniedLookups
        summary.unresolvedMailboxes = plan.unresolvedMailboxes

        var newState = LibrarySyncState(formatVersion: Self.stateFormatVersion)
        for (externalID, entry) in plan.unchanged {
            newState.setEntry(entry, forKey: externalID)
        }

        var documents: [ConnectorDocument] = []
        documents.reserveCapacity(min(freshLimit + plan.retryWindow.count, 4_096))
        var rebuiltTextBytes = 0
        var successfulReads = 0
        var attempts = 0
        /// True when the scan should stop taking on more work.
        func budgetIsSpent() -> Bool {
            attempts > 0
                && (ContinuousClock.now >= deadline || rebuiltTextBytes >= options.maximumRebuiltTextBytesPerScan)
        }
        /// Reads the candidate's file and, unless it is a retry that failed
        /// again, rebuilds its document.
        let plannedReads = min(plan.fresh.count, freshLimit) + plan.retryWindow.count
        func process(_ candidate: PendingMessage) {
            // One beat per message read: a slow disk or a large body still
            // shows the watchdog the scan is moving.
            SyncHeartbeat.beat(SyncProgress(activity: "Reading mail", completed: attempts, total: plannedReads))
            attempts += 1
            let item = candidate.item
            let loaded = loadBody(for: candidate.file)
            switch loaded.outcome {
            case .read:
                successfulReads += 1
            case .permissionDenied:
                summary.unreadableFiles += 1
                summary.permissionDeniedFiles += 1
            case .unreadable:
                summary.unreadableFiles += 1
            case .noFile:
                break
            }
            if let stored = candidate.retrying, loaded.outcome.isFailure {
                // Still unreadable: the document indexed from the fallback stands as it is.
                newState.setEntry(stored, forKey: item.externalID)
                return
            }

            let status = Self.status(for: loaded, summary: item.primary.summary)
            switch status {
            case .full: summary.fullBodies += 1
            case .partial: summary.partialBodies += 1
            case .preview: summary.previewOnly += 1
            case .none: summary.headersOnly += 1
            }
            let document = Self.document(
                connectorID: record.id,
                item: item,
                recipients: recipients[item.primary.rowID] ?? [],
                content: loaded.content,
                status: status,
                timeZone: timeZone
            )
            rebuiltTextBytes += document.text.utf8.count
            documents.append(document)
            // A failed read is remembered as "retry", not as final, so the
            // body is picked up once the file can be read.
            newState.setEntry(
                LibrarySyncState.Entry(fingerprint: candidate.fingerprint, needsRetry: loaded.outcome.isFailure),
                forKey: item.externalID
            )
        }

        // New and changed mail first, newest first, within the time, count and size budgets.
        var processedFresh = 0
        for candidate in plan.fresh.prefix(freshLimit) {
            try Task.checkCancellation()
            if budgetIsSpent() { break }
            process(candidate)
            processedFresh += 1
        }
        // Mail this scan did not reach keeps its previous state, if any.
        for candidate in plan.fresh.dropFirst(processedFresh) {
            summary.pendingMessages += 1
            if let stored = previousState.entry(forKey: candidate.item.externalID) {
                newState.setEntry(stored, forKey: candidate.item.externalID)
            }
        }

        // Then the retries, which have their own allowance: a file that
        // fails again costs no part of the allowance for new mail.
        var attemptedRetries = 0
        for candidate in plan.retryWindow {
            try Task.checkCancellation()
            if budgetIsSpent() { break }
            process(candidate)
            attemptedRetries += 1
        }
        for candidate in plan.retryWindow.dropFirst(attemptedRetries) + plan.deferredRetries {
            if let stored = candidate.retrying { newState.setEntry(stored, forKey: candidate.item.externalID) }
        }
        summary.retryAttempts = attemptedRetries
        summary.pendingRetries = plan.retryWindow.count + plan.deferredRetries.count - attemptedRetries
        if attemptedRetries > 0 {
            newState.attributes[Self.retryCursorAttribute] = String(plan.retryWindow[attemptedRetries - 1].item.primary.rowID)
        } else if summary.pendingRetries > 0, let storedRetryCursor {
            newState.attributes[Self.retryCursorAttribute] = String(storedRetryCursor)
        }

        // A handful of refused files is an oddity; every file refused means
        // the app has lost access to the store.
        if summary.permissionDeniedFiles >= Self.systematicDenialThreshold, successfulReads == 0,
           !plan.readablePathSamples.contains(where: Self.canRead)
        {
            throw LocalLibraryReadFailure.permissionDenied.connectorError(source: Self.sourceName)
        }

        // Every message the envelope lists is reported as present, whether or
        // not this connector has rebuilt it yet, so mail that an earlier index
        // or a lost state left behind stays searchable until a scan reaches it
        // instead of vanishing meanwhile. A listed identifier with no document
        // is ignored by the commit.
        var presentExternalIDs = envelope.items.map(\.externalID)
        // The earlier index used the same scheme (Message-ID header, else
        // `mail-row-<ROWID>`), but found the header through another join and
        // kept one document per row. For messages not rebuilt yet, the
        // identifiers it would have given each row are listed too; once a
        // message is rebuilt they are not, and its old document goes.
        if backfillsLegacy {
            var listed = Set(presentExternalIDs)
            var untrackedRemain = false
            for candidate in plan.fresh.dropFirst(processedFresh)
                where previousState.entry(forKey: candidate.item.externalID) == nil
            {
                untrackedRemain = true
                for row in candidate.item.rows {
                    for legacyID in plan.legacyExternalIDs[row.rowID] ?? ["mail-row-\(row.rowID)"]
                        where listed.insert(legacyID).inserted
                    {
                        presentExternalIDs.append(legacyID)
                    }
                }
            }
            if untrackedRemain {
                newState.attributes[Self.legacyBackfillAttribute] = "1"
            }
        }

        summary.rebuiltMessages = documents.count
        summary.indexedMessages = newState.count
        let elapsed = ContinuousClock.now - startedAt
        summary.elapsedMilliseconds = Int(elapsed.components.seconds) * 1_000
            + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)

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
        /// New and changed mail, newest first.
        var fresh: [PendingMessage] = []
        /// Unreadable files to read again in this scan, and those left for a later one.
        var retryWindow: [PendingMessage] = []
        var deferredRetries: [PendingMessage] = []
        /// ROWID -> identifiers the index written before this connector kept state gave that row.
        var legacyExternalIDs: [Int64: [String]] = [:]
        var recipients: [Int64: [MailRecipient]] = [:]
        /// A few message files that were read by an earlier sync, to tell a
        /// store that has become unreadable from a few unreadable files.
        var readablePathSamples: [String] = []
        var permissionDeniedLookups = 0
        var unresolvedMailboxes = 0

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
        /// The stored entry when the document exists and only its file read is being retried.
        let retrying: LibrarySyncState.Entry?
    }

    private static func fingerprint(of item: MailEnvelopeItem, file: MailMessageFile?) -> UInt64 {
        var hasher = StableHasher()
        hasher.combine(Int64(bitPattern: item.fingerprint))
        hasher.combine(Int64(file.map { $0.isPartial ? 1 : 2 } ?? 0))
        return hasher.value
    }

    private static func canRead(_ path: String) -> Bool {
        (try? LocalLibraryFileReader.prefix(ofFileAtPath: path, maximumBytes: 1)) != nil
    }

    /// Reads and parses a message file. A file that cannot be read is an
    /// outcome, not an error: the message is then indexed from its preview.
    private func loadBody(for file: MailMessageFile?) -> MailLoadedBody {
        guard let file else { return MailLoadedBody(content: nil, isPartial: false, outcome: .noFile) }
        do {
            let data = try LocalLibraryFileReader.prefix(
                ofFileAtPath: file.path,
                maximumBytes: options.maximumMessageFileBytes
            )
            let content = MailMessageParser.parse(
                MailMessageParser.messageData(fromEMLX: data),
                bodyLimit: options.bodyLimit
            )
            return MailLoadedBody(content: content, isPartial: file.isPartial, outcome: .read)
        } catch LocalLibraryReadFailure.permissionDenied {
            return MailLoadedBody(content: nil, isPartial: false, outcome: .permissionDenied)
        } catch LocalLibraryReadFailure.missing {
            // Mail moved or removed the file between the lookup and the read;
            // the next sync sees that through the fingerprint.
            return MailLoadedBody(content: nil, isPartial: false, outcome: .noFile)
        } catch {
            return MailLoadedBody(content: nil, isPartial: false, outcome: .unreadable)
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
        // Trash is indexed, so the text says so and an answer can too.
        lines.append(
            row.mailbox.kind == .trash
                ? "Mailbox: \(row.mailbox.name) (this email is in the Trash)"
                : "Mailbox: \(row.mailbox.name)"
        )
        switch status {
        case .full, .partial:
            lines.append("")
            lines.append(content?.body ?? "")
        case .preview:
            lines.append("")
            lines.append(row.summary)
        case .none:
            // Headers only. `content: headers` in the metadata records that;
            // a placeholder sentence would only add noise to the index.
            break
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
        if let received { metadata["date"] = ConnectorMetadataDate.instantString(received) }
        if let sent { metadata["sentDate"] = ConnectorMetadataDate.instantString(sent) }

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

/// How much of a message's text the index holds.
enum MailBodyStatus: Sendable {
    /// Neither a message file nor a preview.
    case none
    /// Mail's preview only.
    case preview
    /// A partially downloaded message file.
    case partial
    /// The complete message file.
    case full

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
    enum Outcome {
        case read
        case noFile
        case permissionDenied
        case unreadable

        var isFailure: Bool { self == .permissionDenied || self == .unreadable }
    }

    let content: MailMessageContent?
    let isPartial: Bool
    let outcome: Outcome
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
    /// Every row of `messages`.
    var totalRows: Int
    /// Rows Mail has flagged deleted.
    var deletedFlagRows: Int
    /// Rows whose mailbox row is missing.
    var unknownMailboxRows: Int
    /// The other rows by mailbox kind, whether indexed or not.
    var rowsByMailboxKind: [MailMailbox.Kind: Int]
    var messagesBeyondLimit: Int
    /// Rows folded into another row with the same Message-ID header.
    var collapsedCopies: Int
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

    static func snapshot(
        _ connection: LocalSQLiteConnection,
        messageLimit: Int,
        policy: MailboxPolicy = .standard
    ) throws -> MailEnvelopeSnapshot {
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
        let indexedIDs = mailboxes.filter { policy.indexes($0.value.kind) }.keys.sorted()

        var conditions: [String] = []
        if messages.contains("deleted") { conditions.append("COALESCE(m.deleted, 0) = 0") }
        var indexedConditions = conditions
        if filtersByMailbox {
            // A message whose mailbox row is gone has no known placement; keep it out.
            indexedConditions.append("m.mailbox IN (\(indexedIDs.map(String.init).joined(separator: ",")))")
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

        // Counts for the scan summary, from the same read transaction as the rows.
        func count(_ conditions: [String]) throws -> Int {
            var value = 0
            try connection.forEachRow("SELECT count(*) FROM messages m \(whereClause(conditions))") { row in
                value = Int(row.text(0)) ?? 0
            }
            return value
        }
        let totalRows = try count([])
        let liveRows = try count(conditions)
        var rowsByMailboxKind: [MailMailbox.Kind: Int] = [:]
        var unknownMailboxRows = 0
        if filtersByMailbox {
            try connection.forEachRow(
                "SELECT COALESCE(m.mailbox, 0), count(*) FROM messages m \(whereClause(conditions)) GROUP BY 1"
            ) { row in
                let rowCount = Int(row.text(1)) ?? 0
                if let mailbox = Int64(row.text(0)).flatMap({ mailboxes[$0] }) {
                    rowsByMailboxKind[mailbox.kind, default: 0] += rowCount
                } else {
                    unknownMailboxRows += rowCount
                }
            }
        } else {
            // No mailbox information: every live row is indexed as an ordinary mailbox.
            rowsByMailboxKind[.user] = liveRows
        }
        let indexedTotal = rowsByMailboxKind.filter { policy.indexes($0.key) }.values.reduce(0, +)
        let groupedItems = items(from: rows)

        return MailEnvelopeSnapshot(
            items: groupedItems,
            hasRecipients: recipientColumns.contains("message") && recipientColumns.contains("address")
                && addresses.contains("address"),
            recipientSchema: RecipientSchema(
                hasType: recipientColumns.contains("type"),
                hasPosition: recipientColumns.contains("position"),
                hasComment: addresses.contains("comment")
            ),
            totalRows: totalRows,
            deletedFlagRows: max(0, totalRows - liveRows),
            unknownMailboxRows: unknownMailboxRows,
            rowsByMailboxKind: rowsByMailboxKind,
            messagesBeyondLimit: max(0, indexedTotal - rows.count),
            collapsedCopies: rows.count - groupedItems.count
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

    /// The identifiers the index written before this connector kept state
    /// gave these rows: the trimmed Message-ID header found through
    /// `message_global_data.message_id`, else `mail-row-<ROWID>`.
    static func legacyExternalIDs(
        _ connection: LocalSQLiteConnection,
        rowIDs: [Int64]
    ) throws -> [Int64: [String]] {
        var result: [Int64: [String]] = [:]
        guard !rowIDs.isEmpty else { return result }
        let messages = try columns(of: "messages", connection)
        let globalData = try columns(of: "message_global_data", connection)
        let joinsHeader = messages.contains("message_id")
            && globalData.contains("message_id") && globalData.contains("message_id_header")
        guard joinsHeader else {
            for rowID in rowIDs { result[rowID] = ["mail-row-\(rowID)"] }
            return result
        }
        var start = 0
        while start < rowIDs.count {
            let chunk = rowIDs[start..<min(start + 500, rowIDs.count)]
            start += 500
            let query = """
                SELECT m.ROWID, COALESCE(g.message_id_header, '')
                FROM messages m
                LEFT JOIN message_global_data g ON g.message_id = m.message_id
                WHERE m.ROWID IN (\(chunk.map(String.init).joined(separator: ",")))
                """
            try connection.forEachRow(query) { row in
                guard let rowID = Int64(row.text(0)) else { return }
                let header = row.text(1).trimmingCharacters(in: .whitespacesAndNewlines)
                result[rowID, default: []].append(header.isEmpty ? "mail-row-\(rowID)" : header)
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

    /// Envelope dates are Unix epoch seconds; zero and NULL mean "unknown",
    /// and so does a corrupt value outside the years a date can be shown in.
    private static func date(fromEpochSeconds text: String) -> Date? {
        guard let seconds = Double(text), seconds > 0, seconds < 253_402_300_800 else { return nil }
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
///
/// A folder or file that macOS will not show is treated as not found and
/// counted: the message is indexed from its preview, and the source keeps working.
struct MailMessageFileLocator {
    let rootURL: URL
    /// Lookups that macOS refused (a mailbox folder listing or a file check).
    private(set) var permissionDeniedLookups = 0
    /// Mailboxes whose folder could not be found or listed.
    private(set) var unresolvedMailboxCount = 0
    /// Paths of the folders that hold a mailbox's `Data` folder, by mailbox URL.
    private var storeFoldersByMailboxURL: [String: [String]] = [:]

    init(rootURL: URL) {
        self.rootURL = rootURL
    }

    /// The file of the first copy of the message that has one.
    mutating func file(for item: MailEnvelopeItem) -> MailMessageFile? {
        var partial: MailMessageFile?
        for row in item.rows {
            guard let file = file(mailbox: row.mailbox, rowID: row.rowID) else { continue }
            if !file.isPartial { return file }
            partial = partial ?? file
        }
        return partial
    }

    mutating func file(mailbox: MailMailbox, rowID: Int64) -> MailMessageFile? {
        guard rowID > 0 else { return nil }
        let stores = storeFolders(for: mailbox)
        guard !stores.isEmpty else { return nil }
        let digitPaths = Self.digitFolders(for: rowID).map { $0.isEmpty ? "" : $0.joined(separator: "/") + "/" }
        var partial: MailMessageFile?
        for store in stores {
            for digits in digitPaths {
                let prefix = "\(store)/Data/\(digits)Messages/\(rowID)"
                let full = prefix + ".emlx"
                if exists(full) { return MailMessageFile(path: full, isPartial: false) }
                if partial == nil {
                    let candidate = prefix + ".partial.emlx"
                    if exists(candidate) { partial = MailMessageFile(path: candidate, isPartial: true) }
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

    private mutating func exists(_ path: String) -> Bool {
        switch LocalLibraryFileReader.presence(atPath: path) {
        case .present:
            return true
        case .missing:
            return false
        case .permissionDenied:
            permissionDeniedLookups += 1
            return false
        }
    }

    private mutating func storeFolders(for mailbox: MailMailbox) -> [String] {
        if let cached = storeFoldersByMailboxURL[mailbox.url] { return cached }
        let folders = resolveStoreFolders(for: mailbox)
        storeFoldersByMailboxURL[mailbox.url] = folders
        if folders.isEmpty, !mailbox.url.isEmpty { unresolvedMailboxCount += 1 }
        return folders
    }

    private mutating func resolveStoreFolders(for mailbox: MailMailbox) -> [String] {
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
            permissionDeniedLookups += 1
            return []
        } catch {
            return []
        }
        let mailboxPath = mailboxFolder.path
        var folders: [String] = []
        if entries.contains("Data") { folders.append(mailboxPath) }
        for entry in entries.sorted() where !entry.hasPrefix(".") && !entry.hasSuffix(".mbox") && entry != "Data" {
            let candidate = "\(mailboxPath)/\(entry)"
            if exists(candidate + "/Data") { folders.append(candidate) }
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

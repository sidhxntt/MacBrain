import Foundation
import os

/// Extracts the plain text of a Messages `attributedBody` value.
///
/// Since macOS 13 most messages store their text only in this column, as an
/// `NSAttributedString` archived in the legacy typedstream format. The text is
/// read straight out of the archive bytes rather than with `NSUnarchiver`:
/// that class is deprecated and instantiates whatever classes the archive
/// names, which is not something to do with content that other people sent.
enum MessagesAttributedBodyDecoder {
    static func plainText(from data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        let bytes = [UInt8](data)
        if bytes.starts(with: Array("bplist".utf8)) {
            return keyedArchiveText(from: data)
        }
        return typedStreamText(from: bytes)
    }

    /// Some rows hold a keyed archive instead. Secure coding limits decoding
    /// to the classes an attributed string is made of.
    private static func keyedArchiveText(from data: Data) -> String? {
        let allowed: [AnyClass] = [
            NSAttributedString.self, NSMutableAttributedString.self, NSString.self, NSMutableString.self,
            NSDictionary.self, NSArray.self, NSNumber.self, NSData.self, NSURL.self, NSDate.self,
        ]
        guard let object = try? NSKeyedUnarchiver.unarchivedObject(ofClasses: allowed, from: data) else {
            return nil
        }
        if let attributed = object as? NSAttributedString { return attributed.string }
        return object as? String
    }

    /// In a typedstream the attributed string's backing `NSString` is the
    /// first object after the class chain: the class name, then the type tag
    /// `+` (a byte string), then a length-prefixed UTF-8 run.
    private static func typedStreamText(from bytes: [UInt8]) -> String? {
        guard firstIndex(of: Array("streamtyped".utf8), in: bytes, from: 0, limit: 32) != nil
            || firstIndex(of: Array("typedstream".utf8), in: bytes, from: 0, limit: 32) != nil
        else { return nil }
        let isLittleEndian = firstIndex(of: Array("streamtyped".utf8), in: bytes, from: 0, limit: 32) != nil

        guard let classIndex = firstIndex(of: Array("NSString".utf8), in: bytes, from: 0, limit: bytes.count) else {
            return nil
        }
        let searchStart = classIndex + 8
        // "new string of length one: +", or just the length-one "+" when the
        // tag is written without the new-string marker.
        let tagEnd: Int
        if let index = firstIndex(of: [0x84, 0x01, 0x2B], in: bytes, from: searchStart, limit: searchStart + 64) {
            tagEnd = index + 3
        } else if let index = firstIndex(of: [0x01, 0x2B], in: bytes, from: searchStart, limit: searchStart + 64) {
            tagEnd = index + 2
        } else {
            return nil
        }

        if let run = lengthPrefixedRun(in: bytes, at: tagEnd, isLittleEndian: isLittleEndian),
           let text = String(bytes: bytes[run], encoding: .utf8)
        {
            return text
        }
        // The length could not be trusted; fall back to the end-of-object marker.
        guard tagEnd < bytes.count,
              let end = firstIndex(of: [0x86, 0x84], in: bytes, from: tagEnd, limit: bytes.count)
        else { return nil }
        var start = tagEnd
        // Skip the length bytes that precede the text.
        switch bytes[start] {
        case 0x81: start += 3
        case 0x82: start += 5
        default: start += 1
        }
        guard start < end else { return nil }
        return String(bytes: bytes[start..<end], encoding: .utf8)
    }

    /// Typedstream integers: one byte, or `0x81` + 16 bits, or `0x82` + 32 bits.
    private static func lengthPrefixedRun(in bytes: [UInt8], at offset: Int, isLittleEndian: Bool) -> Range<Int>? {
        guard offset < bytes.count else { return nil }
        var length = 0
        var start = offset + 1
        switch bytes[offset] {
        case 0x81:
            guard offset + 2 < bytes.count else { return nil }
            let first = Int(bytes[offset + 1]), second = Int(bytes[offset + 2])
            length = isLittleEndian ? first | second << 8 : first << 8 | second
            start = offset + 3
        case 0x82:
            guard offset + 4 < bytes.count else { return nil }
            let parts = (1...4).map { Int(bytes[offset + $0]) }
            length = isLittleEndian
                ? parts[0] | parts[1] << 8 | parts[2] << 16 | parts[3] << 24
                : parts[0] << 24 | parts[1] << 16 | parts[2] << 8 | parts[3]
            start = offset + 5
        case 0x00...0x7F:
            length = Int(bytes[offset])
        default:
            return nil
        }
        guard length >= 0, start + length <= bytes.count else { return nil }
        return start..<(start + length)
    }

    private static func firstIndex(of pattern: [UInt8], in bytes: [UInt8], from start: Int, limit: Int) -> Int? {
        let end = min(limit, bytes.count) - pattern.count
        guard start <= end else { return nil }
        var index = start
        while index <= end {
            if bytes[index] == pattern[0] {
                var matched = true
                for offset in 1..<pattern.count where bytes[index + offset] != pattern[offset] {
                    matched = false
                    break
                }
                if matched { return index }
            }
            index += 1
        }
        return nil
    }
}

/// Counts for one Messages sync. Holds no message content, so it is safe to log.
struct MessagesScanSummary: Equatable, Sendable {
    /// Every row of the `message` table.
    var messageRows = 0
    /// Messages that carry text or an attributed body, across the whole history.
    var eligibleMessages = 0
    /// Conversation documents in the index once this scan is committed.
    var conversationDocuments = 0
    /// Conversation documents rebuilt by this scan.
    var rebuiltDocuments = 0
    /// Messages written into the rebuilt documents.
    var rebuiltMessages = 0
    /// Of those, messages whose text came from the attributed body.
    var decodedAttributedBodies = 0
    /// Tapbacks and stickers attached to another message.
    var skippedReactions = 0
    /// Group events such as a rename or a participant change.
    var skippedSystemEvents = 0
    /// Rows with neither text nor an attributed body.
    var skippedEmpty = 0
    /// Rows whose only content is an attachment.
    var skippedAttachmentOnly = 0
    /// Rows whose attributed body could not be decoded.
    var skippedUndecodable = 0
    /// Message lines cut to the per-message size limit. The message is still indexed.
    var truncatedMessages = 0
    /// Conversation days waiting for a later sync because this scan reached its budget.
    var pendingConversationDays = 0
    var elapsedMilliseconds = 0
}

/// Reads the local Messages history (`chat.db`).
///
/// Messages are grouped into conversation documents, one per conversation per
/// day and split after a fixed number of messages, so a retrieved passage
/// carries the surrounding exchange rather than one line. Every sync
/// reconciles the whole history at the envelope level and rebuilds only the
/// conversation days whose messages changed.
struct MessagesConnector: FileBackedSourceConnector {
    struct Options: Sendable {
        /// Messages per conversation document before a new part starts.
        var messagesPerDocument = 20
        /// One very long message is cut to this many bytes of text and marked
        /// as truncated. No message is ever left out of its document, so a
        /// document holds at most `messagesPerDocument` times this much text;
        /// the chunker splits whatever is longer than a chunk.
        var maximumMessageTextBytes = 4 * 1024
        /// A scan that runs longer stops rebuilding and resumes at the next sync.
        var scanTimeBudget: Duration = .seconds(70)
        /// Bounds on what one scan hands to the index, and so on its memory:
        /// whichever is reached first ends the scan, and the next sync continues.
        var maximumRebuiltConversationDaysPerScan = 5_000
        var maximumRebuiltTextBytesPerScan = 64 * 1024 * 1024
        /// Zone that defines a "day" and the clock times shown. Nil uses the
        /// zone recorded by the first sync, so travelling does not regroup
        /// (and re-embed) the history. Each document names the zone it uses.
        var timeZone: TimeZone?

        init() {}
    }

    /// The fingerprints are one packed sync state, and a budgeted scan lists
    /// conversation days it has not rebuilt yet as present.
    var fingerprintsListEveryPresentDocument: Bool { false }
    /// Bump when the document format changes, to rebuild every document.
    static let stateFormatVersion = 2
    static let timeZoneAttribute = "timeZone"
    /// Set while documents written before this connector kept state (one per
    /// message, identified by the message GUID) are still being replaced.
    static let legacyBackfillAttribute = "legacyBackfill"
    private static let sourceName = "Messages history"
    private static let logger = Logger(subsystem: "com.macbrain.app", category: "connectors")

    let kind: SourceConnectorKind = .messages
    let databaseURL: URL
    let options: Options
    let sqliteOptions: LocalSQLiteAccess.Options

    init(
        databaseURL: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Messages/chat.db"),
        options: Options = Options(),
        sqliteOptions: LocalSQLiteAccess.Options = LocalSQLiteAccess.Options()
    ) {
        self.databaseURL = databaseURL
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
    static func logLine(for summary: MessagesScanSummary) -> String {
        [
            "Messages scan: rows \(summary.messageRows)", "eligible \(summary.eligibleMessages)",
            "skipped_reactions \(summary.skippedReactions)", "skipped_system_events \(summary.skippedSystemEvents)",
            "skipped_empty \(summary.skippedEmpty)", "skipped_attachment_only \(summary.skippedAttachmentOnly)",
            "skipped_undecodable \(summary.skippedUndecodable)", "documents \(summary.conversationDocuments)",
            "rebuilt_documents \(summary.rebuiltDocuments)", "rebuilt_messages \(summary.rebuiltMessages)",
            "decoded_attributed_body \(summary.decodedAttributedBodies)",
            "truncated_lines \(summary.truncatedMessages)",
            "pending_days \(summary.pendingConversationDays)", "elapsed_ms \(summary.elapsedMilliseconds)",
        ].joined(separator: ", ")
    }

    /// `scan` plus the counts it logs.
    func scanReportingSummary(
        record: ConnectorRecord
    ) throws -> (result: FileBackedSyncResult, summary: MessagesScanSummary) {
        guard FileManager.default.fileExists(atPath: databaseURL.path) else {
            throw ConnectorError.sourceUnavailable("Messages history is unavailable on this Mac.")
        }
        guard FileManager.default.isReadableFile(atPath: databaseURL.path) else {
            throw ConnectorError.permissionDenied(
                "NotchBrain needs Full Disk Access to read Messages. Enable it in System Settings, then retry this source."
            )
        }

        let previousState = LibrarySyncState(
            fileFingerprints: record.configuration.fileFingerprints,
            formatVersion: Self.stateFormatVersion
        )
        let timeZone = options.timeZone
            ?? previousState.attributes[Self.timeZoneAttribute].flatMap(TimeZone.init(identifier:))
            ?? .current
        let startedAt = ContinuousClock.now
        let reader = MessagesLibraryReader(
            connectorID: record.id,
            previousState: previousState,
            timeZone: timeZone,
            messagesPerDocument: max(1, options.messagesPerDocument),
            maximumMessageTextBytes: max(1, options.maximumMessageTextBytes),
            maximumRebuiltWindows: max(0, options.maximumRebuiltConversationDaysPerScan),
            maximumRebuiltTextBytes: options.maximumRebuiltTextBytesPerScan,
            // Documents exist that the stored state does not describe: an
            // index from before this connector kept state, or a lost state.
            keepsUntrackedDocuments: (previousState.count == 0 && record.documentCount > 0)
                || previousState.attributes[Self.legacyBackfillAttribute] == "1",
            deadline: startedAt.advanced(by: options.scanTimeBudget)
        )
        do {
            let outcome = try LocalSQLiteAccess.withDatabase(at: databaseURL, options: sqliteOptions) { connection in
                try reader.read(connection)
            }
            var summary = outcome.summary
            let elapsed = ContinuousClock.now - startedAt
            summary.elapsedMilliseconds = Int(elapsed.components.seconds) * 1_000
                + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
            return (
                FileBackedSyncResult(
                    changedDocuments: outcome.documents,
                    presentExternalIDs: outcome.presentExternalIDs,
                    fingerprints: outcome.state.fileFingerprints
                ),
                summary
            )
        } catch let failure as LocalLibraryReadFailure {
            throw Self.connectorError(for: failure)
        }
    }

    /// Messages writes to its database as messages arrive. A lock is
    /// short-lived and the next scheduled sync retries, so it is reported as
    /// a wait, not a fault.
    static func connectorError(for failure: LocalLibraryReadFailure) -> ConnectorError {
        if failure == .locked {
            return .sourceUnavailable(
                "The Messages database was busy. Your indexed messages are unchanged and NotchBrain will try again at the next sync."
            )
        }
        return failure.connectorError(source: sourceName)
    }
}

/// One pass over `chat.db`. Only reads; safe to run twice (see `LocalSQLiteAccess.withDatabase`).
private struct MessagesLibraryReader {
    struct Outcome {
        var documents: [ConnectorDocument]
        var presentExternalIDs: [String]
        var state: LibrarySyncState
        var summary: MessagesScanSummary
    }

    /// A conversation as the user sees it: every `chat` row that shares an
    /// identifier (the iMessage and SMS threads with one person, for example).
    private struct Conversation {
        let identifier: String
        var displayName = ""
        var participants: [String] = []

        var title: String {
            if !displayName.isEmpty { return displayName }
            if participants.count == 1 { return participants[0] }
            if participants.isEmpty { return identifier.isEmpty ? "Unknown conversation" : identifier }
            let listed = participants.prefix(4).joined(separator: ", ")
            return participants.count > 4 ? "\(listed) and \(participants.count - 4) more" : listed
        }

        var participantList: String {
            let listed = (["Me"] + participants.prefix(12)).joined(separator: ", ")
            return participants.count > 12 ? "\(listed) and \(participants.count - 12) more" : listed
        }
    }

    private struct LightMessage {
        let rowID: Int64
        /// Seconds since 2001-01-01 UTC.
        let seconds: Int64
        /// The raw `date` value, which keeps sub-second ordering.
        let rawDate: Int64
    }

    private struct WindowKey: Hashable {
        let conversation: Int
        let dayNumber: Int
    }

    private struct Window {
        let key: WindowKey
        var messages: [LightMessage] = []
        var editStamp: Int64 = 0
    }

    private struct HeavyMessage {
        let text: String?
        let attributedBody: Data?
        let isFromMe: Bool
        let handle: String
        let hasAttachments: Bool
    }

    let connectorID: UUID
    let previousState: LibrarySyncState
    let timeZone: TimeZone
    let messagesPerDocument: Int
    let maximumMessageTextBytes: Int
    let maximumRebuiltWindows: Int
    let maximumRebuiltTextBytes: Int
    let keepsUntrackedDocuments: Bool
    let deadline: ContinuousClock.Instant

    private static let appleEpochOffset: Int64 = 978_307_200

    func read(_ connection: LocalSQLiteConnection) throws -> Outcome {
        let messageColumns = try columns(of: "message", connection)
        guard messageColumns.contains("date") || messageColumns.contains("text") else {
            // Not a Messages database this version understands.
            throw LocalLibraryReadFailure.unreadable
        }
        let chatColumns = try columns(of: "chat", connection)
        let handleColumns = try columns(of: "handle", connection)
        let hasChatJoin = try columns(of: "chat_message_join", connection).isSuperset(of: ["chat_id", "message_id"])
        let hasChatHandleJoin = try columns(of: "chat_handle_join", connection).isSuperset(of: ["chat_id", "handle_id"])
        let hasHandles = handleColumns.contains("id")
        let hasAttributedBody = messageColumns.contains("attributedbody")

        // Conversations.
        var conversations: [Conversation] = []
        var conversationIndexByIdentifier: [String: Int] = [:]
        var conversationIndexByChat: [Int64: Int] = [:]
        func conversationIndex(for identifier: String) -> Int {
            if let index = conversationIndexByIdentifier[identifier] { return index }
            conversations.append(Conversation(identifier: identifier))
            conversationIndexByIdentifier[identifier] = conversations.count - 1
            return conversations.count - 1
        }

        if !chatColumns.isEmpty {
            let identifierExpression = chatColumns.contains("chat_identifier") ? "COALESCE(chat_identifier, '')" : "''"
            let guidExpression = chatColumns.contains("guid") ? "COALESCE(guid, '')" : "''"
            let nameExpression = chatColumns.contains("display_name") ? "COALESCE(display_name, '')" : "''"
            try connection.forEachRow(
                "SELECT ROWID, \(identifierExpression), \(guidExpression), \(nameExpression) FROM chat ORDER BY ROWID"
            ) { row in
                guard let chatID = Int64(row.text(0)) else { return }
                let identifier = Self.firstNonEmpty(row.text(1), row.text(2)) ?? "chat-\(chatID)"
                let index = conversationIndex(for: identifier)
                conversationIndexByChat[chatID] = index
                let name = row.text(3).trimmingCharacters(in: .whitespacesAndNewlines)
                if conversations[index].displayName.isEmpty { conversations[index].displayName = name }
            }
            if hasChatHandleJoin, hasHandles {
                try connection.forEachRow(
                    "SELECT chj.chat_id, COALESCE(h.id, '') FROM chat_handle_join chj JOIN handle h ON h.ROWID = chj.handle_id ORDER BY chj.chat_id, h.id"
                ) { row in
                    guard let chatID = Int64(row.text(0)), let index = conversationIndexByChat[chatID] else { return }
                    let handle = row.text(1).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !handle.isEmpty, !conversations[index].participants.contains(handle) {
                        conversations[index].participants.append(handle)
                    }
                }
            }
        }
        var handlesByID: [Int64: String] = [:]
        if hasHandles {
            try connection.forEachRow("SELECT ROWID, COALESCE(id, '') FROM handle") { row in
                if let handleID = Int64(row.text(0)) { handlesByID[handleID] = row.text(1) }
            }
        }

        // Light pass: every message without its content, to learn which
        // conversation days exist and which of them changed.
        var summary = MessagesScanSummary()
        var windows: [WindowKey: Window] = [:]
        let hasText = messageColumns.contains("text")
        let textPresent = hasText ? "(m.text IS NOT NULL AND m.text != '')" : "0"
        let bodyPresent = hasAttributedBody ? "(m.attributedBody IS NOT NULL)" : "0"
        let reaction = messageColumns.contains("associated_message_type")
            ? "COALESCE(m.associated_message_type, 0) >= 1000" : "0"
        let systemEvent = messageColumns.contains("item_type") ? "COALESCE(m.item_type, 0) != 0" : "0"
        let editStamp = [
            messageColumns.contains("date_edited") ? "COALESCE(m.date_edited, 0)" : nil,
            messageColumns.contains("date_retracted") ? "COALESCE(m.date_retracted, 0)" : nil,
        ].compactMap { $0 }
        let editExpression = editStamp.isEmpty ? "0" : editStamp.count == 1 ? editStamp[0] : "MAX(\(editStamp.joined(separator: ", ")))"
        let dateExpression = messageColumns.contains("date") ? "COALESCE(m.date, 0)" : "0"
        let handleExpression = messageColumns.contains("handle_id") ? "COALESCE(m.handle_id, 0)" : "0"
        let chatExpression = hasChatJoin ? "cmj.chat_id" : "NULL"
        let chatJoin = hasChatJoin ? "LEFT JOIN chat_message_join cmj ON cmj.message_id = m.ROWID" : ""
        let lightQuery = """
            SELECT m.ROWID, \(dateExpression), \(chatExpression),
                   CASE WHEN \(reaction) THEN 1 WHEN \(systemEvent) THEN 2
                        WHEN NOT (\(textPresent) OR \(bodyPresent)) THEN 3 ELSE 0 END,
                   \(editExpression), \(handleExpression)
            FROM message m \(chatJoin)
            ORDER BY m.ROWID\(hasChatJoin ? ", cmj.chat_id" : "")
            """
        var previousRowID: Int64 = .min
        try connection.forEachRow(lightQuery) { row in
            guard let rowID = Int64(row.text(0)), rowID != previousRowID else {
                // A message joined to several chats belongs to the first one.
                return
            }
            previousRowID = rowID
            summary.messageRows += 1
            switch row.text(3) {
            case "1":
                summary.skippedReactions += 1
                return
            case "2":
                summary.skippedSystemEvents += 1
                return
            case "3":
                summary.skippedEmpty += 1
                return
            default:
                break
            }
            let rawDate = Int64(row.text(1)) ?? 0
            let seconds = Self.secondsSinceAppleEpoch(rawDate)
            let conversation: Int
            if let chatID = Int64(row.text(2)), let index = conversationIndexByChat[chatID] {
                conversation = index
            } else {
                // No chat row: group by the other party's handle.
                let handle = Int64(row.text(5)).flatMap { handlesByID[$0] } ?? ""
                conversation = conversationIndex(for: handle.isEmpty ? "unknown" : "handle:\(handle)")
                if !handle.isEmpty, conversations[conversation].participants.isEmpty {
                    conversations[conversation].participants = [handle]
                }
            }
            let date = Date(timeIntervalSince1970: TimeInterval(seconds + Self.appleEpochOffset))
            let localSeconds = Int(seconds + Self.appleEpochOffset) + timeZone.secondsFromGMT(for: date)
            let dayNumber = localSeconds >= 0 ? localSeconds / 86_400 : (localSeconds - 86_399) / 86_400
            let key = WindowKey(conversation: conversation, dayNumber: dayNumber)
            windows[key, default: Window(key: key)].messages.append(
                LightMessage(rowID: rowID, seconds: seconds, rawDate: rawDate)
            )
            let stamp = Int64(row.text(4)) ?? 0
            if stamp > windows[key]?.editStamp ?? 0 { windows[key]?.editStamp = stamp }
            summary.eligibleMessages += 1
        }

        // Compare each conversation day with what the previous sync indexed.
        var state = LibrarySyncState(formatVersion: MessagesConnector.stateFormatVersion)
        state.attributes[MessagesConnector.timeZoneAttribute] = timeZone.identifier
        var presentExternalIDs: [String] = []
        var indexedDocuments = 0
        var changed: [(window: Window, baseID: String, fingerprint: UInt64)] = []
        for var window in windows.values {
            window.messages.sort { ($0.seconds, $0.rawDate, $0.rowID) < ($1.seconds, $1.rawDate, $1.rowID) }
            let conversation = conversations[window.key.conversation]
            let baseID = Self.baseExternalID(conversation: conversation, dayNumber: window.key.dayNumber)
            let fingerprint = fingerprint(of: window, conversation: conversation)
            if let stored = previousState.entry(forKey: baseID), stored.matches(fingerprint: fingerprint) {
                state.setEntry(stored, forKey: baseID)
                let parts = partExternalIDs(baseID: baseID, messageCount: window.messages.count)
                indexedDocuments += parts.count
                presentExternalIDs.append(contentsOf: parts)
            } else {
                changed.append((window, baseID, fingerprint))
            }
        }
        // Newest first, so recent conversations are indexed before old history.
        changed.sort {
            ($0.window.key.dayNumber, $0.baseID) > ($1.window.key.dayNumber, $1.baseID)
        }

        // Heavy pass: read and decode the content of the changed days only.
        var documents: [ConnectorDocument] = []
        var rebuiltWindows = 0
        var rebuiltTextBytes = 0
        var cursor = 0
        let plannedWindows = min(changed.count, maximumRebuiltWindows)
        while cursor < changed.count, rebuiltWindows < maximumRebuiltWindows {
            try Task.checkCancellation()
            // One beat per batch of conversation days (at most 500 messages).
            SyncHeartbeat.beat(SyncProgress(
                activity: "Reading conversations",
                completed: rebuiltWindows,
                total: plannedWindows
            ))
            if rebuiltWindows > 0, ContinuousClock.now >= deadline || rebuiltTextBytes >= maximumRebuiltTextBytes {
                break
            }

            // Fetch several small days with one query.
            var batchEnd = cursor
            var batchRows = 0
            while batchEnd < changed.count, rebuiltWindows + (batchEnd - cursor) < maximumRebuiltWindows,
                  batchEnd == cursor || batchRows + changed[batchEnd].window.messages.count <= 500
            {
                batchRows += changed[batchEnd].window.messages.count
                batchEnd += 1
            }
            let batch = changed[cursor..<batchEnd]
            let content = try heavyMessages(
                connection,
                rowIDs: batch.flatMap { $0.window.messages.map(\.rowID) },
                messageColumns: messageColumns,
                hasHandles: hasHandles
            )
            for entry in batch {
                let built = buildDocuments(
                    window: entry.window,
                    baseID: entry.baseID,
                    conversation: conversations[entry.window.key.conversation],
                    content: content,
                    summary: &summary
                )
                for document in built { rebuiltTextBytes += document.text.utf8.count }
                indexedDocuments += built.count
                documents.append(contentsOf: built)
                presentExternalIDs.append(contentsOf: built.map(\.externalID))
                state.setEntry(LibrarySyncState.Entry(fingerprint: entry.fingerprint), forKey: entry.baseID)
            }
            rebuiltWindows += batch.count
            cursor = batchEnd
        }

        // Days this scan did not reach keep whatever documents they have, so
        // the index never shrinks while it is being rebuilt. Their identifiers
        // are always listed as present; one with no document is ignored by the commit.
        var untrackedRowIDs: [Int64] = []
        for entry in changed[cursor...] {
            summary.pendingConversationDays += 1
            let parts = partExternalIDs(baseID: entry.baseID, messageCount: entry.window.messages.count)
            presentExternalIDs.append(contentsOf: parts)
            if let stored = previousState.entry(forKey: entry.baseID) {
                state.setEntry(stored, forKey: entry.baseID)
                indexedDocuments += parts.count
            } else if keepsUntrackedDocuments {
                untrackedRowIDs.append(contentsOf: entry.window.messages.map(\.rowID))
            }
        }
        // The index written before this connector kept state has one document
        // per message, identified by the message GUID. Those of the days not
        // rebuilt yet are listed as present too, until their day is reached.
        if !untrackedRowIDs.isEmpty {
            presentExternalIDs.append(
                contentsOf: try legacyExternalIDs(connection, rowIDs: untrackedRowIDs, messageColumns: messageColumns)
            )
            state.attributes[MessagesConnector.legacyBackfillAttribute] = "1"
        }

        summary.rebuiltDocuments = documents.count
        summary.conversationDocuments = indexedDocuments
        return Outcome(documents: documents, presentExternalIDs: presentExternalIDs, state: state, summary: summary)
    }

    // MARK: Conversation days

    private static func baseExternalID(conversation: Conversation, dayNumber: Int) -> String {
        "messages:\(conversation.identifier):\(ZonedDateParts.isoDate(forDayNumber: dayNumber))"
    }

    private func partExternalIDs(baseID: String, messageCount: Int) -> [String] {
        let parts = (messageCount + messagesPerDocument - 1) / messagesPerDocument
        return (0..<parts).map { "\(baseID):\($0)" }
    }

    /// Changes when a message is added to, removed from or edited in the day,
    /// or when the conversation is renamed.
    private func fingerprint(of window: Window, conversation: Conversation) -> UInt64 {
        var hasher = StableHasher()
        hasher.combine(Int64(window.messages.count))
        hasher.combine(Int64(messagesPerDocument))
        hasher.combine(window.editStamp)
        for message in window.messages {
            hasher.combine(message.rowID)
            hasher.combine(message.rawDate)
        }
        hasher.combine(conversation.title)
        hasher.combine(conversation.participantList)
        return hasher.value
    }

    /// Identifiers of the one-document-per-message index: the GUID, or the ROWID when there is none.
    private func legacyExternalIDs(
        _ connection: LocalSQLiteConnection,
        rowIDs: [Int64],
        messageColumns: Set<String>
    ) throws -> [String] {
        guard messageColumns.contains("guid") else { return rowIDs.map(String.init) }
        var result: [String] = []
        result.reserveCapacity(rowIDs.count)
        var start = 0
        while start < rowIDs.count {
            let chunk = rowIDs[start..<min(start + 500, rowIDs.count)]
            start += 500
            try connection.forEachRow(
                "SELECT m.ROWID, COALESCE(m.guid, '') FROM message m WHERE m.ROWID IN (\(chunk.map(String.init).joined(separator: ",")))"
            ) { row in
                let guid = row.text(1)
                result.append(guid.isEmpty ? row.text(0) : guid)
            }
        }
        return result
    }

    private func heavyMessages(
        _ connection: LocalSQLiteConnection,
        rowIDs: [Int64],
        messageColumns: Set<String>,
        hasHandles: Bool
    ) throws -> [Int64: HeavyMessage] {
        let textExpression = messageColumns.contains("text") ? "m.text" : "NULL"
        let bodyExpression = messageColumns.contains("attributedbody") ? "m.attributedBody" : "NULL"
        let fromMeExpression = messageColumns.contains("is_from_me") ? "COALESCE(m.is_from_me, 0)" : "0"
        let attachmentExpression = messageColumns.contains("cache_has_attachments")
            ? "COALESCE(m.cache_has_attachments, 0)" : "0"
        let joinsHandle = hasHandles && messageColumns.contains("handle_id")
        var result: [Int64: HeavyMessage] = [:]
        result.reserveCapacity(rowIDs.count)
        var start = 0
        while start < rowIDs.count {
            let chunk = rowIDs[start..<min(start + 500, rowIDs.count)]
            start += 500
            let query = """
                SELECT m.ROWID, \(textExpression), \(bodyExpression), \(fromMeExpression),
                       \(joinsHandle ? "COALESCE(h.id, '')" : "''"), \(attachmentExpression)
                FROM message m \(joinsHandle ? "LEFT JOIN handle h ON h.ROWID = m.handle_id" : "")
                WHERE m.ROWID IN (\(chunk.map(String.init).joined(separator: ",")))
                """
            try connection.forEachRow(query) { row in
                guard let rowID = Int64(row.text(0)) else { return }
                let text = row.isNull(1) ? nil : row.text(1)
                result[rowID] = HeavyMessage(
                    text: text,
                    // The attributed body is only needed when `text` is empty.
                    attributedBody: text?.isEmpty == false ? nil : row.data(2),
                    isFromMe: row.text(3) != "0",
                    handle: row.text(4).trimmingCharacters(in: .whitespacesAndNewlines),
                    hasAttachments: row.text(5) != "0"
                )
            }
        }
        return result
    }

    private func buildDocuments(
        window: Window,
        baseID: String,
        conversation: Conversation,
        content: [Int64: HeavyMessage],
        summary: inout MessagesScanSummary
    ) -> [ConnectorDocument] {
        let title = conversation.title
        let isoDay = ZonedDateParts.isoDate(forDayNumber: window.key.dayNumber)
        let longDay = ZonedDateParts.longDate(forDayNumber: window.key.dayNumber)
        let titleDay = longDay.split(separator: ",", maxSplits: 1).last.map { $0.trimmingCharacters(in: .whitespaces) } ?? isoDay

        var documents: [ConnectorDocument] = []
        var partIndex = 0
        var offset = 0
        while offset < window.messages.count {
            let slice = window.messages[offset..<min(offset + messagesPerDocument, window.messages.count)]
            offset += messagesPerDocument
            defer { partIndex += 1 }

            var lines: [String] = []
            var senders: [String] = []
            var firstDate: Date?
            var lastDate: Date?
            for light in slice {
                guard let message = content[light.rowID] else { continue }
                guard var text = messageText(message, summary: &summary) else { continue }
                // A very long message is shortened, visibly; it is never dropped.
                let limited = MailMessageParser.truncate(text, maximumUTF8Bytes: maximumMessageTextBytes)
                if limited.wasTruncated {
                    text = limited.text + " …[truncated]"
                    summary.truncatedMessages += 1
                }
                let date = Date(timeIntervalSince1970: TimeInterval(light.seconds + Self.appleEpochOffset))
                let sender: String
                if message.isFromMe {
                    sender = "Me"
                } else if !message.handle.isEmpty {
                    sender = message.handle
                } else if conversation.participants.count == 1 {
                    sender = conversation.participants[0]
                } else {
                    sender = "Unknown sender"
                }
                if !senders.contains(sender) { senders.append(sender) }
                lines.append("[\(ZonedDateParts(date: date, timeZone: timeZone).clockTime)] \(sender): \(text)")
                firstDate = firstDate ?? date
                lastDate = date
            }
            guard !lines.isEmpty, let firstDate, let lastDate else { continue }
            let messageCount = lines.count
            summary.rebuiltMessages += messageCount

            let header = [
                "Conversation: \(title)",
                "Participants: \(conversation.participantList)",
                // The day and the clock times are in this zone, wherever the Mac is now.
                "Date: \(longDay) (\(isoDay)), times in \(timeZone.identifier)",
                "",
            ]
            var metadata: [String: String] = [
                "chat": conversation.identifier,
                "chatName": title,
                "participants": conversation.participantList,
                "senderOrHandle": senders.filter { $0 != "Me" }.joined(separator: ", "),
                "senders": senders.joined(separator: ", "),
                "date": ConnectorMetadataDate.instantString(firstDate),
                "endDate": ConnectorMetadataDate.instantString(lastDate),
                // The conversation day in the zone that defines it; `date` is the instant.
                "day": isoDay,
                "timeZone": timeZone.identifier,
                "messageCount": String(messageCount),
            ]
            if metadata["senderOrHandle"]?.isEmpty == true {
                // Only the user wrote in this part; name the other side of the conversation.
                metadata["senderOrHandle"] = conversation.participants.prefix(4).joined(separator: ", ")
            }
            documents.append(
                ConnectorDocument(
                    connectorID: connectorID,
                    externalID: "\(baseID):\(partIndex)",
                    title: "Messages with \(title) on \(titleDay)" + (partIndex > 0 ? " (part \(partIndex + 1))" : ""),
                    text: (header + lines).joined(separator: "\n"),
                    sourceLabel: "Messages: \(title)",
                    createdAt: firstDate,
                    modifiedAt: lastDate,
                    metadata: metadata
                )
            )
        }
        return documents
    }

    /// The message's text, or nil (and a count in the summary) when there is none to index.
    private func messageText(_ message: HeavyMessage, summary: inout MessagesScanSummary) -> String? {
        var raw = message.text ?? ""
        var failedToDecode = false
        var decodedFromBody = false
        if raw.isEmpty, let body = message.attributedBody {
            if let decoded = MessagesAttributedBodyDecoder.plainText(from: body) {
                raw = decoded
                decodedFromBody = true
            } else {
                failedToDecode = true
            }
        }
        // U+FFFC stands in for an attachment; U+FFFD is a decoding artefact.
        let cleaned = String(raw.unicodeScalars.filter { $0.value != 0xFFFC && $0.value != 0xFFFD })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.isEmpty else {
            if decodedFromBody { summary.decodedAttributedBodies += 1 }
            return cleaned
        }
        if failedToDecode {
            summary.skippedUndecodable += 1
        } else if message.hasAttachments || !raw.isEmpty {
            summary.skippedAttachmentOnly += 1
        } else {
            summary.skippedEmpty += 1
        }
        return nil
    }

    // MARK: Helpers

    /// `message.date` counts nanoseconds from 2001-01-01 on current macOS and
    /// seconds on old versions.
    private static func secondsSinceAppleEpoch(_ rawDate: Int64) -> Int64 {
        // `magnitude`, because `abs` traps on a corrupt `Int64.min`.
        rawDate.magnitude > 1_000_000_000_000 ? rawDate / 1_000_000_000 : rawDate
    }

    private static func firstNonEmpty(_ values: String...) -> String? {
        values.lazy.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
    }

    /// Lowercased column names; empty when the table does not exist.
    private func columns(of table: String, _ connection: LocalSQLiteConnection) throws -> Set<String> {
        var names = Set<String>()
        try connection.forEachRow("PRAGMA table_info(\(table))") { row in
            names.insert(row.text(1).lowercased())
        }
        return names
    }
}

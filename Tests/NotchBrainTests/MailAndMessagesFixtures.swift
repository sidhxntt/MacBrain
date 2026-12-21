import Foundation
@testable import NotchBrain

private func sqlText(_ value: String?) -> String {
    guard let value else { return "NULL" }
    return "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
}

private func sqlInteger(_ value: Int64?) -> String {
    value.map(String.init) ?? "NULL"
}

/// A synthetic Apple Mail store: an Envelope Index shaped like the Mail V10
/// schema, plus `.emlx` files laid out the way Mail lays them out.
final class MailStoreFixture {
    enum Schema {
        /// Tables, columns and foreign keys of the current Mail store.
        case current
        /// Only `messages`, `subjects` and `addresses`, with no declared foreign keys.
        case minimal
        /// `messages.sender` references `senders`, resolved through `sender_addresses`.
        case senderGroups
    }

    struct Person {
        let address: String
        let name: String

        init(_ address: String, _ name: String = "") {
            self.address = address
            self.name = name
        }
    }

    static let account = "11111111-2222-3333-4444-555555555555"
    static let store = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"

    /// `<directory>/Mail/V10`
    let rootURL: URL
    let databaseURL: URL
    let schema: Schema
    private let database: FixtureSQLiteDatabase

    init(directory: URL, schema: Schema = .current) throws {
        self.schema = schema
        rootURL = directory.appendingPathComponent("Mail/V10", isDirectory: true)
        let dataDirectory = rootURL.appendingPathComponent("MailData", isDirectory: true)
        try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        databaseURL = dataDirectory.appendingPathComponent("Envelope Index")
        database = try FixtureSQLiteDatabase(url: databaseURL)

        try database.execute("""
            CREATE TABLE subjects (ROWID INTEGER PRIMARY KEY, subject TEXT COLLATE RTRIM NOT NULL, UNIQUE(subject));
            CREATE TABLE addresses (ROWID INTEGER PRIMARY KEY, address TEXT COLLATE NOCASE NOT NULL, comment TEXT NOT NULL, UNIQUE(address, comment));
            """)
        switch schema {
        case .current:
            try database.execute("""
                CREATE TABLE senders (ROWID INTEGER PRIMARY KEY, contact_identifier TEXT UNIQUE, bucket INTEGER NOT NULL DEFAULT 0, user_initiated INTEGER NOT NULL DEFAULT 1);
                CREATE TABLE sender_addresses (address INTEGER PRIMARY KEY REFERENCES addresses(ROWID) ON DELETE CASCADE, sender INTEGER NOT NULL REFERENCES senders(ROWID) ON DELETE CASCADE);
                CREATE TABLE summaries (ROWID INTEGER PRIMARY KEY, summary TEXT NOT NULL);
                CREATE TABLE mailboxes (ROWID INTEGER PRIMARY KEY, url TEXT COLLATE BINARY NOT NULL, total_count INTEGER NOT NULL DEFAULT 0, unread_count INTEGER NOT NULL DEFAULT 0, deleted_count INTEGER NOT NULL DEFAULT 0, UNIQUE(url));
                CREATE TABLE message_global_data (ROWID INTEGER PRIMARY KEY, message_id INTEGER, follow_up_start_date INTEGER, download_state INTEGER NOT NULL DEFAULT 0, message_id_header TEXT COLLATE BINARY);
                CREATE TABLE messages (ROWID INTEGER PRIMARY KEY AUTOINCREMENT, message_id INTEGER NOT NULL DEFAULT 0, global_message_id INTEGER NOT NULL, remote_id INTEGER, document_id TEXT COLLATE BINARY, sender INTEGER, subject_prefix TEXT COLLATE BINARY, subject INTEGER NOT NULL, summary INTEGER, date_sent INTEGER, date_received INTEGER, mailbox INTEGER NOT NULL, remote_mailbox INTEGER, flags INTEGER NOT NULL DEFAULT 0, read INTEGER NOT NULL DEFAULT 0, flagged INTEGER NOT NULL DEFAULT 0, deleted INTEGER NOT NULL DEFAULT 0, size INTEGER NOT NULL DEFAULT 0, conversation_id INTEGER NOT NULL DEFAULT 0, FOREIGN KEY(global_message_id) REFERENCES message_global_data(ROWID) ON DELETE CASCADE, FOREIGN KEY(sender) REFERENCES addresses(ROWID) ON DELETE RESTRICT, FOREIGN KEY(subject) REFERENCES subjects(ROWID) ON DELETE RESTRICT, FOREIGN KEY(summary) REFERENCES summaries(ROWID) ON DELETE RESTRICT, FOREIGN KEY(mailbox) REFERENCES mailboxes(ROWID) ON DELETE CASCADE);
                CREATE TABLE recipients (ROWID INTEGER PRIMARY KEY, message INTEGER NOT NULL REFERENCES messages(ROWID) ON DELETE CASCADE, address INTEGER NOT NULL REFERENCES addresses(ROWID) ON DELETE CASCADE, type INTEGER, position INTEGER);
                """)
        case .minimal:
            try database.execute("""
                CREATE TABLE messages (ROWID INTEGER PRIMARY KEY AUTOINCREMENT, sender INTEGER, subject INTEGER NOT NULL, date_received INTEGER);
                """)
        case .senderGroups:
            try database.execute("""
                CREATE TABLE senders (ROWID INTEGER PRIMARY KEY, contact_identifier TEXT UNIQUE);
                CREATE TABLE sender_addresses (address INTEGER PRIMARY KEY REFERENCES addresses(ROWID), sender INTEGER NOT NULL REFERENCES senders(ROWID));
                CREATE TABLE mailboxes (ROWID INTEGER PRIMARY KEY, url TEXT NOT NULL, UNIQUE(url));
                CREATE TABLE messages (ROWID INTEGER PRIMARY KEY AUTOINCREMENT, sender INTEGER REFERENCES senders(ROWID), subject INTEGER NOT NULL REFERENCES subjects(ROWID), date_received INTEGER, mailbox INTEGER NOT NULL REFERENCES mailboxes(ROWID), deleted INTEGER NOT NULL DEFAULT 0);
                """)
        }
    }

    static func mailboxURL(_ path: String, account: String = MailStoreFixture.account) -> String {
        let encoded = path.split(separator: "/").map {
            String($0).addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? String($0)
        }
        return "imap://\(account)/" + encoded.joined(separator: "/")
    }

    func addMailbox(id: Int64, path: String) throws {
        try database.execute("INSERT INTO mailboxes (ROWID, url) VALUES (\(id), \(sqlText(Self.mailboxURL(path))));")
    }

    private func addressID(_ person: Person) throws -> String {
        try database.execute(
            "INSERT OR IGNORE INTO addresses (address, comment) VALUES (\(sqlText(person.address)), \(sqlText(person.name)));"
        )
        return "(SELECT ROWID FROM addresses WHERE address = \(sqlText(person.address)) AND comment = \(sqlText(person.name)))"
    }

    func addMessage(
        rowID: Int64,
        mailbox: Int64 = 1,
        subject: String,
        subjectPrefix: String = "",
        sender: Person? = nil,
        to: [Person] = [],
        cc: [Person] = [],
        summary: String? = nil,
        received: Int64? = 1_700_000_000,
        sent: Int64? = nil,
        messageIDHeader: String? = nil,
        deleted: Bool = false
    ) throws {
        try database.execute("INSERT OR IGNORE INTO subjects (subject) VALUES (\(sqlText(subject)));")
        let subjectID = "(SELECT ROWID FROM subjects WHERE subject = \(sqlText(subject)))"
        let senderAddressID = try sender.map(addressID)

        switch schema {
        case .current:
            var summaryID = "NULL"
            if let summary {
                try database.execute("INSERT INTO summaries (ROWID, summary) VALUES (\(rowID), \(sqlText(summary)));")
                summaryID = String(rowID)
            }
            // Global rows are deliberately offset from message rows, so a join on the wrong column shows.
            let globalID = rowID + 5_000
            try database.execute("""
                INSERT INTO message_global_data (ROWID, message_id, message_id_header) VALUES (\(globalID), \(rowID * 31), \(sqlText(messageIDHeader)));
                INSERT INTO messages (ROWID, message_id, global_message_id, sender, subject_prefix, subject, summary, date_sent, date_received, mailbox, deleted)
                VALUES (\(rowID), \(rowID * 31), \(globalID), \(senderAddressID ?? "NULL"), \(sqlText(subjectPrefix)), \(subjectID), \(summaryID), \(sqlInteger(sent ?? received)), \(sqlInteger(received)), \(mailbox), \(deleted ? 1 : 0));
                """)
            for (type, people) in [(0, to), (1, cc)] {
                for (position, person) in people.enumerated() {
                    let id = try addressID(person)
                    try database.execute(
                        "INSERT INTO recipients (message, address, type, position) VALUES (\(rowID), \(id), \(type), \(position));"
                    )
                }
            }
        case .minimal:
            try database.execute("""
                INSERT INTO messages (ROWID, sender, subject, date_received)
                VALUES (\(rowID), \(senderAddressID ?? "NULL"), \(subjectID), \(sqlInteger(received)));
                """)
        case .senderGroups:
            // Sender group IDs are offset from address IDs, so a direct join to `addresses` would pick the wrong row.
            var senderID = "NULL"
            if let senderAddressID {
                try database.execute("""
                    INSERT OR IGNORE INTO senders (ROWID, contact_identifier) VALUES (\(rowID + 700), \(sqlText("contact-\(rowID)")));
                    INSERT OR IGNORE INTO sender_addresses (address, sender) VALUES (\(senderAddressID), \(rowID + 700));
                    """)
                senderID = String(rowID + 700)
            }
            try database.execute("""
                INSERT INTO messages (ROWID, sender, subject, date_received, mailbox, deleted)
                VALUES (\(rowID), \(senderID), \(subjectID), \(sqlInteger(received)), \(mailbox), \(deleted ? 1 : 0));
                """)
        }
    }

    func execute(_ sql: String) throws {
        try database.execute(sql)
    }

    func mailboxFolder(path: String) -> URL {
        var url = rootURL.appendingPathComponent(Self.account, isDirectory: true)
        for component in path.split(separator: "/") {
            url.appendPathComponent(String(component) + ".mbox", isDirectory: true)
        }
        return url
    }

    /// Writes `<ROWID>.emlx` (or `.partial.emlx`) where Mail would store it.
    @discardableResult
    func writeMessageFile(
        rowID: Int64,
        mailboxPath: String = "INBOX",
        message: Data,
        partial: Bool = false
    ) throws -> URL {
        var folder = mailboxFolder(path: mailboxPath)
            .appendingPathComponent(Self.store, isDirectory: true)
            .appendingPathComponent("Data", isDirectory: true)
        for digit in String(rowID / 1_000).reversed() where rowID >= 1_000 {
            folder.appendPathComponent(String(digit), isDirectory: true)
        }
        folder.appendPathComponent("Messages", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("\(rowID).\(partial ? "partial.emlx" : "emlx")")
        try Self.emlx(wrapping: message).write(to: url)
        return url
    }

    /// The `.emlx` container: byte count, message, then Mail's flags property list.
    static func emlx(wrapping message: Data) -> Data {
        var data = Data("\(message.count)\n".utf8)
        data.append(message)
        data.append(Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <plist version="1.0"><dict><key>flags</key><integer>8590195713</integer></dict></plist>

            """.utf8))
        return data
    }

    /// A plain single-part message with CRLF line endings.
    static func plainMessage(subject: String = "Fixture", body: String) -> Data {
        Data("""
            From: Fixture Sender <sender@fixture.example>\r
            To: reader@fixture.example\r
            Subject: \(subject)\r
            MIME-Version: 1.0\r
            Content-Type: text/plain; charset=utf-8\r
            Content-Transfer-Encoding: 8bit\r
            \r
            \(body.replacingOccurrences(of: "\n", with: "\r\n"))\r

            """.utf8)
    }
}

/// A synthetic Messages `chat.db` with the tables and columns the connector reads.
final class MessagesLibraryFixture {
    let databaseURL: URL
    private let database: FixtureSQLiteDatabase
    private var nextMessageID: Int64 = 1

    /// Seconds from 1970-01-01 to 2001-01-01, the Messages epoch.
    static let appleEpochOffset: Int64 = 978_307_200

    init(directory: URL) throws {
        databaseURL = directory.appendingPathComponent("chat.db")
        database = try FixtureSQLiteDatabase(url: databaseURL)
        try database.execute("""
            CREATE TABLE handle (ROWID INTEGER PRIMARY KEY AUTOINCREMENT UNIQUE, id TEXT NOT NULL, country TEXT, service TEXT NOT NULL, uncanonicalized_id TEXT, person_centric_id TEXT, UNIQUE (id, service));
            CREATE TABLE chat (ROWID INTEGER PRIMARY KEY AUTOINCREMENT, guid TEXT UNIQUE NOT NULL, style INTEGER, state INTEGER, account_id TEXT, chat_identifier TEXT, service_name TEXT, room_name TEXT, display_name TEXT);
            CREATE TABLE message (ROWID INTEGER PRIMARY KEY AUTOINCREMENT, guid TEXT UNIQUE NOT NULL, text TEXT, handle_id INTEGER DEFAULT 0, service TEXT, date INTEGER, is_from_me INTEGER DEFAULT 0, item_type INTEGER DEFAULT 0, associated_message_guid TEXT, associated_message_type INTEGER DEFAULT 0, attributedBody BLOB, cache_has_attachments INTEGER DEFAULT 0, date_edited INTEGER DEFAULT 0, date_retracted INTEGER DEFAULT 0);
            CREATE TABLE chat_message_join (chat_id INTEGER REFERENCES chat (ROWID) ON DELETE CASCADE, message_id INTEGER REFERENCES message (ROWID) ON DELETE CASCADE, message_date INTEGER DEFAULT 0, PRIMARY KEY (chat_id, message_id));
            CREATE TABLE chat_handle_join (chat_id INTEGER REFERENCES chat (ROWID) ON DELETE CASCADE, handle_id INTEGER REFERENCES handle (ROWID) ON DELETE CASCADE, UNIQUE(chat_id, handle_id));
            """)
    }

    func addHandle(id: Int64, _ identifier: String, service: String = "iMessage") throws {
        try database.execute(
            "INSERT INTO handle (ROWID, id, service) VALUES (\(id), \(sqlText(identifier)), \(sqlText(service)));"
        )
    }

    func addChat(
        id: Int64,
        identifier: String,
        service: String = "iMessage",
        displayName: String = "",
        handles: [Int64]
    ) throws {
        let separator = handles.count > 1 ? "+" : "-"
        try database.execute("""
            INSERT INTO chat (ROWID, guid, chat_identifier, service_name, display_name)
            VALUES (\(id), \(sqlText("\(service);\(separator);\(identifier)")), \(sqlText(identifier)), \(sqlText(service)), \(sqlText(displayName)));
            """)
        for handle in handles {
            try database.execute("INSERT INTO chat_handle_join (chat_id, handle_id) VALUES (\(id), \(handle));")
        }
    }

    /// Adds a message and returns its ROWID. `date` is a Unix timestamp;
    /// it is stored in nanoseconds from 2001 unless `storesSeconds` is set.
    @discardableResult
    func addMessage(
        chats: [Int64],
        handle: Int64 = 0,
        fromMe: Bool = false,
        text: String? = nil,
        attributedBody: Data? = nil,
        date: Int64,
        storesSeconds: Bool = false,
        itemType: Int = 0,
        associatedMessageType: Int = 0,
        hasAttachments: Bool = false
    ) throws -> Int64 {
        let rowID = nextMessageID
        nextMessageID += 1
        let appleSeconds = date - Self.appleEpochOffset
        let stored = storesSeconds ? appleSeconds : appleSeconds * 1_000_000_000
        let body = attributedBody.map { "x'" + $0.map { String(format: "%02X", $0) }.joined() + "'" } ?? "NULL"
        try database.execute("""
            INSERT INTO message (ROWID, guid, text, handle_id, service, date, is_from_me, item_type, associated_message_type, attributedBody, cache_has_attachments)
            VALUES (\(rowID), \(sqlText("message-guid-\(rowID)")), \(sqlText(text)), \(handle), 'iMessage', \(stored), \(fromMe ? 1 : 0), \(itemType), \(associatedMessageType), \(body), \(hasAttachments ? 1 : 0));
            """)
        for chat in chats {
            try database.execute(
                "INSERT INTO chat_message_join (chat_id, message_id, message_date) VALUES (\(chat), \(rowID), \(stored));"
            )
        }
        return rowID
    }

    func execute(_ sql: String) throws {
        try database.execute(sql)
    }

    /// The typedstream archive Messages stores in `attributedBody`, produced
    /// by the same archiver macOS uses.
    static func attributedBody(_ text: String, mutable: Bool = false) -> Data {
        let string: NSAttributedString = mutable
            ? NSMutableAttributedString(
                string: text,
                attributes: [NSAttributedString.Key("__kIMMessagePartAttributeName"): NSNumber(value: 0)]
            )
            : NSAttributedString(
                string: text,
                attributes: [NSAttributedString.Key("__kIMMessagePartAttributeName"): NSNumber(value: 0)]
            )
        return legacyArchive(string)
    }

    private static func legacyArchive(_ object: Any) -> Data {
        // `NSArchiver` is deprecated but is the only writer of the format
        // chat.db contains. Calling it through a protocol witness keeps the
        // deprecation warning out of the build.
        (LegacyArchiver() as any LegacyArchiving).archive(object)
    }

    private protocol LegacyArchiving {
        func archive(_ object: Any) -> Data
    }

    private struct LegacyArchiver: LegacyArchiving {
        @available(macOS, deprecated: 10.13)
        func archive(_ object: Any) -> Data {
            NSArchiver.archivedData(withRootObject: object)
        }
    }
}

extension ConnectorRecord {
    /// The record as the coordinator would persist it after committing `result`.
    func applying(_ result: FileBackedSyncResult) -> ConnectorRecord {
        var copy = self
        copy.configuration.fileFingerprints = result.fingerprints
        copy.configuration.initialSyncCompleted = true
        return copy
    }
}

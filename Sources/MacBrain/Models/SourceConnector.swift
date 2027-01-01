import CryptoKit
import Foundation

enum BrowserKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case safari
    case chrome
    case chromeCanary = "chrome-canary"
    case chromium
    case genericChromium = "generic-chromium"
    case brave
    case braveBeta = "brave-beta"
    case braveNightly = "brave-nightly"
    case opera
    case operaGX = "opera-gx"
    case firefox
    case firefoxDeveloperEdition = "firefox-developer-edition"
    case firefoxNightly = "firefox-nightly"
    case arc
    case dia
    case vivaldi
    case edge
    case edgeBeta = "edge-beta"
    case edgeDev = "edge-dev"
    case edgeCanary = "edge-canary"
    case orion
    case duckDuckGo = "duckduckgo"
    case torBrowser = "tor-browser"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .safari: "Safari"
        case .chrome: "Chrome"
        case .chromeCanary: "Chrome Canary"
        case .chromium: "Chromium"
        case .genericChromium: "Detected Chromium browser"
        case .brave: "Brave"
        case .braveBeta: "Brave Beta"
        case .braveNightly: "Brave Nightly"
        case .opera: "Opera"
        case .operaGX: "Opera GX"
        case .firefox: "Firefox"
        case .firefoxDeveloperEdition: "Firefox Developer Edition"
        case .firefoxNightly: "Firefox Nightly"
        case .arc: "Arc"
        case .dia: "Dia"
        case .vivaldi: "Vivaldi"
        case .edge: "Microsoft Edge"
        case .edgeBeta: "Microsoft Edge Beta"
        case .edgeDev: "Microsoft Edge Dev"
        case .edgeCanary: "Microsoft Edge Canary"
        case .orion: "Orion"
        case .duckDuckGo: "DuckDuckGo"
        case .torBrowser: "Tor Browser"
        }
    }

    var applicationName: String {
        switch self {
        case .safari: "Safari"
        case .chrome: "Google Chrome"
        case .chromeCanary: "Google Chrome Canary"
        case .chromium: "Chromium"
        case .genericChromium: "Unknown Browser"
        case .brave: "Brave Browser"
        case .braveBeta: "Brave Browser Beta"
        case .braveNightly: "Brave Browser Nightly"
        case .opera: "Opera"
        case .operaGX: "Opera GX"
        case .firefox: "Firefox"
        case .firefoxDeveloperEdition: "Firefox Developer Edition"
        case .firefoxNightly: "Firefox Nightly"
        case .arc: "Arc"
        case .dia: "Dia"
        case .vivaldi: "Vivaldi"
        case .edge: "Microsoft Edge"
        case .edgeBeta: "Microsoft Edge Beta"
        case .edgeDev: "Microsoft Edge Dev"
        case .edgeCanary: "Microsoft Edge Canary"
        case .orion: "Orion"
        case .duckDuckGo: "DuckDuckGo"
        case .torBrowser: "Tor Browser"
        }
    }

    var engine: BrowserProfileEngine {
        switch self {
        case .safari: .safari
        case .chrome, .chromeCanary, .chromium, .genericChromium, .brave, .braveBeta, .braveNightly,
             .opera, .operaGX, .arc, .vivaldi, .edge, .edgeBeta, .edgeDev, .edgeCanary:
            .chromium
        case .firefox, .firefoxDeveloperEdition, .firefoxNightly, .torBrowser:
            .firefox
        case .orion, .duckDuckGo: .webKit
        case .dia: .chromium
        }
    }
}

enum SourceConnectorKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case appleNotes
    case appleMail
    case calendar
    case reminders
    case contacts
    case browserProfile
    case messages
    case photos
    case books
    case folder
    case gitRepository

    var id: String { rawValue }

    static var userSelectableKinds: [SourceConnectorKind] {
        allCases
    }

    var supportsMultipleConnections: Bool {
        switch self {
        case .folder, .gitRepository, .browserProfile:
            true
        default:
            false
        }
    }

    /// Kinds that hold an archive of many long, alike records (a mailbox, a
    /// folder of files, a repository, years of browser history). At scale
    /// their chunks outnumber and out-score a small source's on any
    /// question, so evidence holds only a share of them while records of
    /// other kinds compete (`RetrievalConfiguration.bulkEvidenceShare`).
    var holdsBulkArchive: Bool {
        switch self {
        case .appleMail, .folder, .gitRepository, .browserProfile:
            true
        default:
            false
        }
    }

    var displayName: String {
        switch self {
        case .appleNotes: "Apple Notes"
        case .appleMail: "Apple Mail"
        case .calendar: "Apple Calendar"
        case .reminders: "Apple Reminders"
        case .contacts: "Apple Contacts"
        case .browserProfile: "Browser Profiles"
        case .messages: "Messages"
        case .photos: "Photos metadata"
        case .books: "Apple Books"
        case .folder: "Folder"
        case .gitRepository: "Git repository"
        }
    }

    var symbolName: String {
        switch self {
        case .appleNotes: "note.text"
        case .appleMail: "envelope"
        case .calendar: "calendar"
        case .reminders: "checklist"
        case .contacts: "person.2"
        case .browserProfile: "globe"
        case .messages: "message"
        case .photos: "photo.on.rectangle"
        case .books: "books.vertical"
        case .folder: "folder"
        case .gitRepository: "point.3.connected.trianglepath.dotted"
        }
    }

    var privacyDescription: String {
        switch self {
        case .appleNotes: "Reads Notes accounts and folders available on this Mac after macOS Automation permission."
        case .appleMail: "Reads mail that Apple Mail stores on this Mac: headers and message text from Inbox, Sent, Archive, your own mailboxes and Trash (labelled as Trash). Junk and Drafts are skipped. macOS Full Disk Access is required."
        case .calendar: "Reads calendar events after macOS Calendar permission."
        case .reminders: "Reads reminders after macOS Reminders permission."
        case .contacts: "Reads contact names and communication fields after macOS Contacts permission."
        case .browserProfile: "After you confirm, finds installed supported browser profiles and indexes locally stored bookmarks, history, Reading List, downloads, and open tabs where each browser exposes them."
        case .messages: "Reads local Messages history, grouped by conversation and day. macOS Full Disk Access is required."
        case .photos: "Reads Photos metadata only, not original photo or video files."
        case .books: "Reads local Apple Books library metadata. macOS Full Disk Access may be required."
        case .folder: "Indexes supported files recursively, including hidden and secret files. Dependency and build folders are excluded."
        case .gitRepository: "Indexes supported files recursively, including hidden and secret files, plus local Git branches, commits, and changed-file metadata. Dependency and build folders are excluded."
        }
    }

    init(from decoder: Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        switch rawValue {
        case "transcript": self = .folder
        case "safari": self = .browserProfile
        default:
            guard let kind = Self(rawValue: rawValue) else {
                throw DecodingError.dataCorruptedError(in: try decoder.singleValueContainer(), debugDescription: "Unknown source connector.")
            }
            self = kind
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

enum ConnectorStatus: String, Codable, Sendable {
    case ready
    case syncing
    case paused
    case needsAuthorization
    case failed

    /// Whether questions may read, cite or quote the source. Its index is
    /// kept either way, so a resumed source is usable at once.
    var allowsUse: Bool { self != .paused && self != .needsAuthorization }
}

struct SourceConnectorConfiguration: Codable, Equatable, Sendable {
    var accountName: String?
    var containerName: String?
    var localPath: String?
    var securityScopedBookmark: Data?
    var browserKind: BrowserKind?
    var browserDisplayName: String?
    var browserProfileName: String?
    var commitRange: String?
    var syncOffset: Int?
    var initialSyncCompleted: Bool
    var excludedRelativePaths: [String]
    var fileFingerprints: [String: FileFingerprint]
    /// `FolderIndexingRules.contentRulesVersion` of the rules the source's
    /// last verified commit was read with. A different version makes the next
    /// sync read every file again, so the new rules apply to all of them.
    var indexingRulesVersion: String?
    /// Index linked Git worktrees even when they duplicate a repository in the
    /// same folder (folder sources; off by default).
    var includesLinkedWorktrees: Bool

    init(
        accountName: String? = nil,
        containerName: String? = nil,
        localPath: String? = nil,
        securityScopedBookmark: Data? = nil,
        browserKind: BrowserKind? = nil,
        browserDisplayName: String? = nil,
        browserProfileName: String? = nil,
        commitRange: String? = nil,
        syncOffset: Int? = nil,
        initialSyncCompleted: Bool = false,
        excludedRelativePaths: [String] = [],
        fileFingerprints: [String: FileFingerprint] = [:],
        indexingRulesVersion: String? = nil,
        includesLinkedWorktrees: Bool = false
    ) {
        self.accountName = accountName
        self.containerName = containerName
        self.localPath = localPath
        self.securityScopedBookmark = securityScopedBookmark
        self.browserKind = browserKind
        self.browserDisplayName = browserDisplayName
        self.browserProfileName = browserProfileName
        self.commitRange = commitRange
        self.syncOffset = syncOffset
        self.initialSyncCompleted = initialSyncCompleted
        self.excludedRelativePaths = excludedRelativePaths
        self.fileFingerprints = fileFingerprints
        self.indexingRulesVersion = indexingRulesVersion
        self.includesLinkedWorktrees = includesLinkedWorktrees
    }

    private enum CodingKeys: String, CodingKey {
        case accountName
        case containerName
        case localPath
        case securityScopedBookmark
        case browserKind
        case browserDisplayName
        case browserProfileName
        case commitRange
        case syncOffset
        case initialSyncCompleted
        case excludedRelativePaths
        case fileFingerprints
        case indexingRulesVersion
        case includesLinkedWorktrees
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        accountName = try container.decodeIfPresent(String.self, forKey: .accountName)
        containerName = try container.decodeIfPresent(String.self, forKey: .containerName)
        localPath = try container.decodeIfPresent(String.self, forKey: .localPath)
        securityScopedBookmark = try container.decodeIfPresent(Data.self, forKey: .securityScopedBookmark)
        browserKind = try container.decodeIfPresent(BrowserKind.self, forKey: .browserKind)
        browserDisplayName = try container.decodeIfPresent(String.self, forKey: .browserDisplayName)
        browserProfileName = try container.decodeIfPresent(String.self, forKey: .browserProfileName)
        commitRange = try container.decodeIfPresent(String.self, forKey: .commitRange)
        syncOffset = try container.decodeIfPresent(Int.self, forKey: .syncOffset)
        initialSyncCompleted = try container.decodeIfPresent(Bool.self, forKey: .initialSyncCompleted) ?? false
        excludedRelativePaths = try container.decodeIfPresent([String].self, forKey: .excludedRelativePaths) ?? []
        fileFingerprints = try container.decodeIfPresent([String: FileFingerprint].self, forKey: .fileFingerprints) ?? [:]
        indexingRulesVersion = try container.decodeIfPresent(String.self, forKey: .indexingRulesVersion)
        includesLinkedWorktrees = try container.decodeIfPresent(Bool.self, forKey: .includesLinkedWorktrees) ?? false
    }
}

struct FileFingerprint: Codable, Equatable, Sendable {
    let byteCount: Int64
    let modifiedAt: Date?
    let documentExternalIDs: [String]
    /// What the folder rules did with the item when it was last read: left
    /// out for its content (then `documentExternalIDs` is empty) or indexed
    /// only up to the chunk cap. A `FolderScanExclusionReason` raw value, so
    /// an unchanged file is counted without being read again.
    var scanNote: String?

    init(byteCount: Int64, modifiedAt: Date?, documentExternalIDs: [String], scanNote: String? = nil) {
        self.byteCount = byteCount
        self.modifiedAt = modifiedAt
        self.documentExternalIDs = documentExternalIDs
        self.scanNote = scanNote
    }
}

struct ConnectorDocument: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let connectorID: UUID
    let externalID: String
    let title: String
    let text: String
    let sourceLabel: String
    let createdAt: Date?
    let modifiedAt: Date?
    let metadata: [String: String]
    let contentHash: String

    init(
        id: UUID = UUID(),
        connectorID: UUID,
        externalID: String,
        title: String,
        text: String,
        sourceLabel: String,
        createdAt: Date? = nil,
        modifiedAt: Date? = nil,
        metadata: [String: String] = [:]
    ) {
        self.id = id
        self.connectorID = connectorID
        self.externalID = externalID
        self.title = title
        self.text = text
        self.sourceLabel = sourceLabel
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
        self.metadata = metadata
        self.contentHash = Self.hash(title + "\n" + text + "\n" + sourceLabel)
    }

    private static func hash(_ string: String) -> String {
        SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

struct ConnectorRecord: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var kind: SourceConnectorKind
    var displayName: String
    var configuration: SourceConnectorConfiguration
    var status: ConnectorStatus
    var lastSuccessfulSync: Date?
    var lastError: String?
    var documentCount: Int
    var syncProgress: String?
    /// Failed syncs since the last success, and when the latest one failed.
    /// Both are optional so records written by earlier builds still decode;
    /// `SyncRetryBackoff` spaces automatic retries from them.
    var consecutiveSyncFailures: Int?
    var lastSyncFailure: Date?
    /// What the latest successful folder scan left out of the index, or kept
    /// only in part, by reason. Counts only; nil for other kinds of source.
    var scanExclusions: FolderScanExclusions?

    init(
        id: UUID = UUID(),
        kind: SourceConnectorKind,
        displayName: String,
        configuration: SourceConnectorConfiguration,
        status: ConnectorStatus = .syncing,
        lastSuccessfulSync: Date? = nil,
        lastError: String? = nil,
        documentCount: Int = 0,
        syncProgress: String? = nil,
        consecutiveSyncFailures: Int? = nil,
        lastSyncFailure: Date? = nil,
        scanExclusions: FolderScanExclusions? = nil
    ) {
        self.id = id
        self.kind = kind
        self.displayName = displayName
        self.configuration = configuration
        self.status = status
        self.lastSuccessfulSync = lastSuccessfulSync
        self.lastError = lastError
        self.documentCount = documentCount
        self.syncProgress = syncProgress
        self.consecutiveSyncFailures = consecutiveSyncFailures
        self.lastSyncFailure = lastSyncFailure
        self.scanExclusions = scanExclusions
    }
}

enum ConnectorError: LocalizedError, Equatable, Sendable {
    case invalidConfiguration(String)
    case permissionDenied(String)
    case sourceUnavailable(String)
    case malformedContent(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let message), .permissionDenied(let message), .sourceUnavailable(let message), .malformedContent(let message), .failed(let message): message
        }
    }
}

extension SourceConnectorKind {
    /// What the source is called where there is little room.
    var shortName: String {
        switch self {
        case .appleNotes: "Notes"
        case .appleMail: "Mail"
        case .calendar: "Calendar"
        case .reminders: "Reminders"
        case .contacts: "Contacts"
        case .browserProfile: "Browsers"
        case .messages: "Messages"
        case .photos: "Photos"
        case .books: "Books"
        case .folder: "Folder"
        case .gitRepository: "Code"
        }
    }
}

extension SourceConnectorKind {
    /// Read from files macOS protects as a whole and never asks about.
    var needsFullDiskAccess: Bool {
        switch self {
        case .appleMail, .messages, .browserProfile, .books: true
        default: false
        }
    }

    /// The list in System Settings where access to this source is allowed.
    var privacySettingsURL: URL? {
        let list = switch self {
        case .calendar: "Privacy_Calendars"
        case .reminders: "Privacy_Reminders"
        case .contacts: "Privacy_Contacts"
        case .photos: "Privacy_Photos"
        case .appleNotes: "Privacy_Automation"
        case .folder, .gitRepository: "Privacy_FilesAndFolders"
        case .appleMail, .messages, .browserProfile, .books: "Privacy_AllFiles"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(list)")
    }
}

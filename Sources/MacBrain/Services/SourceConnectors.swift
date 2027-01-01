import AppKit
import Foundation

protocol SourceConnector: Sendable {
    var kind: SourceConnectorKind { get }
    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument]
}

struct ConnectorSyncBatch: Sendable {
    let documents: [ConnectorDocument]
    let nextOffset: Int?
    let initialSyncCompleted: Bool
    let progressDescription: String
}

protocol BatchedSourceConnector: SourceConnector {
    func syncBatch(record: ConnectorRecord) async throws -> ConnectorSyncBatch
}

struct FileBackedSyncResult: Sendable {
    let changedDocuments: [ConnectorDocument]
    let presentExternalIDs: [String]
    let fingerprints: [String: FileFingerprint]
    /// What a folder scan left out, or kept only in part. Counts only.
    var exclusions: FolderScanExclusions? = nil
}

protocol FileBackedSourceConnector: SourceConnector {
    func scan(record: ConnectorRecord) async throws -> FileBackedSyncResult

    /// True when the scan's fingerprints name, one per item, every document it
    /// reports present, so a present document missing from the index means the
    /// fingerprints are wrong. A connector that lists identifiers with no
    /// document behind them on purpose (a budgeted scan listing items it has
    /// not rebuilt yet) or keeps one packed sync state returns false.
    var fingerprintsListEveryPresentDocument: Bool { get }

    /// Names the rules the scan applies to an item's content. When it differs
    /// from the version the source's index was read with, the coordinator
    /// invalidates the source first, so every item is read again under the
    /// current rules. Nil for a connector without such rules.
    var indexingRulesVersion: String? { get }
}

extension FileBackedSourceConnector {
    var fingerprintsListEveryPresentDocument: Bool { false }
    var indexingRulesVersion: String? { nil }
}

protocol AppleScriptExecuting: Sendable {
    func execute(_ source: String) async throws -> String
    /// Asks the user, the first time, whether the app may be read.
    func requestAccess(toApplication bundleIdentifier: String) async throws
}

extension AppleScriptExecuting {
    func requestAccess(toApplication bundleIdentifier: String) async throws {}
}

struct AppleScriptExecutor: AppleScriptExecuting {
    private let runScript: @MainActor @Sendable (String) throws -> String
    private let automationStatus: @Sendable (String) async -> OSStatus

    init() {
        self.init(
            runScript: AppleScriptExecutor.runWithNSAppleScript,
            automationStatus: PermissionWait.automationStatus(bundleIdentifier:)
        )
    }

    init(
        runScript: @escaping @MainActor @Sendable (String) throws -> String,
        automationStatus: @escaping @Sendable (String) async -> OSStatus = { _ in noErr }
    ) {
        self.runScript = runScript
        self.automationStatus = automationStatus
    }

    func requestAccess(toApplication bundleIdentifier: String) async throws {
        let status = await automationStatus(bundleIdentifier)
        try Task.checkCancellation()
        // Any other answer is left to the script, which says what is wrong.
        guard status != OSStatus(errAEEventNotPermitted) else {
            throw Self.connectorError(message: "", errorNumber: Int(status))
        }
    }

    /// `NSAppleScript` is a main-thread-only class, so the script runs on the
    /// main actor, one at a time, and the app does not handle events until it
    /// returns. Callers therefore keep each script short: a connector that
    /// reads a whole library asks for it a page at a time and lets the main
    /// run loop turn between pages.
    func execute(_ source: String) async throws -> String {
        try Task.checkCancellation()
        let runScript = self.runScript
        return try await MainActor.run {
            try runScript(source)
        }
    }

    @MainActor
    static func runWithNSAppleScript(_ source: String) throws -> String {
        var error: NSDictionary?
        guard let script = NSAppleScript(source: source) else {
            throw ConnectorError.failed("MacBrain could not prepare the local Automation request.")
        }
        let result = script.executeAndReturnError(&error)
        if error != nil {
            let details =
                error?[NSAppleScript.errorMessage] as? String ?? "macOS Automation request failed."
            let errorNumber = error?[NSAppleScript.errorNumber] as? Int
            throw connectorError(message: details, errorNumber: errorNumber)
        }
        return result.stringValue ?? ""
    }

    static let applicationTimedOutMessage =
        "The app did not respond to MacBrain in time. Open it, dismiss any open dialogs, then sync again."
    static let applicationUnavailableMessage =
        "The app for this source is not available on this Mac. Make sure it is installed and can be opened, then sync again."

    /// errAETimeout: the app accepted the request but did not answer in time.
    private static let timeoutErrorNumber = -1712
    /// procNotFound, connectionInvalid, and the Launch Services "application
    /// not found" / "could not be launched" codes.
    private static let applicationUnavailableErrorNumbers: Set<Int> = [-600, -609, -10810, -10814, -10827]

    static func connectorError(message: String, errorNumber: Int?) -> ConnectorError {
        if errorNumber == -1743
            || message == "macOS Automation request failed."
            || message.localizedCaseInsensitiveContains("not authorized")
            || message.localizedCaseInsensitiveContains("not permitted")
        {
            return .permissionDenied(
                "MacBrain needs Automation permission to read this source. Open System Settings and allow access, then reauthorize."
            )
        }
        if errorNumber == timeoutErrorNumber {
            return .failed(applicationTimedOutMessage)
        }
        if let errorNumber, applicationUnavailableErrorNumbers.contains(errorNumber) {
            return .sourceUnavailable(applicationUnavailableMessage)
        }
        return .failed(message)
    }
}

/// An AppleScript date written as locale-independent numbers.
///
/// `date as text` follows the user's language and region settings
/// ("Friday, 18 December 2026 at 9:14:05 AM", or another wording, order and
/// clock elsewhere), so it cannot be read back reliably. A script instead
/// passes the date to `handler`, which writes `year month day seconds`, the
/// local wall-clock time as four integers: `2026 12 18 33245`. Taking a
/// date value apart is done by AppleScript itself and sends no Apple event.
///
/// AppleScript dates carry no zone: they are wall-clock times in the Mac's
/// time zone, converted with the offset in force on that date. `date(from:)`
/// therefore reads them back in that zone, giving each date its own offset.
/// `time to GMT` is not used, because it is today's offset only.
enum AppleScriptDateParts {
    static let handlerName = "macBrainDateParts"

    /// The Mac's time zone now. `TimeZone.current` is cached by Foundation
    /// until the system zone changes are noticed; the autoupdating zone
    /// follows them, and a fixed copy keeps one sync consistent.
    @Sendable
    static func systemTimeZone() -> TimeZone {
        let zone = TimeZone.autoupdatingCurrent
        return TimeZone(identifier: zone.identifier) ?? zone
    }

    static let handler = """
        on \(handlerName)(dateValue)
            try
                return ((year of dateValue) as integer as text) & " " & ((month of dateValue) as integer as text) & " " & ((day of dateValue) as integer as text) & " " & ((time of dateValue) as integer as text)
            on error
                return ""
            end try
        end \(handlerName)
        """

    static func date(from text: String, timeZone: TimeZone) -> Date? {
        let fields = text.split(separator: " ").compactMap { Int($0) }
        guard fields.count == 4, text.split(separator: " ").count == 4 else { return nil }
        return ConnectorMetadataDate.localDate(
            year: fields[0], month: fields[1], day: fields[2], secondOfDay: fields[3], timeZone: timeZone
        )
    }
}

struct AppleNotesConnector: SourceConnector {
    /// Notes read per script. Each script blocks the main thread while it
    /// runs, so this bounds how long the app is unresponsive at a time.
    static let pageSize = 25
    /// Seconds one Apple event of the listing script may take before the
    /// script gives up, instead of AppleScript's default two minutes on the
    /// main thread. The listing asks for every note identifier of a folder in
    /// one event, so it gets longer than a page.
    static let listingRequestTimeout = 30
    /// Seconds one Apple event of a page script may take. A page sends a few
    /// small events per note, so a Notes that has stopped answering holds the
    /// main thread for at most this long per event.
    static let pageRequestTimeout = 15

    static let unreadableNotesMessage =
        "Notes listed its notes but returned none of them. The previous index was kept."

    let kind: SourceConnectorKind = .appleNotes
    let scriptExecutor: any AppleScriptExecuting
    /// The zone AppleScript writes the Mac's dates in: the system zone at
    /// the time of the sync, read again by every sync so a Mac that changes
    /// zone while MacBrain runs is not read in the zone it launched in.
    let currentTimeZone: @Sendable () -> TimeZone

    init(
        scriptExecutor: any AppleScriptExecuting = AppleScriptExecutor(),
        currentTimeZone: @escaping @Sendable () -> TimeZone = AppleScriptDateParts.systemTimeZone
    ) {
        self.scriptExecutor = scriptExecutor
        self.currentTimeZone = currentTimeZone
    }

    /// A connector that always reads dates in `timeZone`.
    init(scriptExecutor: any AppleScriptExecuting, timeZone: TimeZone) {
        self.init(scriptExecutor: scriptExecutor, currentTimeZone: { timeZone })
    }

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        // One zone for the whole sync, so its pages agree with each other.
        let timeZone = currentTimeZone()
        // One short script lists note identifiers per folder. The notes are
        // then read by identifier, a page at a time, so the order cannot shift
        // between pages when a note is edited during the sync.
        try await scriptExecutor.requestAccess(toApplication: "com.apple.Notes")
        let listing = try await scriptExecutor.execute(Self.listingScript(
            account: record.configuration.accountName?.trimmedNonEmpty ?? "",
            folder: record.configuration.containerName?.trimmedNonEmpty ?? ""
        ))
        let folders = ConnectorRowParser.noteFolders(listing)
        let noteCount = folders.reduce(0) { $0 + $1.noteIDs.count }

        var documents: [ConnectorDocument] = []
        var readCount = 0
        SyncHeartbeat.beat(SyncProgress(activity: "Reading notes", completed: 0, total: noteCount))
        for folder in folders {
            var remaining = folder.noteIDs[...]
            while !remaining.isEmpty {
                let page = remaining.prefix(Self.pageSize)
                remaining = remaining.dropFirst(page.count)
                try Task.checkCancellation()
                // Each page is its own hop onto the main actor, so the main
                // thread is free between pages whether or not this task
                // yields. Yielding only lets other work on this task's
                // executor run first; it is not what keeps the UI responsive.
                await Task.yield()
                let output = try await scriptExecutor.execute(Self.pageScript(noteIDs: Array(page)))
                documents += ConnectorRowParser.notes(
                    output,
                    record: record,
                    account: folder.account.trimmedNonEmpty ?? record.configuration.accountName ?? "All accounts",
                    folder: folder.name.trimmedNonEmpty ?? record.configuration.containerName ?? "All folders",
                    timeZone: timeZone
                )
                readCount += page.count
                SyncHeartbeat.beat(SyncProgress(activity: "Reading notes", completed: readCount, total: noteCount))
            }
        }
        // A note deleted since the listing is skipped by its page. Every note
        // missing is not a deletion, and committing it would empty the index.
        guard noteCount == 0 || !documents.isEmpty else {
            throw ConnectorError.failed(Self.unreadableNotesMessage)
        }
        return documents
    }

    private static let scrubHandler = """
        on scrub(valueText)
            set AppleScript's text item delimiters to character id 31
            set valueText to text items of valueText
            set AppleScript's text item delimiters to " "
            return valueText as text
        end scrub
        """

    /// Rows of `account, folder, note identifiers`, without any note content.
    static func listingScript(account: String, folder: String) -> String {
        """
        \(scrubHandler)
        with timeout of \(listingRequestTimeout) seconds
        tell application "Notes"
            set outputRows to {}
            repeat with sourceAccount in every account
                if "\(account.appleScriptLiteral)" is "" or (name of sourceAccount as text) is "\(account.appleScriptLiteral)" then
                    repeat with sourceFolder in every folder of sourceAccount
                        if "\(folder.appleScriptLiteral)" is "" or (name of sourceFolder as text) is "\(folder.appleScriptLiteral)" then
                            set noteIDs to id of every note of sourceFolder
                            set accountName to my scrub(name of sourceAccount as text)
                            set folderName to my scrub(name of sourceFolder as text)
                            set AppleScript's text item delimiters to character id 31
                            set end of outputRows to accountName & character id 30 & folderName & character id 30 & (noteIDs as text)
                        end if
                    end repeat
                end if
            end repeat
            set AppleScript's text item delimiters to character id 29
            return outputRows as text
        end tell
        end timeout
        """
    }

    /// Rows of `identifier, name, body, modification date` for the given
    /// notes. The date is written as numbers (`AppleScriptDateParts`), never
    /// as `date as text`, whose wording follows the user's locale. Taking it
    /// apart happens in the script, so it costs no Apple event beyond the
    /// one that reads the date.
    static func pageScript(noteIDs: [String]) -> String {
        let identifiers = noteIDs.map { "\"\($0.appleScriptLiteral)\"" }.joined(separator: ", ")
        return """
        \(scrubHandler)
        \(AppleScriptDateParts.handler)
        with timeout of \(pageRequestTimeout) seconds
        tell application "Notes"
            set outputRows to {}
            repeat with noteID in {\(identifiers)}
                try
                    set sourceNote to note id (noteID as text)
                    set modificationDate to (get modification date of sourceNote)
                    set rowText to (noteID as text) & character id 30 & my scrub(name of sourceNote as text) & character id 30 & my scrub(body of sourceNote as text) & character id 30 & my \(AppleScriptDateParts.handlerName)(modificationDate)
                    set end of outputRows to rowText
                on error errorMessage number errorNumber
                    -- -1728: the note no longer exists. Anything else is a real failure.
                    if errorNumber is not -1728 then error errorMessage number errorNumber
                end try
            end repeat
            set AppleScript's text item delimiters to character id 29
            return outputRows as text
        end tell
        end timeout
        """
    }
}

struct AppleMailConnector: BatchedSourceConnector {
    let kind: SourceConnectorKind = .appleMail
    let scriptExecutor: any AppleScriptExecuting
    /// Read at every batch; see `AppleNotesConnector.currentTimeZone`.
    let currentTimeZone: @Sendable () -> TimeZone
    // Mail serializes body retrieval through Apple events; larger batches can
    // exceed its response window and return an empty result without an error.
    private let batchSize = 10

    init(
        scriptExecutor: any AppleScriptExecuting = AppleScriptExecutor(),
        currentTimeZone: @escaping @Sendable () -> TimeZone = AppleScriptDateParts.systemTimeZone
    ) {
        self.scriptExecutor = scriptExecutor
        self.currentTimeZone = currentTimeZone
    }

    /// A connector that always reads dates in `timeZone`.
    init(scriptExecutor: any AppleScriptExecuting, timeZone: TimeZone) {
        self.init(scriptExecutor: scriptExecutor, currentTimeZone: { timeZone })
    }

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        try await syncBatch(record: record).documents
    }

    func syncBatch(record: ConnectorRecord) async throws -> ConnectorSyncBatch {
        let selectedAccount = record.configuration.accountName?.trimmedNonEmpty ?? ""
        let selectedMailbox = record.configuration.containerName?.trimmedNonEmpty ?? ""
        let offset = record.configuration.syncOffset ?? 0
        // Older versions could save an empty Mail result as a completed initial
        // sync. A zero-document source must retry its history once instead of
        // becoming permanently incremental-only.
        let retryEmptyHistory = record.configuration.initialSyncCompleted && record.documentCount == 0
        let useIncrementalCutoff =
            record.configuration.initialSyncCompleted && record.lastSuccessfulSync != nil && !retryEmptyHistory
        let secondsSinceLastSync = useIncrementalCutoff
            ? max(0, Int(Date().timeIntervalSince(record.lastSuccessfulSync ?? .now) - 60))
            : 0
        let script = """
            \(AppleScriptDateParts.handler)
            on scrub(valueText)
                set AppleScript's text item delimiters to character id 31
                set valueText to text items of valueText
                set AppleScript's text item delimiters to " "
                return valueText as text
            end scrub
            with timeout of 60 seconds
            tell application "Mail"
                set outputRows to {}
                set batchOffset to \(offset)
                set maximumMessages to \(batchSize)
                set skippedMessages to 0
                set processedMessages to 0
                set shouldUseCutoff to \(useIncrementalCutoff ? "true" : "false")
                set cutoffDate to current date
                if shouldUseCutoff then
                    set cutoffDate to cutoffDate - \(secondsSinceLastSync)
                end if
                repeat with sourceAccount in every account
                    if processedMessages < maximumMessages then
                    if "\(selectedAccount.appleScriptLiteral)" is "" or (name of sourceAccount as text) is "\(selectedAccount.appleScriptLiteral)" then
                        repeat with sourceMailbox in every mailbox of sourceAccount
                            if processedMessages < maximumMessages then
                            if "\(selectedMailbox.appleScriptLiteral)" is "" or (name of sourceMailbox as text) is "\(selectedMailbox.appleScriptLiteral)" then
                                if shouldUseCutoff then
                                    set candidateMessages to (messages of sourceMailbox whose date sent is greater than cutoffDate)
                                else
                                    set candidateMessages to messages of sourceMailbox
                                end if
                                set candidateCount to count of candidateMessages
                                set startIndex to 1
                                if skippedMessages < batchOffset then
                                    set remainingToSkip to batchOffset - skippedMessages
                                    if candidateCount <= remainingToSkip then
                                        set skippedMessages to skippedMessages + candidateCount
                                    else
                                        set startIndex to remainingToSkip + 1
                                        set skippedMessages to batchOffset
                                    end if
                                else
                                    set startIndex to 1
                                end if
                                if processedMessages < maximumMessages and candidateCount >= startIndex then
                                    set remainingSlots to maximumMessages - processedMessages
                                    set endIndex to startIndex + remainingSlots - 1
                                    if endIndex > candidateCount then set endIndex to candidateCount
                                    set selectedMessages to items startIndex thru endIndex of candidateMessages
                                    repeat with sourceMessage in selectedMessages
                                        set recipientText to ""
                                        try
                                            set recipientText to address of every to recipient of sourceMessage as text
                                        end try
                                        set sentDate to (get date sent of sourceMessage)
                                        set rowText to (id of sourceMessage as text) & character id 30 & my scrub(subject of sourceMessage as text) & character id 30 & my scrub(sender of sourceMessage as text) & character id 30 & my scrub(recipientText) & character id 30 & my scrub(content of sourceMessage as text) & character id 30 & my \(AppleScriptDateParts.handlerName)(sentDate) & character id 30 & (message id of sourceMessage as text) & character id 30 & (name of sourceAccount as text) & character id 30 & (name of sourceMailbox as text)
                                        set end of outputRows to rowText
                                        set processedMessages to processedMessages + 1
                                    end repeat
                                end if
                            end if
                            end if
                        end repeat
                    end if
                    end if
                end repeat
                set AppleScript's text item delimiters to character id 29
                return outputRows as text
            end tell
            end timeout
            """
        let output = try await scriptExecutor.execute(script)
        let documents = try ConnectorRowParser.mail(output, record: record, timeZone: currentTimeZone())
        let hasMore = documents.count == batchSize
        let nextOffset = hasMore ? offset + documents.count : nil
        let phase = useIncrementalCutoff ? "new mail" : "mail history"
        return ConnectorSyncBatch(
            documents: documents,
            nextOffset: nextOffset,
            // A transient empty AppleScript result must not lock a source into
            // incremental-only mode; retry its history on the next sync instead.
            initialSyncCompleted: useIncrementalCutoff || (!documents.isEmpty && !hasMore),
            progressDescription: "Indexed \(documents.count) \(phase) · \(offset + documents.count) total"
        )
    }
}

struct FolderConnector: FileBackedSourceConnector {
    let kind: SourceConnectorKind = .folder
    /// What the scan leaves out and how much of a file it keeps.
    var rules: FolderIndexingRules = .standard
    /// Asks Git what it ignores in each work tree the scan enters.
    var gitIgnore: any GitIgnoreListing = GitIgnoreLister()
    /// One fingerprint per file, naming the documents read from it.
    var fingerprintsListEveryPresentDocument: Bool { true }
    var indexingRulesVersion: String? { rules.contentRulesVersion }

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        try await scan(record: record).changedDocuments
    }

    /// The rules with the source's own choice about duplicate worktrees.
    func rules(for record: ConnectorRecord) -> FolderIndexingRules {
        var rules = rules
        if record.configuration.includesLinkedWorktrees { rules.excludesDuplicateGitWorktrees = false }
        return rules
    }

    func scan(record: ConnectorRecord) async throws -> FileBackedSyncResult {
        let access = try SecurityScopedLocalAccess(configuration: record.configuration)
        defer { access.stop() }
        guard FileManager.default.fileExists(atPath: access.url.path) else {
            throw ConnectorError.sourceUnavailable("The selected folder is no longer available.")
        }
        let scan = try LocalFileIndexer.scan(
            rootURL: access.url,
            connectorID: record.id,
            sourceLabel: "Folder: \(record.displayName)",
            knownFingerprints: record.configuration.fileFingerprints,
            excludedRelativePaths: record.configuration.excludedRelativePaths,
            rules: rules(for: record),
            gitIgnore: gitIgnore
        )
        return FileBackedSyncResult(
            changedDocuments: scan.changedDocuments,
            presentExternalIDs: scan.presentExternalIDs,
            fingerprints: scan.fingerprints,
            exclusions: scan.exclusions
        )
    }
}

protocol GitRunning: Sendable {
    func run(arguments: [String], at repositoryURL: URL) async throws -> String
}

struct GitRunner: GitRunning {
    private let executableURL: URL
    /// How long a terminated Git gets to exit before it is killed, and how
    /// long its output is awaited after it exits.
    private let terminationGrace: TimeInterval
    /// The environment Git runs with; nil inherits this process's.
    private let environment: [String: String]?

    static let defaultExecutableURL = URL(fileURLWithPath: "/usr/bin/git")

    init(
        executableURL: URL = GitRunner.defaultExecutableURL,
        terminationGrace: TimeInterval = 2,
        environment: [String: String]? = nil
    ) {
        self.executableURL = executableURL
        self.terminationGrace = terminationGrace
        self.environment = environment
    }

    func run(arguments: [String], at repositoryURL: URL) async throws -> String {
        try Task.checkCancellation()
        let execution = GitProcessExecution(
            executableURL: executableURL,
            arguments: arguments,
            repositoryURL: repositoryURL,
            terminationGrace: terminationGrace,
            environment: environment,
            heartbeat: SyncHeartbeat.current
        )
        // Waiting for a process blocks its thread, so that happens on a GCD
        // queue rather than a cooperative-pool thread. Cancelling the sync,
        // which a watchdog timeout also does, terminates the process.
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                GitProcessExecution.makeQueue().async {
                    continuation.resume(with: Result { try execution.runToCompletion() })
                }
            }
        } onCancel: {
            execution.cancel()
        }
    }

    /// Git ran longer than a blocking caller allows, and was terminated.
    struct TimeoutError: Error, Equatable {}

    /// Runs Git and blocks the calling thread until it has exited, for a
    /// caller that is itself synchronous, such as the folder scan. The bounds
    /// are those of `run`: cancelling the current task terminates Git (SIGKILL
    /// after the grace), and so does running past `timeout`, which throws
    /// `TimeoutError`. Either way this returns only once Git has exited.
    func runBlocking(arguments: [String], at directoryURL: URL, timeout: TimeInterval) throws -> String {
        try Task.checkCancellation()
        let execution = GitProcessExecution(
            executableURL: executableURL,
            arguments: arguments,
            repositoryURL: directoryURL,
            terminationGrace: terminationGrace,
            environment: environment,
            heartbeat: SyncHeartbeat.current
        )
        let finished = DispatchSemaphore(value: 0)
        let outcome = BlockingOutcome()
        GitProcessExecution.makeQueue().async {
            outcome.set(Result { try execution.runToCompletion() })
            finished.signal()
        }
        // A synchronous caller has no cancellation handler, so it looks.
        let deadline = DispatchTime.now() + timeout
        var timedOut = false
        var hasFinished = false
        while !hasFinished {
            hasFinished = finished.wait(timeout: .now() + .milliseconds(50)) == .success
            guard !hasFinished else { break }
            if Task.isCancelled {
                execution.cancel()
                break
            }
            if DispatchTime.now() >= deadline {
                timedOut = true
                execution.cancel()
                break
            }
        }
        if !hasFinished {
            // Bounded: a terminated Git is killed after the grace, and its
            // output is awaited at most the grace after it exits.
            finished.wait()
        }
        if timedOut { throw TimeoutError() }
        return try outcome.get()
    }

    static let unavailableError = ConnectorError.sourceUnavailable("Git is unavailable on this Mac.")

    static func launchError(_ error: Error) -> ConnectorError {
        LocalFolderAccess.isPermissionDenied(error)
            ? .permissionDenied(LocalFolderAccess.permissionMessage)
            : unavailableError
    }

    static func connectorError(forStandardError standardError: String) -> ConnectorError {
        let message = standardError.trimmingCharacters(in: .whitespacesAndNewlines)
        // macOS privacy protection (TCC) denies a protected folder with EPERM,
        // which Git reports with this strerror text.
        if message.localizedCaseInsensitiveContains("operation not permitted") {
            return .permissionDenied(LocalFolderAccess.permissionMessage)
        }
        return .sourceUnavailable(
            message.isEmpty
                ? "This folder is not a readable Git repository."
                : "This Git repository could not be read.")
    }
}

/// The result of a blocking Git run, handed from the queue that ran it.
private final class BlockingOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<String, Error>?

    func set(_ result: Result<String, Error>) {
        lock.withLock { self.result = result }
    }

    func get() throws -> String {
        guard let result = lock.withLock({ result }) else { throw CancellationError() }
        return try result.get()
    }
}

private final class GitProcessExecution: @unchecked Sendable {
    private let process = Process()
    private let standardOutput = Pipe()
    private let standardError = Pipe()
    private let terminationGrace: TimeInterval
    private let heartbeat: SyncHeartbeat?
    /// Guards everything below. `Process.terminate()` raises if the process
    /// has not launched, so launch and cancellation are ordered here.
    private let lock = NSLock()
    private var isLaunched = false
    private var isCancelled = false
    private var output = Data()
    private var errorOutput = Data()
    /// Signalled once per pipe when that pipe reports end of file. A
    /// semaphore rather than a group: a pipe held open by a descendant never
    /// reports it, and a group may not be released while still entered.
    private let reachedEndOfFile = DispatchSemaphore(value: 0)

    init(
        executableURL: URL,
        arguments: [String],
        repositoryURL: URL,
        terminationGrace: TimeInterval,
        environment: [String: String]?,
        heartbeat: SyncHeartbeat?
    ) {
        process.executableURL = executableURL
        process.arguments = arguments
        process.currentDirectoryURL = repositoryURL
        if let environment { process.environment = environment }
        process.standardOutput = standardOutput
        process.standardError = standardError
        self.terminationGrace = terminationGrace
        self.heartbeat = heartbeat
    }

    /// A queue of its own for each wait on Git. A private queue may always
    /// start a thread; a global queue shares the process's limit on
    /// constrained threads, which synchronous folder scans blocking the
    /// cooperative pool can use up, so Git would never be started or killed.
    static func makeQueue() -> DispatchQueue {
        DispatchQueue(label: "com.macbrain.app.git-process", qos: .utility)
    }

    func cancel() {
        let shouldTerminate = lock.withLock {
            isCancelled = true
            return isLaunched && process.isRunning
        }
        guard shouldTerminate else { return }
        process.terminate()
        // A process that ignores SIGTERM, or is stuck where it cannot act on
        // it, must not be able to outlive its sync.
        Self.makeQueue().asyncAfter(deadline: .now() + terminationGrace) { [self] in
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
    }

    func runToCompletion() throws -> String {
        // Both pipes are drained as data arrives, by handlers rather than
        // blocking reads: `git log` exceeds a pipe buffer in an active
        // repository, and Git blocks once either pipe is full. Nothing here
        // waits on a pipe indefinitely, because a process Git started can
        // inherit the pipe and hold it open long after Git itself has exited.
        drain(standardOutput.fileHandleForReading, beating: true) { [self] in output.append($0) }
        drain(standardError.fileHandleForReading, beating: false) { [self] in errorOutput.append($0) }
        defer {
            // The read ends close when this execution is released. Closing
            // them here could race a handler that is still reading.
            standardOutput.fileHandleForReading.readabilityHandler = nil
            standardError.fileHandleForReading.readabilityHandler = nil
        }

        try lock.withLock {
            if isCancelled { throw CancellationError() }
            do {
                try process.run()
            } catch {
                throw GitRunner.launchError(error)
            }
            isLaunched = true
        }

        process.waitUntilExit()
        // Git has exited, so everything it wrote is already in the pipes and
        // end of file normally follows at once. The grace only matters when a
        // descendant still holds a pipe open.
        let outputDeadline = DispatchTime.now() + terminationGrace
        var openPipes = 2
        while openPipes > 0, reachedEndOfFile.wait(timeout: outputDeadline) == .success {
            openPipes -= 1
        }

        let (wasCancelled, standardOutputData, standardErrorData) = lock.withLock {
            (isCancelled, output, errorOutput)
        }
        if wasCancelled { throw CancellationError() }
        guard process.terminationStatus == 0 else {
            throw GitRunner.connectorError(
                forStandardError: String(decoding: standardErrorData, as: UTF8.self))
        }
        return String(decoding: standardOutputData, as: UTF8.self)
    }

    private func drain(
        _ handle: FileHandle,
        beating: Bool,
        into append: @escaping @Sendable (Data) -> Void
    ) {
        handle.readabilityHandler = { [self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                // End of file. Stop the handler first, so it signals once.
                handle.readabilityHandler = nil
                reachedEndOfFile.signal()
                return
            }
            lock.withLock { append(chunk) }
            if beating { heartbeat?.beat() }
        }
    }
}

struct GitRepositoryConnector: FileBackedSourceConnector {
    /// One fingerprint per tracked file, naming its documents; every commit
    /// is read again by each scan.
    var fingerprintsListEveryPresentDocument: Bool { true }
    /// The folder rules apply to tracked files too; a new version makes the
    /// next sync read them all again, as for a folder.
    var rules: FolderIndexingRules = .standard
    var indexingRulesVersion: String? { rules.contentRulesVersion }

    /// The newest commits indexed per repository. Full history of a long-lived
    /// repository is unbounded in both runtime and memory.
    static let maximumCommitCount = 5_000

    let kind: SourceConnectorKind = .gitRepository
    let runner: any GitRunning

    init(runner: any GitRunning = GitRunner()) {
        self.runner = runner
    }

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        try await scan(record: record).changedDocuments
    }

    func scan(record: ConnectorRecord) async throws -> FileBackedSyncResult {
        let access = try SecurityScopedLocalAccess(configuration: record.configuration)
        defer { access.stop() }
        let repositoryURL = access.url
        let branchOutput = try await runner.run(
            arguments: ["branch", "--format=%(refname:short)"], at: repositoryURL)
        let range = record.configuration.commitRange?.trimmedNonEmpty ?? "HEAD"
        let logOutput = try await runner.run(
            arguments: [
                "log", "--max-count=\(Self.maximumCommitCount)", range, "--date=iso-strict",
                "--format=%x1e%H%x1f%an%x1f%ae%x1f%ad%x1f%s", "--name-only",
            ], at: repositoryURL)
        let trackedFilesOutput = try await runner.run(
            arguments: ["ls-files", "-z"], at: repositoryURL)
        let branches = branchOutput.split(whereSeparator: \.isNewline).map(String.init).filter {
            !$0.isEmpty
        }
        let trackedPaths = Set(
            trackedFilesOutput.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
        )
        let fileScan = try LocalFileIndexer.scan(
            rootURL: repositoryURL,
            connectorID: record.id,
            sourceLabel: "Git: \(record.displayName)",
            knownFingerprints: record.configuration.fileFingerprints,
            allowedRelativePaths: trackedPaths,
            excludedRelativePaths: record.configuration.excludedRelativePaths,
            rules: rules
        )
        let files = fileScan.changedDocuments.map { document in
            var metadata = document.metadata
            metadata["tracked"] = trackedPaths.contains(document.metadata["relativePath"] ?? "") ? "true" : "false"
            metadata["repository"] = record.displayName
            return ConnectorDocument(
                connectorID: document.connectorID,
                externalID: gitExternalID(document.externalID),
                title: document.title,
                text: document.text,
                sourceLabel: document.sourceLabel,
                createdAt: document.createdAt,
                modifiedAt: document.modifiedAt,
                metadata: metadata
            )
        }
        let commits = try ConnectorRowParser.git(logOutput, record: record, branches: branches)
        let fingerprints = Dictionary(uniqueKeysWithValues: fileScan.fingerprints.map { key, value in
            (
                key,
                FileFingerprint(
                    byteCount: value.byteCount,
                    modifiedAt: value.modifiedAt,
                    documentExternalIDs: value.documentExternalIDs.map(gitExternalID),
                    scanNote: value.scanNote
                )
            )
        })
        return FileBackedSyncResult(
            changedDocuments: files + commits,
            presentExternalIDs: fileScan.presentExternalIDs.map(gitExternalID) + commits.map(\.externalID),
            fingerprints: fingerprints,
            exclusions: fileScan.exclusions
        )
    }
}

private func gitExternalID(_ externalID: String) -> String {
    externalID.hasPrefix("git-file:") ? externalID : "git-file:\(externalID)"
}

private enum ConnectorRowParser {
    struct NoteFolder {
        let account: String
        let name: String
        let noteIDs: [String]
    }

    static func noteFolders(_ output: String) -> [NoteFolder] {
        output.split(separator: "\u{1D}").compactMap { row in
            let parts = row.split(separator: "\u{1E}", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 3 else { return nil }
            return NoteFolder(
                account: parts[0],
                name: parts[1],
                noteIDs: parts[2].split(separator: "\u{1F}").map(String.init)
            )
        }
    }

    static func notes(
        _ output: String,
        record: ConnectorRecord,
        account: String,
        folder: String,
        timeZone: TimeZone
    ) -> [ConnectorDocument] {
        guard !output.isEmpty else { return [] }
        return output.split(separator: "\u{1D}").compactMap { row in
            let parts = row.split(separator: "\u{1E}", omittingEmptySubsequences: false).map(
                String.init)
            guard parts.count >= 3 else { return nil }
            let modified = parts.count > 3 ? AppleScriptDateParts.date(from: parts[3], timeZone: timeZone) : nil
            return ConnectorDocument(
                connectorID: record.id,
                externalID: parts[0],
                title: parts[1].isEmpty ? "Untitled note" : parts[1],
                text: parts[2].strippingHTML,
                sourceLabel: "Notes: \(account) / \(folder)",
                // Notes' creation date is not read. Asking for it costs one
                // more Apple event per note on the main thread, and
                // `properties of note`, the one event that returns it with
                // the name, body and modification date, also returns the
                // note's `plaintext`, a second copy of its body.
                modifiedAt: modified,
                metadata: [
                    "account": account,
                    "folder": folder,
                    "modified": modified.map(ConnectorMetadataDate.instantString) ?? "",
                ]
            )
        }
    }

    static func mail(_ output: String, record: ConnectorRecord, timeZone: TimeZone) throws -> [ConnectorDocument] {
        guard !output.isEmpty else { return [] }
        return output.split(separator: "\u{1D}").compactMap { row in
            let parts = row.split(separator: "\u{1E}", omittingEmptySubsequences: false).map(
                String.init)
            guard parts.count >= 6 else { return nil }
            let subject = parts[1].isEmpty ? "No subject" : parts[1]
            let sender = parts[2]
            let recipients = parts[3]
            let body = parts[4]
            let sentDate = AppleScriptDateParts.date(from: parts[5], timeZone: timeZone)
            return ConnectorDocument(
                connectorID: record.id,
                externalID: parts[0],
                title: subject,
                text: "From: \(sender)\nTo: \(recipients)\n\n\(body)",
                sourceLabel:
                    "Mail: \(parts.count > 7 ? parts[7] : record.configuration.accountName ?? "All accounts") / \(parts.count > 8 ? parts[8] : record.configuration.containerName ?? "All mailboxes")",
                createdAt: sentDate,
                modifiedAt: sentDate,
                metadata: [
                    "sender": sender, "recipients": recipients,
                    "sentDate": sentDate.map(ConnectorMetadataDate.instantString) ?? "",
                    "threadID": parts.count > 6 ? parts[6] : parts[0],
                    "account": parts.count > 7 ? parts[7] : record.configuration.accountName ?? "",
                    "mailbox": parts.count > 8
                        ? parts[8] : record.configuration.containerName ?? "",
                ]
            )
        }
    }

    static func git(_ output: String, record: ConnectorRecord, branches: [String]) throws
        -> [ConnectorDocument]
    {
        output.split(separator: "\u{1E}").compactMap { commitChunk in
            let lines = commitChunk.split(whereSeparator: \.isNewline).map(String.init)
            guard let header = lines.first else { return nil }
            let fields = header.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(
                String.init)
            guard fields.count >= 5 else { return nil }
            let files = Array(lines.dropFirst()).filter { !$0.isEmpty }
            let subject = fields[4]
            // `--date=iso-strict` carries the author's offset; metadata
            // keeps the UTC instant so dates from every source compare as text.
            let date = ConnectorMetadataDate.parsedInstant(fields[3])
            let references = subject.matches(
                pattern: "(?i)(?:#\\d+|(?:issue|pr|pull request)\\s*#?\\d+)")
            return ConnectorDocument(
                connectorID: record.id,
                externalID: fields[0],
                title: subject,
                text:
                    "Commit \(fields[0])\nAuthor: \(fields[1]) <\(fields[2])>\nDate: \(fields[3])\nBranches: \(branches.joined(separator: ", "))\nChanged files:\n\(files.joined(separator: "\n"))",
                sourceLabel: "Git: \(record.displayName)",
                createdAt: date,
                modifiedAt: date,
                metadata: [
                    "commit": fields[0], "author": fields[1], "email": fields[2],
                    "date": date.map(ConnectorMetadataDate.instantString) ?? "",
                    "branches": branches.joined(separator: ", "),
                    "changedFiles": files.joined(separator: "\n"),
                    "references": references.joined(separator: ", "),
                ]
            )
        }
    }
}

extension String {
    fileprivate var trimmedNonEmpty: String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    fileprivate var appleScriptLiteral: String {
        replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    fileprivate var strippingHTML: String {
        let fallback = replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        guard let data = data(using: .utf8),
            let attributed = try? NSAttributedString(
                data: data,
                options: [
                    .documentType: NSAttributedString.DocumentType.html,
                    .characterEncoding: String.Encoding.utf8.rawValue,
                ],
                documentAttributes: nil
            )
        else { return fallback }
        return attributed.string == self ? fallback : attributed.string
    }

    fileprivate func matches(pattern: String) -> [String] {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(startIndex..., in: self)
        return expression.matches(in: self, range: range).compactMap {
            Range($0.range, in: self).map { String(self[$0]) }
        }
    }
}

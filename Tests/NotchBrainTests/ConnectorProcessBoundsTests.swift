import Foundation
import Testing
@testable import NotchBrain

struct ConnectorProcessBoundsTests {
    // MARK: Git

    @Test(.timeLimit(.minutes(1)))
    func cancellingAGitRunTerminatesTheProcess() async throws {
        let directory = try makeDirectory()
        let pidFile = directory.appendingPathComponent("pid")
        // `exec` keeps the pid: the process Git would be is the one that sleeps.
        let script = try makeExecutable(
            in: directory,
            body: "echo $$ > '\(pidFile.path)'\nexec sleep 600\n"
        )
        let runner = GitRunner(executableURL: script)

        let run = Task { try await runner.run(arguments: [], at: directory) }
        let pid = try await waitForPID(in: pidFile)
        #expect(kill(pid, 0) == 0)
        run.cancel()

        await #expect(throws: CancellationError.self) {
            try await run.value
        }
        // `run` returned only after `waitUntilExit`, so the process is already reaped.
        let signalResult = kill(pid, 0)
        let signalError = errno
        #expect(signalResult == -1)
        #expect(signalError == ESRCH)
    }

    @Test(.timeLimit(.minutes(1)))
    func aStalledGitRepositorySyncTerminatesGitAndFails() async throws {
        let directory = try makeDirectory()
        let pidFile = directory.appendingPathComponent("pid")
        let script = try makeExecutable(
            in: directory,
            body: "echo $$ > '\(pidFile.path)'\nexec sleep 600\n"
        )
        let repository = LocalSourceRepository(fileURL: directory.appendingPathComponent("sources.json"))
        let clock = ManualSyncClock()
        let coordinator = LocalSourceCoordinator(
            repository: repository,
            syncTimeout: .seconds(120),
            watchdogClock: clock,
            connectors: [GitRepositoryConnector(runner: GitRunner(executableURL: script))]
        )
        let record = try await coordinator.create(
            kind: .gitRepository,
            displayName: "Repository",
            configuration: .init(localPath: directory.path)
        )

        let sync = Task { try await coordinator.sync(id: record.id) }
        // The fake Git is running and silent, and the watchdog is waiting.
        let pid = try await waitForPID(in: pidFile)
        #expect(kill(pid, 0) == 0)
        await clock.waitForSleepCount(1)
        clock.advance(by: .seconds(120))

        await #expect(throws: SyncWatchdog.stalledError(after: .seconds(120))) {
            try await sync.value
        }
        try await waitUntilExited(pid)
        #expect(await repository.record(id: record.id)?.status == .failed)
    }

    @Test(.timeLimit(.minutes(1)))
    func aGitThatIgnoresTerminationIsKilledAfterTheGrace() async throws {
        let directory = try makeDirectory()
        let pidFile = directory.appendingPathComponent("pid")
        // An ignored signal stays ignored across `exec`, so SIGTERM does nothing.
        let script = try makeExecutable(
            in: directory,
            body: "trap '' TERM\necho $$ > '\(pidFile.path)'\nexec sleep 600\n"
        )
        let runner = GitRunner(executableURL: script, terminationGrace: 0.3)

        let run = Task { try await runner.run(arguments: [], at: directory) }
        let pid = try await waitForPID(in: pidFile)
        run.cancel()

        await #expect(throws: CancellationError.self) {
            try await run.value
        }
        let signalResult = kill(pid, 0)
        let signalError = errno
        #expect(signalResult == -1)
        #expect(signalError == ESRCH)
    }

    @Test(.timeLimit(.minutes(1)))
    func aDescendantHoldingThePipeOpenDoesNotKeepAFinishedGitRunWaiting() async throws {
        let directory = try makeDirectory()
        let descendantPIDFile = directory.appendingPathComponent("descendant-pid")
        // The background `sleep` inherits both pipes and outlives the script.
        let script = try makeExecutable(
            in: directory,
            body: "sleep 600 &\necho $! > '\(descendantPIDFile.path)'\necho finished\n"
        )
        let runner = GitRunner(executableURL: script, terminationGrace: 0.3)

        let started = ContinuousClock.now
        let output = try await runner.run(arguments: [], at: directory)
        let elapsed = ContinuousClock.now - started
        let descendant = try await waitForPID(in: descendantPIDFile)
        defer { kill(descendant, SIGKILL) }

        #expect(output == "finished\n")
        #expect(kill(descendant, 0) == 0)
        #expect(elapsed < .seconds(60))
    }

    @Test(.timeLimit(.minutes(1)))
    func aDescendantHoldingThePipeOpenDoesNotKeepACancelledGitRunWaiting() async throws {
        let directory = try makeDirectory()
        let pidFile = directory.appendingPathComponent("pid")
        let descendantPIDFile = directory.appendingPathComponent("descendant-pid")
        // Terminating Git also signals the rest of its process group, so the
        // descendant ignores SIGTERM to outlive it and keep holding the pipe.
        let script = try makeExecutable(
            in: directory,
            body: "(trap '' TERM; exec sleep 600) &\necho $! > '\(descendantPIDFile.path)'\necho $$ > '\(pidFile.path)'\nwait\n"
        )
        let runner = GitRunner(executableURL: script, terminationGrace: 0.3)

        let run = Task { try await runner.run(arguments: [], at: directory) }
        let pid = try await waitForPID(in: pidFile)
        let descendant = try await waitForPID(in: descendantPIDFile)
        defer { kill(descendant, SIGKILL) }
        run.cancel()

        await #expect(throws: CancellationError.self) {
            try await run.value
        }
        try await waitUntilExited(pid)
        // The descendant still holds the pipe; the run returned regardless.
        #expect(kill(descendant, 0) == 0)
    }

    @Test
    func aCancelledTaskNeverLaunchesGit() async throws {
        let directory = try makeDirectory()
        let marker = directory.appendingPathComponent("launched")
        let script = try makeExecutable(in: directory, body: "touch '\(marker.path)'\n")
        let runner = GitRunner(executableURL: script)

        let run = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await runner.run(arguments: [], at: directory)
        }

        await #expect(throws: CancellationError.self) {
            try await run.value
        }
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test
    func gitPrivacyDenialNeedsAuthorization() async throws {
        let directory = try makeDirectory()
        let script = try makeExecutable(
            in: directory,
            body: "echo 'fatal: Unable to read current working directory: Operation not permitted' >&2\nexit 128\n"
        )

        await #expect(throws: ConnectorError.permissionDenied(LocalFolderAccess.permissionMessage)) {
            try await GitRunner(executableURL: script).run(arguments: [], at: directory)
        }
    }

    @Test
    func otherGitFailuresRemainSourceUnavailable() {
        #expect(
            GitRunner.connectorError(forStandardError: "fatal: not a git repository (or any of the parent directories): .git\n")
                == .sourceUnavailable("This Git repository could not be read.")
        )
        #expect(
            GitRunner.connectorError(forStandardError: "  \n")
                == .sourceUnavailable("This folder is not a readable Git repository.")
        )
    }

    @Test
    func gitRunnerReportsAHeartbeatWhileOutputArrives() async throws {
        let directory = try makeDirectory()
        let script = try makeExecutable(in: directory, body: "head -c 262144 /dev/zero | tr '\\0' x\n")
        let beats = BeatCounter()
        let heartbeat = SyncHeartbeat { _ in beats.increment() }

        let output = try await SyncHeartbeat.$current.withValue(heartbeat) {
            try await GitRunner(executableURL: script).run(arguments: [], at: directory)
        }

        #expect(output.count == 262_144)
        #expect(beats.count >= 1)
    }

    @Test
    func localLibraryReadsBeatPerQueryAndPerPageOfRows() async throws {
        let directory = try makeDirectory()
        let databaseURL = directory.appendingPathComponent("library.sqlite")
        try Data().write(to: databaseURL)
        let beats = BeatCounter()
        let heartbeat = SyncHeartbeat { _ in beats.increment() }
        let rowCount = 2 * LocalSQLiteConnection.heartbeatRowInterval + 1

        let outputs = try await SyncHeartbeat.$current.withValue(heartbeat) {
            try await LocalSQLiteReader().read(
                databaseURL: databaseURL,
                queries: [
                    "WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n WHERE x < \(rowCount)) SELECT x FROM n;",
                    "SELECT 1;",
                ],
                sourceName: "a test library"
            )
        }

        #expect(outputs[0].split(separator: "\n").count == rowCount)
        // One beat as each query starts, and one per full page of rows.
        #expect(beats.count == 2 + 2)
    }

    @Test
    func gitLogIsBoundedToTheNewestCommits() async throws {
        let directory = try makeDirectory()
        let runner = ArgumentCapturingGitRunner()
        let record = ConnectorRecord(
            kind: .gitRepository,
            displayName: "Repository",
            configuration: .init(localPath: directory.path, commitRange: "main")
        )

        _ = try await GitRepositoryConnector(runner: runner).scan(record: record)

        let logArguments = try #require(await runner.invocations.first { $0.first == "log" })
        #expect(GitRepositoryConnector.maximumCommitCount == 5_000)
        #expect(logArguments.contains("--max-count=5000"))
        #expect(logArguments.contains("main"))
    }

    @Test
    func gitFolderPrivacyDenialMarksTheSourceAsNeedingAuthorization() async throws {
        let directory = try makeDirectory()
        let script = try makeExecutable(
            in: directory,
            body: "echo 'fatal: Unable to read current working directory: Operation not permitted' >&2\nexit 128\n"
        )
        let repository = LocalSourceRepository(fileURL: directory.appendingPathComponent("sources.json"))
        let coordinator = LocalSourceCoordinator(
            repository: repository,
            connectors: [GitRepositoryConnector(runner: GitRunner(executableURL: script))]
        )
        let record = try await coordinator.create(
            kind: .gitRepository,
            displayName: "Repository",
            configuration: .init(localPath: directory.path)
        )

        _ = try? await coordinator.sync(id: record.id)

        let saved = try #require(await repository.record(id: record.id))
        #expect(saved.status == .needsAuthorization)
        #expect(saved.lastError == LocalFolderAccess.permissionMessage)
    }

    // MARK: AppleScript

    @Test
    func appleScriptRunsOnTheMainThreadWhateverThreadAsksForIt() async throws {
        let executor = AppleScriptExecutor { source in
            Thread.isMainThread ? "main:\(source)" : "background"
        }

        let output = try await Task.detached {
            try await executor.execute("notes script")
        }.value

        #expect(output == "main:notes script")
    }

    @Test
    func nsAppleScriptExecutesThroughTheExecutor() async throws {
        // Pure AppleScript: no application is addressed and no permission is needed.
        let output = try await AppleScriptExecutor().execute("return \"note\" & \"book\"")

        #expect(output == "notebook")
    }

    @Test
    func browserTabsAreReadWithTwoBulkEventsInsteadOfTwoPerTab() {
        let safari = BrowserTabSnapshotProvider.script(for: .safari)
        let chrome = BrowserTabSnapshotProvider.script(for: .chrome)

        #expect(safari.contains("set tabURLs to URL of every tab of every window"))
        #expect(safari.contains("set tabTitles to name of every tab of every window"))
        #expect(chrome.contains("tell application \"Google Chrome\""))
        #expect(chrome.contains("set tabTitles to title of every tab of every window"))
        for script in [safari, chrome] {
            #expect(script.contains("with timeout of 10 seconds"))
            // The only statements inside the tell block are the two bulk reads.
            let tellBlock = script.components(separatedBy: "end tell")[0]
            #expect(!tellBlock.contains("repeat"))
            #expect(tellBlock.components(separatedBy: "every tab of every window").count == 3)
        }
    }

    @Test
    func browserTabRowsPairEachURLWithItsTitleWithoutAnyAppleEvent() async throws {
        // The formatting part of the script, run for real on lists shaped like
        // the two bulk replies: uneven lists, a missing value, an empty window.
        let script = """
            set tabURLs to {{"https://a.example/", missing value, "https://b.example/"}, {}, {"https://c.example/"}}
            set tabTitles to {{"Alpha", "Blank"}, {}}
            \(BrowserTabSnapshotProvider.rowFormatting)
            """
        let output = try await AppleScriptExecutor().execute(script)
        #expect(output == [
            "https://a.example/\u{1F}Alpha",
            "\u{1F}Blank",
            "https://b.example/\u{1F}",
            "https://c.example/\u{1F}",
        ].joined(separator: "\u{1E}"))

        let snapshots = await BrowserTabSnapshotProvider(scriptExecutor: CannedAppleScriptExecutor(output: output))
            .snapshots(for: .safari)
        #expect(snapshots == [
            BrowserTabSnapshot(title: "Alpha", url: "https://a.example/"),
            BrowserTabSnapshot(title: "https://b.example/", url: "https://b.example/"),
            BrowserTabSnapshot(title: "https://c.example/", url: "https://c.example/"),
        ])
    }

    @Test
    func aCancelledTaskDoesNotRunItsScript() async throws {
        let ran = BeatCounter()
        let executor = AppleScriptExecutor { _ in
            ran.increment()
            return ""
        }

        let run = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await executor.execute("notes script")
        }

        await #expect(throws: CancellationError.self) {
            try await run.value
        }
        #expect(ran.count == 0)
    }

    // MARK: Notes paging

    @Test
    func notesAreReadInPagesOfTwentyFiveByIdentifier() async throws {
        let executor = PagedNotesExecutor(folders: [
            ("iCloud", "Work", (1...30).map { "note-work-\($0)" }),
            ("iCloud", "Home", (1...26).map { "note-home-\($0)" }),
        ])
        let record = ConnectorRecord(kind: .appleNotes, displayName: "Apple Notes", configuration: .init())

        let documents = try await AppleNotesConnector(scriptExecutor: executor, timeZone: .gmt).sync(record: record)

        // One listing, then 25 + 5 for the first folder and 25 + 1 for the second.
        #expect(await executor.pageSizes == [25, 5, 25, 1])
        #expect(await executor.listingCount == 1)
        #expect(documents.count == 56)
        #expect(Set(documents.map(\.externalID)).count == 56)
        let workNote = try #require(documents.first { $0.externalID == "note-work-30" })
        #expect(workNote.title == "Title of note-work-30")
        #expect(workNote.text == "Body of note-work-30")
        #expect(workNote.sourceLabel == "Notes: iCloud / Work")
        #expect(workNote.metadata == ["account": "iCloud", "folder": "Work", "modified": "2026-12-18T09:14:05Z"])
        #expect(documents.first { $0.externalID == "note-home-26" }?.metadata["folder"] == "Home")
    }

    @Test
    func notesBeatTheHeartbeatOncePerPageWithTheirProgress() async throws {
        let executor = PagedNotesExecutor(folders: [("iCloud", "Work", (1...60).map { "note-\($0)" })])
        let record = ConnectorRecord(kind: .appleNotes, displayName: "Apple Notes", configuration: .init())
        let progress = ProgressRecorder()
        let heartbeat = SyncHeartbeat { beat in
            if let beat { progress.record(beat) }
        }

        _ = try await SyncHeartbeat.$current.withValue(heartbeat) {
            try await AppleNotesConnector(scriptExecutor: executor).sync(record: record)
        }

        #expect(progress.values == [0, 25, 50, 60].map {
            SyncProgress(activity: "Reading notes", completed: $0, total: 60)
        })
    }

    @Test
    func cancellationStopsNotesBetweenPages() async throws {
        let executor = PagedNotesExecutor(
            folders: [("iCloud", "Work", (1...100).map { "note-\($0)" })],
            cancelsCallerAfterPage: 2
        )
        let record = ConnectorRecord(kind: .appleNotes, displayName: "Apple Notes", configuration: .init())

        let sync = Task {
            try await AppleNotesConnector(scriptExecutor: executor).sync(record: record)
        }

        await #expect(throws: CancellationError.self) {
            try await sync.value
        }
        // Four pages were due; the third was never asked for.
        #expect(await executor.pageSizes == [25, 25])
    }

    @Test
    func notesScriptsAreShortBoundedAndEscapeWhatTheyAreGiven() {
        let listing = AppleNotesConnector.listingScript(account: "Work \"A\"", folder: "")
        let page = AppleNotesConnector.pageScript(noteIDs: ["x-coredata://A/ICNote/p1", "id\"quoted"])

        #expect(listing.contains("with timeout of 30 seconds"))
        #expect(listing.contains("is \"Work \\\"A\\\"\" then"))
        #expect(listing.contains("id of every note of sourceFolder"))
        // The listing carries identifiers only: no note content is requested.
        #expect(!listing.contains("body of"))
        #expect(page.contains("with timeout of 15 seconds"))
        #expect(page.contains("{\"x-coredata://A/ICNote/p1\", \"id\\\"quoted\"}"))
        #expect(page.contains("note id (noteID as text)"))
        #expect(page.contains("if errorNumber is not -1728 then error errorMessage number errorNumber"))
    }

    @Test
    func notesThatAreListedButAllUnreadableFailInsteadOfEmptyingTheIndex() async throws {
        let executor = PagedNotesExecutor(
            folders: [("iCloud", "Work", ["note-1", "note-2"])],
            returnsNoRows: true
        )
        let record = ConnectorRecord(kind: .appleNotes, displayName: "Apple Notes", configuration: .init())

        await #expect(throws: ConnectorError.failed(AppleNotesConnector.unreadableNotesMessage)) {
            try await AppleNotesConnector(scriptExecutor: executor).sync(record: record)
        }
    }

    @Test
    func anAccountWithNoNotesSyncsAsEmpty() async throws {
        let executor = PagedNotesExecutor(folders: [("iCloud", "Work", [])])
        let record = ConnectorRecord(kind: .appleNotes, displayName: "Apple Notes", configuration: .init())

        let documents = try await AppleNotesConnector(scriptExecutor: executor).sync(record: record)

        #expect(documents.isEmpty)
        #expect(await executor.pageSizes.isEmpty)
    }

    @Test
    func appleEventTimeoutIsDistinctFromAGenericFailure() {
        let timeout = AppleScriptExecutor.connectorError(
            message: "Notes got an error: AppleEvent timed out.",
            errorNumber: -1712
        )
        let generic = AppleScriptExecutor.connectorError(
            message: "Notes got an error: Can’t get folder \"Archive\".",
            errorNumber: -1728
        )

        #expect(timeout == .failed(AppleScriptExecutor.applicationTimedOutMessage))
        #expect(generic == .failed("Notes got an error: Can’t get folder \"Archive\"."))
    }

    @Test(arguments: [-600, -609, -10810, -10814, -10827])
    func missingOrUnlaunchableAppIsSourceUnavailable(errorNumber: Int) {
        #expect(
            AppleScriptExecutor.connectorError(message: "Application isn’t running.", errorNumber: errorNumber)
                == .sourceUnavailable(AppleScriptExecutor.applicationUnavailableMessage)
        )
    }

    @Test
    func aNotesTimeoutLeavesTheSourceFailedAndAMissingAppUnavailable() async throws {
        let timedOut = AppleNotesConnector(scriptExecutor: AppleScriptExecutor { _ in
            throw AppleScriptExecutor.connectorError(message: "AppleEvent timed out.", errorNumber: -1712)
        })
        let missing = AppleNotesConnector(scriptExecutor: AppleScriptExecutor { _ in
            throw AppleScriptExecutor.connectorError(message: "Application isn’t running.", errorNumber: -600)
        })
        let record = ConnectorRecord(kind: .appleNotes, displayName: "Apple Notes", configuration: .init())

        await #expect(throws: ConnectorError.failed(AppleScriptExecutor.applicationTimedOutMessage)) {
            try await timedOut.sync(record: record)
        }
        await #expect(throws: ConnectorError.sourceUnavailable(AppleScriptExecutor.applicationUnavailableMessage)) {
            try await missing.sync(record: record)
        }
    }

    // MARK: Helpers

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchbrain-process-bounds-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeExecutable(in directory: URL, body: String) throws -> URL {
        let url = directory.appendingPathComponent("fake-git-\(UUID().uuidString)")
        try Data("#!/bin/sh\n\(body)".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func waitForPID(in file: URL) async throws -> pid_t {
        while true {
            if let text = try? String(contentsOf: file, encoding: .utf8),
               let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return pid
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func waitUntilExited(_ pid: pid_t) async throws {
        while kill(pid, 0) == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private actor ArgumentCapturingGitRunner: GitRunning {
    private(set) var invocations: [[String]] = []

    func run(arguments: [String], at repositoryURL: URL) async throws -> String {
        invocations.append(arguments)
        return ""
    }
}

/// Answers the Notes connector's two scripts from an in-memory library.
private actor PagedNotesExecutor: AppleScriptExecuting {
    private let folders: [(account: String, name: String, noteIDs: [String])]
    private let cancelsCallerAfterPage: Int?
    private let returnsNoRows: Bool
    private(set) var listingCount = 0
    private(set) var pageSizes: [Int] = []

    init(
        folders: [(String, String, [String])],
        cancelsCallerAfterPage: Int? = nil,
        returnsNoRows: Bool = false
    ) {
        self.folders = folders.map { (account: $0.0, name: $0.1, noteIDs: $0.2) }
        self.cancelsCallerAfterPage = cancelsCallerAfterPage
        self.returnsNoRows = returnsNoRows
    }

    func execute(_ source: String) async throws -> String {
        guard source.contains("repeat with noteID in {") else {
            listingCount += 1
            return folders.map { folder in
                [folder.account, folder.name, folder.noteIDs.joined(separator: "\u{1F}")].joined(separator: "\u{1E}")
            }.joined(separator: "\u{1D}")
        }
        let requested = folders.flatMap(\.noteIDs).filter { source.contains("\"\($0)\"") }
        pageSizes.append(requested.count)
        if pageSizes.count == cancelsCallerAfterPage {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        guard !returnsNoRows else { return "" }
        return requested.map { id in
            [id, "Title of \(id)", "Body of \(id)", "2026 12 18 33245"].joined(separator: "\u{1E}")
        }.joined(separator: "\u{1D}")
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [SyncProgress] = []

    var values: [SyncProgress] { lock.withLock { recorded } }
    func record(_ progress: SyncProgress) { lock.withLock { recorded.append(progress) } }
}

private struct CannedAppleScriptExecutor: AppleScriptExecuting {
    let output: String
    func execute(_ source: String) async throws -> String { output }
}

private final class BeatCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int { lock.withLock { value } }
    func increment() { lock.withLock { value += 1 } }
}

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
        // Long enough that the fake Git has certainly launched before the
        // watchdog fires, even on a loaded machine.
        let stallTimeout = Duration.seconds(2)
        let coordinator = LocalSourceCoordinator(
            repository: repository,
            syncTimeout: stallTimeout,
            connectors: [GitRepositoryConnector(runner: GitRunner(executableURL: script))]
        )
        let record = try await coordinator.create(
            kind: .gitRepository,
            displayName: "Repository",
            configuration: .init(localPath: directory.path)
        )

        let sync = Task { try await coordinator.sync(id: record.id) }
        let pid = try await waitForPID(in: pidFile)
        #expect(kill(pid, 0) == 0)

        await #expect(throws: SyncWatchdog.stalledError(after: stallTimeout)) {
            try await sync.value
        }
        try await waitUntilExited(pid)
        #expect(await repository.record(id: record.id)?.status == .failed)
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

    @MainActor
    @Test
    func appleScriptRunsOffTheMainThread() async throws {
        let executor = AppleScriptExecutor { source in
            Thread.isMainThread ? "main" : "background:\(source)"
        }

        let output = try await executor.execute("notes script")

        #expect(output == "background:notes script")
    }

    @MainActor
    @Test
    func nsAppleScriptExecutesOnTheBackgroundQueue() async throws {
        // Pure AppleScript: no application is addressed and no permission is needed.
        let output = try await AppleScriptExecutor().execute("return \"note\" & \"book\"")

        #expect(output == "notebook")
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

private final class BeatCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int { lock.withLock { value } }
    func increment() { lock.withLock { value += 1 } }
}

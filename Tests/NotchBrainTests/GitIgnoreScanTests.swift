import Darwin
import Foundation
import Testing
@testable import NotchBrain

/// The folder scan leaves out what Git ignores, in real temporary repositories.
/// Git runs with its own empty global configuration, so the developer's own
/// global ignore file cannot change the results.
struct GitIgnoreScanTests {
    @Test
    func nestedIgnoreFilesInfoExcludeTheGlobalFileAndANegationAreHonoured() throws {
        let fixture = try GitIgnoreFixture()
        let repo = "Repo"
        try fixture.git(["init", "-q", repo])
        try fixture.write("*.local.md\n!keep.local.md\nbuild-output/\n.env\n", to: "\(repo)/.gitignore")
        try fixture.write("private.md\n", to: "\(repo)/docs/.gitignore")
        try fixture.write("scratch.md\n", to: "\(repo)/.git/info/exclude")
        try fixture.write("global-ignored.md\n", to: "global-excludes")
        try fixture.git(["config", "--file", fixture.globalConfig.path, "core.excludesfile", fixture.root.appendingPathComponent("global-excludes").path])
        for path in [
            "README.md", "notes.local.md", "keep.local.md", "build-output/a.md", "build-output/deep/b.md",
            ".env", "docs/private.md", "docs/public.md", "other/private.md", "scratch.md", "global-ignored.md",
        ] {
            try fixture.write("text of \(path)\n", to: "\(repo)/\(path)")
        }

        let result = try fixture.scan(root: repo)

        #expect(fixture.indexedPaths(result) == [
            ".gitignore", "README.md", "docs/.gitignore", "docs/public.md", "keep.local.md", "other/private.md",
        ])
        // Five files and one folder, which is skipped unlisted.
        #expect(result.exclusions[.gitIgnored] == 6)
        #expect(result.gitIgnoreFailures.isEmpty)
        #expect(result.exclusions.summary == "1 dependency, build or tool folder skipped · 6 Git-ignored files and folders skipped")
    }

    @Test
    func aFolderOfRepositoriesSkipsWhatEachRepositoryIgnores() throws {
        // The real case: a Code folder that is not a repository, holding one
        // whose eval files are ignored by `.gitignore` and by `info/exclude`.
        let fixture = try GitIgnoreFixture()
        try fixture.git(["init", "-q", "Code/App"])
        try fixture.write("eval/*.local.json\neval/results/\n/.env\n", to: "Code/App/.gitignore")
        try fixture.write(".superpowers/\n", to: "Code/App/.git/info/exclude")
        try fixture.write("{\"q\": 1}\n", to: "Code/App/eval/questions.local.json")
        try fixture.write("{\"q\": 1}\n", to: "Code/App/eval/questions.example.json")
        try fixture.write("# run\n", to: "Code/App/eval/results/run.md")
        try fixture.write("# plan\n", to: "Code/App/.superpowers/sdd/plan.md")
        try fixture.write("TOKEN=1\n", to: "Code/App/.env")
        try fixture.write("let app = 1\n", to: "Code/App/Sources/App.swift")
        // A second repository ignores nothing of the first one's names.
        try fixture.git(["init", "-q", "Code/Other"])
        try fixture.write("{\"q\": 1}\n", to: "Code/Other/eval/questions.local.json")
        // A repository nested in the first one's untracked files has its own rules.
        try fixture.git(["init", "-q", "Code/App/tools/inner"])
        try fixture.write("secret.md\n", to: "Code/App/tools/inner/.gitignore")
        try fixture.write("# secret\n", to: "Code/App/tools/inner/secret.md")
        try fixture.write("# open\n", to: "Code/App/tools/inner/open.md")
        try fixture.write("# loose\n", to: "Code/notes.md")

        let result = try fixture.scan(root: "Code")

        #expect(fixture.indexedPaths(result) == [
            "App/.gitignore", "App/Sources/App.swift", "App/eval/questions.example.json",
            "App/tools/inner/.gitignore", "App/tools/inner/open.md",
            "Other/eval/questions.local.json", "notes.md",
        ])
        #expect(result.gitIgnoreFailures.isEmpty)
    }

    @Test
    func aRootInsideAWorkTreeUsesThatTreesRulesUnlessTheTreeIgnoresTheRootItself() throws {
        let fixture = try GitIgnoreFixture()
        try fixture.git(["init", "-q", "Repo"])
        try fixture.write("docs/drafts/\nignored-root/\n", to: "Repo/.gitignore")
        try fixture.write("# kept\n", to: "Repo/docs/guide.md")
        try fixture.write("# draft\n", to: "Repo/docs/drafts/one.md")
        try fixture.write("# chosen\n", to: "Repo/ignored-root/chosen.md")

        #expect(fixture.indexedPaths(try fixture.scan(root: "Repo/docs")) == ["guide.md"])
        // The user chose a folder Git ignores; what is in it is still indexed.
        #expect(fixture.indexedPaths(try fixture.scan(root: "Repo/ignored-root")) == ["chosen.md"])
    }

    @Test
    func linkedWorktreesKeepTheDuplicateRuleAndTheirOwnIgnoreRules() throws {
        let fixture = try GitIgnoreFixture()
        try fixture.git(["init", "-q", "Code/App"])
        try fixture.write(".claude/\n*.local.md\n", to: "Code/App/.gitignore")
        try fixture.write("let app = 1\n", to: "Code/App/Sources/App.swift")
        try fixture.git(["-C", "Code/App", "add", "."])
        try fixture.git(["-C", "Code/App", "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-q", "-m", "init"])
        // A worktree Git ignores, and one it does not; both copy the main checkout.
        try fixture.git(["-C", "Code/App", "worktree", "add", "-q", ".claude/worktrees/agent"])
        try fixture.git(["-C", "Code/App", "worktree", "add", "-q", "../feature"])
        try fixture.write("# mine\n", to: "Code/feature/notes.local.md")

        let result = try fixture.scan(root: "Code")

        #expect(fixture.indexedPaths(result) == ["App/.gitignore", "App/Sources/App.swift"])
        #expect(result.exclusions[.duplicateWorktree] == 1)
        #expect(result.exclusions[.gitIgnored] == 1)
        #expect(result.gitIgnoreFailures.isEmpty)

        // A worktree chosen on its own is the only copy, under its own rules.
        let alone = try fixture.scan(root: "Code/feature")
        #expect(fixture.indexedPaths(alone) == [".gitignore", "Sources/App.swift"])
        #expect(alone.exclusions[.gitIgnored] == 1)
    }

    @Test
    func turningTheRuleOffKeepsIgnoredFiles() throws {
        let fixture = try GitIgnoreFixture()
        try fixture.git(["init", "-q", "Repo"])
        try fixture.write("*.local.md\n", to: "Repo/.gitignore")
        try fixture.write("# mine\n", to: "Repo/notes.local.md")
        var rules = FolderIndexingRules.standard
        rules.respectGitIgnore = false

        let result = try fixture.scan(root: "Repo", rules: rules)

        #expect(fixture.indexedPaths(result) == [".gitignore", "notes.local.md"])
        #expect(result.exclusions[.gitIgnored] == 0)
    }

    @Test
    func withoutGitTheScanKeepsEveryFileAndRecordsTheReason() throws {
        let fixture = try GitIgnoreFixture()
        try fixture.git(["init", "-q", "Repo"])
        try fixture.write("*.local.md\n", to: "Repo/.gitignore")
        try fixture.write("# mine\n", to: "Repo/notes.local.md")
        let missing = GitIgnoreLister(executableURL: fixture.root.appendingPathComponent("no-such-git"))

        let result = try fixture.scan(root: "Repo", lister: missing)

        #expect(fixture.indexedPaths(result) == [".gitignore", "notes.local.md"])
        #expect(result.gitIgnoreFailures == [.gitUnavailable])
        #expect(!GitIgnoreLister.isInstalled(fixture.root.appendingPathComponent("no-such-git")))
    }

    @Test
    func aFailingGitKeepsEveryFile() throws {
        let fixture = try GitIgnoreFixture()
        try fixture.write("[core]\n", to: "Repo/.git/config")
        try fixture.write("# mine\n", to: "Repo/notes.local.md")
        let failing = try fixture.executable(named: "failing-git", body: "echo 'fatal: not a git repository' >&2\nexit 128\n")

        let result = try fixture.scan(root: "Repo", lister: GitIgnoreLister(executableURL: failing))

        #expect(fixture.indexedPaths(result) == ["notes.local.md"])
        #expect(result.gitIgnoreFailures == [.gitFailed])
    }

    @Test
    func aGitPrivacyDenialKeepsEveryFileWithItsReason() throws {
        let fixture = try GitIgnoreFixture()
        try fixture.write("[core]\n", to: "Repo/.git/config")
        try fixture.write("# mine\n", to: "Repo/notes.local.md")
        let denied = try fixture.executable(named: "denied-git", body: "echo 'fatal: Operation not permitted' >&2\nexit 128\n")

        let result = try fixture.scan(root: "Repo", lister: GitIgnoreLister(executableURL: denied))

        #expect(fixture.indexedPaths(result) == ["notes.local.md"])
        #expect(result.gitIgnoreFailures == [.permissionDenied])
    }

    @Test
    func gitIsAskedOncePerWorkTreePerScan() throws {
        let fixture = try GitIgnoreFixture()
        try fixture.write("[core]\n", to: "Code/A/.git/config")
        try fixture.write("[core]\n", to: "Code/B/.git/config")
        for path in ["A/one.md", "A/deep/two.md", "A/deep/er/three.md", "B/one.md", "loose.md"] {
            try fixture.write("# \(path)\n", to: "Code/\(path)")
        }
        let log = fixture.root.appendingPathComponent("calls")
        let counting = try fixture.executable(named: "counting-git", body: "echo call >> '\(log.path)'\nprintf 'one.md\\0'\n")

        let result = try fixture.scan(root: "Code", lister: GitIgnoreLister(executableURL: counting))

        #expect(fixture.indexedPaths(result) == ["A/deep/er/three.md", "A/deep/two.md", "loose.md"])
        let calls = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        #expect(calls.count == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingTheScanTerminatesGitAndStopsTheScan() async throws {
        let fixture = try GitIgnoreFixture()
        try fixture.write("[core]\n", to: "Repo/.git/config")
        try fixture.write("# mine\n", to: "Repo/notes.md")
        let pidFile = fixture.root.appendingPathComponent("pid")
        let sleeping = try fixture.executable(named: "sleeping-git", body: "echo $$ > '\(pidFile.path)'\nexec sleep 600\n")
        let lister = GitIgnoreLister(executableURL: sleeping, timeout: 120)
        let root = fixture.root.appendingPathComponent("Repo")

        let scan = Task {
            try LocalFileIndexer.scan(rootURL: root, connectorID: UUID(), sourceLabel: "Folder: Repo", gitIgnore: lister)
        }
        let pid = try await GitIgnoreFixture.waitForPID(in: pidFile)
        #expect(kill(pid, 0) == 0)
        scan.cancel()

        await #expect(throws: CancellationError.self) {
            try await scan.value
        }
        try await GitIgnoreFixture.waitUntilExited(pid)
    }

    @Test(.timeLimit(.minutes(1)))
    func aGitThatRunsPastTheTimeoutIsTerminatedAndItsTreeKeepsItsFiles() async throws {
        let fixture = try GitIgnoreFixture()
        try fixture.write("[core]\n", to: "Repo/.git/config")
        try fixture.write("# mine\n", to: "Repo/notes.md")
        let pidFile = fixture.root.appendingPathComponent("pid")
        let sleeping = try fixture.executable(named: "sleeping-git", body: "echo $$ > '\(pidFile.path)'\nexec sleep 600\n")
        let lister = GitIgnoreLister(executableURL: sleeping, timeout: 0.5, terminationGrace: 0.3)

        let result = try fixture.scan(root: "Repo", lister: lister)

        #expect(fixture.indexedPaths(result) == ["notes.md"])
        #expect(result.gitIgnoreFailures == [.timedOut])
        let pid = try await GitIgnoreFixture.waitForPID(in: pidFile)
        try await GitIgnoreFixture.waitUntilExited(pid)
    }

    @Test
    func aFileNewlyIgnoredLeavesTheIndexThroughTheNormalCommit() async throws {
        let fixture = try GitIgnoreFixture()
        try fixture.git(["init", "-q", "Work"])
        try fixture.write("ALPHA-MARKER launch checklist\n", to: "Work/plans/launch.md")
        try fixture.write("BETA-MARKER private scratch\n", to: "Work/scratch/notes.md")
        let database = try NotchBrainDatabase(url: fixture.root.appendingPathComponent("macbrain.sqlite"))
        let repository = LocalSourceRepository(
            fileURL: fixture.root.appendingPathComponent("local-sources.json"),
            database: database
        )
        let coordinator = LocalSourceCoordinator(
            repository: repository,
            connectors: [FolderConnector(gitIgnore: fixture.lister)]
        )
        let record = try await coordinator.create(
            kind: .folder,
            displayName: "Work",
            configuration: .init(localPath: fixture.root.appendingPathComponent("Work").path)
        )
        let first = try await coordinator.sync(id: record.id)
        #expect(first.documentCount == 2)
        #expect(try await database.searchChunks(matching: "BETA-MARKER").count == 1)

        // Only the ignore file changes; the ignored file is untouched on disk.
        try fixture.write("scratch/\n", to: "Work/.gitignore")
        let refreshed = try await coordinator.sync(id: record.id)

        let health = try #require(await repository.verifiedIndexHealth(for: record.id))
        #expect(refreshed.documentCount == 2) // launch.md and the new .gitignore
        #expect(health.documentCount == 2)
        #expect(try await database.searchChunks(matching: "BETA-MARKER").isEmpty)
        #expect(try await database.searchChunks(matching: "ALPHA-MARKER").count == 1)
        #expect(refreshed.configuration.fileFingerprints.keys.allSatisfy { !$0.contains("/scratch/") })
        #expect(refreshed.scanExclusions?[.gitIgnored] == 1)
    }
}

// MARK: - Fixture

private struct GitIgnoreFixture {
    let root: URL
    /// An empty global configuration, so the developer's own settings stay out.
    let globalConfig: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchbrain-gitignore-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        globalConfig = root.appendingPathComponent("gitconfig")
        try Data().write(to: globalConfig)
    }

    var environment: [String: String] {
        ["GIT_CONFIG_GLOBAL": globalConfig.path, "GIT_CONFIG_NOSYSTEM": "1"]
    }

    var lister: GitIgnoreLister { GitIgnoreLister(environmentOverrides: environment) }

    func write(_ text: String, to relativePath: String) throws {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func git(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = root
        var environment = ProcessInfo.processInfo.environment
        environment.merge(self.environment) { _, new in new }
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure(message: "git \(arguments.joined(separator: " ")) exited \(process.terminationStatus)")
        }
    }

    func executable(named name: String, body: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data("#!/bin/sh\n\(body)".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    func scan(
        root relativeRoot: String,
        rules: FolderIndexingRules = .standard,
        lister: GitIgnoreLister? = nil
    ) throws -> LocalFileIndexer.ScanResult {
        try LocalFileIndexer.scan(
            rootURL: root.appendingPathComponent(relativeRoot, isDirectory: true),
            connectorID: UUID(),
            sourceLabel: "Folder: Work",
            rules: rules,
            gitIgnore: lister ?? self.lister
        )
    }

    func indexedPaths(_ result: LocalFileIndexer.ScanResult) -> [String] {
        result.changedDocuments.compactMap { $0.metadata["relativePath"] }.sorted()
    }

    struct Failure: Error { let message: String }

    static func waitForPID(in url: URL) async throws -> pid_t {
        for _ in 0..<500 {
            if let text = try? String(contentsOf: url, encoding: .utf8),
               let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return pid
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure(message: "the fake Git never started")
    }

    static func waitUntilExited(_ pid: pid_t) async throws {
        for _ in 0..<500 {
            if kill(pid, 0) == -1, errno == ESRCH { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure(message: "the fake Git is still running")
    }
}

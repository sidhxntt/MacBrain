import Foundation
import os

/// Why Git could not say what it ignores in one work tree. Logged as a code
/// only; the scan then keeps that tree's files, as without the rule.
enum GitIgnoreFailure: String, Error, Sendable, Equatable {
    /// No Git binary, or only the `/usr/bin/git` stub without developer tools.
    case gitUnavailable = "git_unavailable"
    /// macOS privacy protection denied Git the folder.
    case permissionDenied = "permission_denied"
    case timedOut = "timed_out"
    /// Git ran and failed, for example a damaged or foreign-owned repository.
    case gitFailed = "git_failed"
}

/// Lists the paths Git ignores in one work tree.
protocol GitIgnoreListing: Sendable {
    /// Paths relative to `directoryURL` that Git reports as ignored there;
    /// a directory ends in `/`. Throws `CancellationError` when the task is
    /// cancelled, or a `GitIgnoreFailure`.
    func ignoredPaths(in directoryURL: URL) throws -> [String]
}

/// Asks the Git binary through the bounded `GitRunner`: one
/// `git -C <dir> ls-files -z --others --ignored --exclude-standard --directory`
/// per work tree, which covers `.gitignore` at every level,
/// `.git/info/exclude` and the global `core.excludesfile`.
struct GitIgnoreLister: GitIgnoreListing {
    var executableURL: URL
    /// Merged over this process's environment, for tests.
    var environmentOverrides: [String: String]
    var timeout: TimeInterval
    var terminationGrace: TimeInterval

    init(
        executableURL: URL = GitRunner.defaultExecutableURL,
        environmentOverrides: [String: String] = [:],
        timeout: TimeInterval = 30,
        terminationGrace: TimeInterval = 2
    ) {
        self.executableURL = executableURL
        self.environmentOverrides = environmentOverrides
        self.timeout = timeout
        self.terminationGrace = terminationGrace
    }

    static let arguments = ["ls-files", "-z", "--others", "--ignored", "--exclude-standard", "--directory"]

    func ignoredPaths(in directoryURL: URL) throws -> [String] {
        guard Self.isInstalled(executableURL) else { throw GitIgnoreFailure.gitUnavailable }
        let runner = GitRunner(
            executableURL: executableURL,
            terminationGrace: terminationGrace,
            environment: environment()
        )
        let output: String
        do {
            output = try runner.runBlocking(
                // No file system monitor: it would start a daemon that
                // outlives the scan.
                arguments: ["-c", "core.fsmonitor=false", "-C", directoryURL.path] + Self.arguments,
                at: directoryURL,
                timeout: timeout
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch is GitRunner.TimeoutError {
            throw GitIgnoreFailure.timedOut
        } catch let error as ConnectorError {
            if case .permissionDenied = error { throw GitIgnoreFailure.permissionDenied }
            throw error == GitRunner.unavailableError ? GitIgnoreFailure.gitUnavailable : GitIgnoreFailure.gitFailed
        } catch {
            throw GitIgnoreFailure.gitFailed
        }
        return output.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
    }

    /// This process's environment without the variables that point Git at
    /// another repository, so `-C` alone decides which one it reads; and
    /// without optional locks, so a scan never contends with the user's Git.
    private func environment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY", "GIT_PREFIX", "GIT_NAMESPACE"] {
            environment[key] = nil
        }
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment.merge(environmentOverrides) { _, override in override }
        return environment
    }

    /// `/usr/bin/git` is a stub that asks to install the developer tools when
    /// they are missing, which a background scan must never do. It is used
    /// only when a developer directory with a real Git exists.
    static func isInstalled(_ executableURL: URL) -> Bool {
        let fileManager = FileManager.default
        guard executableURL.standardizedFileURL.path == GitRunner.defaultExecutableURL.path else {
            return fileManager.isExecutableFile(atPath: executableURL.path)
        }
        return developerToolsGitIsInstalled
    }

    private static let developerToolsGitIsInstalled: Bool = {
        let fileManager = FileManager.default
        var directories: [String] = []
        if let developerDirectory = ProcessInfo.processInfo.environment["DEVELOPER_DIR"], !developerDirectory.isEmpty {
            directories.append(developerDirectory)
        }
        if let selected = try? fileManager.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link") {
            directories.append(selected)
        }
        directories += ["/Applications/Xcode.app/Contents/Developer", "/Library/Developer/CommandLineTools"]
        return directories.contains { fileManager.isExecutableFile(atPath: $0 + "/usr/bin/git") }
    }()
}

/// What Git ignores under one scan root, asked once per work tree per scan
/// and only when the scan first looks inside that tree.
///
/// A path is ignored when the work tree holding it ignores it or one of its
/// folders. The root's own tree is the one around the root (the root, or a
/// folder above it, holds `.git`, a directory or a linked worktree's file);
/// a folder inside the root that holds `.git` starts its own tree, which Git
/// treats as opaque from the outside. A tree that cannot be asked ignores
/// nothing. When Git reports the root itself as ignored (`./`), nothing under
/// it is: the user chose that folder.
final class GitIgnoredPaths {
    private struct Listing {
        var files: Set<String> = []
        var directories: Set<String> = []
    }

    private static let logger = Logger(subsystem: "com.macbrain.app", category: "connectors")

    private let rootURL: URL
    private let lister: any GitIgnoreListing
    private lazy var rootIsInWorkTree: Bool = Self.isInsideWorkTree(rootURL)
    /// Relative directory path → whether it holds `.git`.
    private var holdsGitByDirectory: [String: Bool] = [:]
    /// Relative path of a work tree's top → what it ignores; nil when Git
    /// could not say.
    private var listings: [String: Listing?] = [:]
    private(set) var failures: [GitIgnoreFailure] = []

    init(rootURL: URL, lister: any GitIgnoreListing) {
        self.rootURL = rootURL
        self.lister = lister
    }

    /// Whether Git ignores the item at `relativePath` (relative to the root).
    /// A cancelled task gets false; the scan stops at its next cancellation
    /// check, before anything is committed.
    func isIgnored(relativePath: String, isDirectory: Bool) -> Bool {
        let components = relativePath.split(separator: "/").map(String.init)
        guard !components.isEmpty else { return false }
        var tree: String? = rootIsInWorkTree ? "" : nil
        for index in components.indices {
            let isLast = index == components.count - 1
            let prefix = components[0...index].joined(separator: "/")
            if let tree, let listing = listing(forTree: tree) {
                let inTree = tree.isEmpty ? prefix : String(prefix.dropFirst(tree.count + 1))
                if listing.directories.contains(inTree) { return true }
                if isLast, !isDirectory, listing.files.contains(inTree) { return true }
            }
            if !isLast || isDirectory, holdsGit(directory: prefix) {
                tree = prefix
            }
        }
        return false
    }

    private func holdsGit(directory relativePath: String) -> Bool {
        if let known = holdsGitByDirectory[relativePath] { return known }
        let holds = FileManager.default.fileExists(
            atPath: rootURL.appendingPathComponent(relativePath).appendingPathComponent(".git").path)
        holdsGitByDirectory[relativePath] = holds
        return holds
    }

    private func listing(forTree tree: String) -> Listing? {
        if let known = listings[tree] { return known }
        let directoryURL = tree.isEmpty ? rootURL : rootURL.appendingPathComponent(tree, isDirectory: true)
        let listing: Listing?
        do {
            var result = Listing()
            for path in try lister.ignoredPaths(in: directoryURL) {
                if path.hasSuffix("/") {
                    let directory = String(path.dropLast())
                    // `./`: the tree's own top is ignored by an outer rule.
                    guard !directory.isEmpty, directory != "." else { continue }
                    result.directories.insert(directory)
                } else {
                    result.files.insert(path)
                }
            }
            listing = result
        } catch is CancellationError {
            // Not remembered: the scan is stopping.
            return nil
        } catch {
            let failure = error as? GitIgnoreFailure ?? .gitFailed
            failures.append(failure)
            Self.logger.notice("Git ignore rules not applied to one work tree: reason \(failure.rawValue, privacy: .public)")
            listing = nil
        }
        listings[tree] = listing
        return listing
    }

    /// True when the root or a folder above it holds `.git`.
    private static func isInsideWorkTree(_ rootURL: URL) -> Bool {
        var components = rootURL.standardizedFileURL.resolvingSymlinksInPath().pathComponents.filter { $0 != "/" }
        while true {
            let directory = "/" + components.joined(separator: "/")
            let marker = directory.hasSuffix("/") ? directory + ".git" : directory + "/.git"
            if FileManager.default.fileExists(atPath: marker) { return true }
            guard !components.isEmpty else { return false }
            components.removeLast()
        }
    }
}

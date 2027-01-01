import Foundation
import XCTest
@testable import MacBrain

final class LocalFileIndexerTests: XCTestCase {
    func testSecondScanUsesFingerprintsAndReturnsOnlyChangedDocuments() throws {
        let root = try makeIndexerDirectory()
        let file = root.appendingPathComponent("brief.md")
        try Data("# Brief\nInitial evidence".utf8).write(to: file)
        let connectorID = UUID()

        let initial = try LocalFileIndexer.scan(
            rootURL: root,
            connectorID: connectorID,
            sourceLabel: "Folder: Work"
        )
        let unchanged = try LocalFileIndexer.scan(
            rootURL: root,
            connectorID: connectorID,
            sourceLabel: "Folder: Work",
            knownFingerprints: initial.fingerprints
        )

        XCTAssertEqual(initial.changedDocuments.count, 1)
        XCTAssertTrue(unchanged.changedDocuments.isEmpty)
        XCTAssertEqual(unchanged.presentExternalIDs, initial.presentExternalIDs)

        try Data("# Brief\nRevised evidence".utf8).write(to: file)
        let changed = try LocalFileIndexer.scan(
            rootURL: root,
            connectorID: connectorID,
            sourceLabel: "Folder: Work",
            knownFingerprints: initial.fingerprints
        )
        XCTAssertEqual(changed.changedDocuments.count, 1)
        XCTAssertTrue(changed.changedDocuments[0].text.contains("Revised"))
    }

    func testUserExcludesRemoveMatchingDescendantsWhileKeepingHiddenFiles() throws {
        let root = try makeIndexerDirectory()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Private", isDirectory: true), withIntermediateDirectories: true)
        try Data("Included".utf8).write(to: root.appendingPathComponent(".notes.md"))
        try Data("Excluded".utf8).write(to: root.appendingPathComponent("Private/notes.md"))

        let result = try LocalFileIndexer.scan(
            rootURL: root,
            connectorID: UUID(),
            sourceLabel: "Folder: Work",
            excludedRelativePaths: ["Private"]
        )

        XCTAssertEqual(result.changedDocuments.map { $0.metadata["relativePath"] }, [".notes.md"])
    }

    func testDependencyAndToolCacheDirectoriesAreExcludedAtAnyDepth() throws {
        let root = try makeIndexerDirectory()
        let excludedNames = [
            ".venv", "venv", "__pycache__", "site-packages", "target", ".next", ".nuxt",
            ".turbo", ".cache", "coverage", ".gradle", ".idea"
        ]
        for name in excludedNames {
            try write("excluded", to: root.appendingPathComponent("\(name)/lib/module.py"))
            try write("excluded", to: root.appendingPathComponent("apps/web/\(name)/chunk.js"))
        }
        try write("included", to: root.appendingPathComponent("apps/web/page.tsx"))
        try write("included", to: root.appendingPathComponent("VENV-notes/readme.md"))

        let result = try LocalFileIndexer.scan(rootURL: root, connectorID: UUID(), sourceLabel: "Folder: Work")

        XCTAssertEqual(
            result.changedDocuments.compactMap { $0.metadata["relativePath"] }.sorted(),
            ["VENV-notes/readme.md", "apps/web/page.tsx"]
        )
    }

    func testExtensionlessFilesAreIndexedOnlyWhenTheySniffAsText() throws {
        let root = try makeIndexerDirectory()
        try write("#!/bin/sh\necho deploy\n", to: root.appendingPathComponent("deploy"))
        try write("FROM swift:6.0\n", to: root.appendingPathComponent("Dockerfile"))
        // Mach-O magic followed by NUL padding, as in a compiled executable.
        try Data([0xCF, 0xFA, 0xED, 0xFE, 0x07, 0x00, 0x00, 0x01] + [UInt8](repeating: 0, count: 64))
            .write(to: root.appendingPathComponent("compiled-tool"))
        // No NUL byte, but not UTF-8 either.
        try Data([0xFF, 0xFE, 0xFD, 0xFC, 0xFB]).write(to: root.appendingPathComponent("latin-blob"))
        // A NUL byte past the sniffed prefix does not disqualify a file. The
        // text has ordinary lines, so the minified-text rule leaves it alone.
        try Data(Array(String(repeating: String(repeating: "a", count: 89) + "\n", count: 100).utf8) + [0x00])
            .write(to: root.appendingPathComponent("late-nul"))

        let result = try LocalFileIndexer.scan(rootURL: root, connectorID: UUID(), sourceLabel: "Folder: Work")

        XCTAssertEqual(
            result.changedDocuments.compactMap { $0.metadata["relativePath"] }.sorted(),
            ["Dockerfile", "deploy", "late-nul"]
        )
        XCTAssertEqual(
            result.fingerprints.keys.map { URL(fileURLWithPath: $0).lastPathComponent }.sorted(),
            ["Dockerfile", "deploy", "late-nul"]
        )
    }

    func testTextSniffAcceptsAPrefixCutInsideAMultiByteCharacter() {
        let text = Data(String(repeating: "é", count: 4_096).utf8)
        XCTAssertEqual(text.count, 8_192)

        // Cutting one byte early splits the final two-byte scalar.
        XCTAssertTrue(LocalFileIndexer.looksLikeText(prefix: text.dropLast(1), isTruncated: true))
        XCTAssertFalse(LocalFileIndexer.looksLikeText(prefix: text.dropLast(1), isTruncated: false))
        XCTAssertFalse(LocalFileIndexer.looksLikeText(prefix: Data([0x41, 0x00, 0x42]), isTruncated: false))
        XCTAssertTrue(LocalFileIndexer.looksLikeText(prefix: Data(), isTruncated: false))
    }

    func testCancellationStopsTheScanWhileItIsFindingFiles() async throws {
        let root = try makeIndexerDirectory()
        for index in 0..<40 {
            try write("note \(index)", to: root.appendingPathComponent("notes/note-\(index).md"))
        }
        let observed = ObservedBeats()
        let heartbeat = SyncHeartbeat { progress in
            guard let progress else { return }
            observed.record(progress)
            if progress.activity == "Finding files", progress.completed == 5 {
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }

        let scan = Task {
            try SyncHeartbeat.$current.withValue(heartbeat) {
                try LocalFileIndexer.scan(rootURL: root, connectorID: UUID(), sourceLabel: "Folder: Work")
            }
        }
        let result = await scan.result

        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(observed.maximumCompleted(activity: "Finding files"), 5)
        XCTAssertNil(observed.maximumCompleted(activity: "Reading files"))
    }

    func testCancellationStopsTheScanWhileItIsReadingFiles() async throws {
        let root = try makeIndexerDirectory()
        for index in 0..<40 {
            try write("note \(index)", to: root.appendingPathComponent("note-\(index).md"))
        }
        let observed = ObservedBeats()
        let heartbeat = SyncHeartbeat { progress in
            guard let progress else { return }
            observed.record(progress)
            if progress.activity == "Reading files", progress.completed == 3 {
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }

        let scan = Task {
            try SyncHeartbeat.$current.withValue(heartbeat) {
                try LocalFileIndexer.scan(rootURL: root, connectorID: UUID(), sourceLabel: "Folder: Work")
            }
        }
        let result = await scan.result

        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(observed.maximumCompleted(activity: "Reading files"), 3)
        XCTAssertEqual(observed.total(activity: "Reading files"), 40)
    }

    func testScanReportsAHeartbeatForEveryFile() throws {
        let root = try makeIndexerDirectory()
        for index in 0..<6 {
            try write("note \(index)", to: root.appendingPathComponent("note-\(index).md"))
        }
        let observed = ObservedBeats()
        let heartbeat = SyncHeartbeat { progress in
            if let progress { observed.record(progress) }
        }

        let result = try SyncHeartbeat.$current.withValue(heartbeat) {
            try LocalFileIndexer.scan(rootURL: root, connectorID: UUID(), sourceLabel: "Folder: Work")
        }

        XCTAssertEqual(result.changedDocuments.count, 6)
        XCTAssertEqual(observed.completedValues(activity: "Reading files"), [0, 1, 2, 3, 4, 5])
        XCTAssertEqual(heartbeat.progress, SyncProgress(activity: "Reading files", completed: 5, total: 6))
    }

    func testUnreadableRootFolderNeedsAuthorizationInsteadOfScanningAsEmpty() throws {
        let root = try makeIndexerDirectory()
        try write("evidence", to: root.appendingPathComponent("brief.md"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path) }

        XCTAssertThrowsError(
            try LocalFileIndexer.scan(rootURL: root, connectorID: UUID(), sourceLabel: "Folder: Work")
        ) { error in
            XCTAssertEqual(error as? ConnectorError, .permissionDenied(LocalFolderAccess.permissionMessage))
        }
    }

    func testTextSniffAcceptsThreeAndFourByteScalarsCutAtTheSniffBoundary() {
        let sniffLength = 8_192
        for scalar in ["€", "😀"] {
            let scalarBytes = Array(scalar.utf8)
            // Every cut inside the scalar: one byte of it left in the prefix, up
            // to all but its last byte.
            for keptBytes in 1..<scalarBytes.count {
                let padding = [UInt8](repeating: 0x61, count: sniffLength - keptBytes)
                let prefix = Data(padding + scalarBytes.prefix(keptBytes))
                XCTAssertEqual(prefix.count, sniffLength)
                XCTAssertTrue(
                    LocalFileIndexer.looksLikeText(prefix: prefix, isTruncated: true),
                    "\(scalarBytes.count)-byte scalar cut after \(keptBytes) byte(s)"
                )
                XCTAssertFalse(
                    LocalFileIndexer.looksLikeText(prefix: prefix, isTruncated: false),
                    "an untruncated file ending mid-scalar is not UTF-8"
                )
            }
        }
    }

    func testExtensionlessFilesWithAFourByteScalarAcrossTheSniffBoundaryAreIndexed() throws {
        let root = try makeIndexerDirectory()
        // The sniff reads 8,192 bytes, which ends after the emoji's second byte.
        // The padding is ordinary lines, so the minified-text rule leaves it alone.
        let padding = String(repeating: String(repeating: "a", count: 99) + "\n", count: 81)
            + String(repeating: "a", count: 90)
        XCTAssertEqual(padding.utf8.count, 8_190)
        let text = padding + "😀 RUNBOOK-MARKER deploy steps"
        try write(text, to: root.appendingPathComponent("RUNBOOK"))

        let result = try LocalFileIndexer.scan(rootURL: root, connectorID: UUID(), sourceLabel: "Folder: Work")

        XCTAssertEqual(result.changedDocuments.count, 1)
        XCTAssertTrue(result.changedDocuments[0].text.contains("RUNBOOK-MARKER"))
    }

    func testAnUnreadableSubfolderHoldingIndexedFilesFailsTheScanInsteadOfDroppingThem() throws {
        let root = try makeIndexerDirectory()
        try write("alpha", to: root.appendingPathComponent("plans/alpha.md"))
        try write("beta", to: root.appendingPathComponent("archive/beta.md"))
        let initial = try LocalFileIndexer.scan(rootURL: root, connectorID: UUID(), sourceLabel: "Folder: Work")
        XCTAssertEqual(initial.changedDocuments.count, 2)

        let archive = root.appendingPathComponent("archive")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: archive.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: archive.path) }

        XCTAssertThrowsError(try LocalFileIndexer.scan(
            rootURL: root,
            connectorID: UUID(),
            sourceLabel: "Folder: Work",
            knownFingerprints: initial.fingerprints
        )) { error in
            XCTAssertEqual(error as? ConnectorError, .permissionDenied(LocalFolderAccess.permissionMessage))
        }
    }

    func testAnUnreadableSubfolderTheIndexNeverHeldIsSkipped() throws {
        let root = try makeIndexerDirectory()
        try write("alpha", to: root.appendingPathComponent("plans/alpha.md"))
        try write("secret", to: root.appendingPathComponent("private/secret.md"))
        let privateFolder = root.appendingPathComponent("private")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: privateFolder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: privateFolder.path) }

        let result = try LocalFileIndexer.scan(rootURL: root, connectorID: UUID(), sourceLabel: "Folder: Work")

        XCTAssertEqual(result.fingerprints.keys.map { URL(fileURLWithPath: $0).lastPathComponent }, ["alpha.md"])
    }

    func testAnIndexedFileThatCannotBeReadFailsTheScanWhileADeletedOneIsDropped() throws {
        let root = try makeIndexerDirectory()
        let kept = root.appendingPathComponent("kept.md")
        let deleted = root.appendingPathComponent("deleted.md")
        try write("kept", to: kept)
        try write("deleted", to: deleted)
        let initial = try LocalFileIndexer.scan(rootURL: root, connectorID: UUID(), sourceLabel: "Folder: Work")

        // Changed, so the scan must read it, and unreadable.
        try write("kept, revised", to: kept)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: kept.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: kept.path) }
        XCTAssertThrowsError(try LocalFileIndexer.scan(
            rootURL: root,
            connectorID: UUID(),
            sourceLabel: "Folder: Work",
            knownFingerprints: initial.fingerprints
        )) { error in
            XCTAssertEqual(error as? ConnectorError, .permissionDenied(LocalFolderAccess.permissionMessage))
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: kept.path)

        try FileManager.default.removeItem(at: deleted)
        let afterDeletion = try LocalFileIndexer.scan(
            rootURL: root,
            connectorID: UUID(),
            sourceLabel: "Folder: Work",
            knownFingerprints: initial.fingerprints
        )
        XCTAssertEqual(afterDeletion.fingerprints.keys.map { URL(fileURLWithPath: $0).lastPathComponent }, ["kept.md"])
    }

    func testAFolderThatDisappearsDuringTheScanFailsInsteadOfLookingEmpty() throws {
        let root = try makeIndexerDirectory()
        for index in 0..<5 {
            try write("note \(index)", to: root.appendingPathComponent("note-\(index).md"))
        }
        let initial = try LocalFileIndexer.scan(rootURL: root, connectorID: UUID(), sourceLabel: "Folder: Work")
        // The volume goes away after the files were listed, before any is read.
        let heartbeat = SyncHeartbeat { progress in
            if progress?.activity == "Reading files", progress?.completed == 0 {
                try? FileManager.default.removeItem(at: root)
            }
        }

        XCTAssertThrowsError(try SyncHeartbeat.$current.withValue(heartbeat) {
            try LocalFileIndexer.scan(
                rootURL: root,
                connectorID: UUID(),
                sourceLabel: "Folder: Work",
                knownFingerprints: initial.fingerprints
            )
        }) { error in
            XCTAssertEqual(error as? ConnectorError, .sourceUnavailable("The selected folder could not be read."))
        }
    }

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(text.utf8).write(to: url)
    }

    private func makeIndexerDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalFileIndexerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}

private final class ObservedBeats: @unchecked Sendable {
    private let lock = NSLock()
    private var beats: [SyncProgress] = []

    func record(_ progress: SyncProgress) {
        lock.withLock { beats.append(progress) }
    }

    func completedValues(activity: String) -> [Int] {
        lock.withLock { beats.filter { $0.activity == activity }.map(\.completed) }
    }

    func maximumCompleted(activity: String) -> Int? {
        completedValues(activity: activity).max()
    }

    func total(activity: String) -> Int? {
        lock.withLock { beats.last { $0.activity == activity }?.total }
    }
}

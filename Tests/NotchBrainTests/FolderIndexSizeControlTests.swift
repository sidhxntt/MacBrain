import Foundation
import os
import Testing
@testable import NotchBrain

/// Folder rules: what a scan leaves out of the index, by name, size and
/// content, and how much of a long file it keeps. Synthetic files only.
struct FolderIndexingRulesTests {
    @Test
    func lockFilesAreLeftOutByNameAndCounted() throws {
        let rules = FolderIndexingRules.standard
        for name in [
            "package-lock.json", "yarn.lock", "pnpm-lock.yaml", "Podfile.lock", "Cargo.lock",
            "poetry.lock", "Gemfile.lock", "composer.lock", "flake.lock"
        ] {
            #expect(rules.exclusion(forFileNamed: name, byteCount: 10, extensionName: (name as NSString).pathExtension) == .lockFile, "\(name)")
        }
        #expect(rules.exclusion(forFileNamed: "package.json", byteCount: 10, extensionName: "") == nil)
        #expect(rules.exclusion(forFileNamed: "locksmith.md", byteCount: 10, extensionName: "") == nil)

        let fixture = try ScanFixture()
        try fixture.write("{\"lockfileVersion\": 3}", to: "web/package-lock.json")
        try fixture.write("lockfileVersion: 9", to: "web/pnpm-lock.yaml")
        try fixture.write("{\"name\": \"web\"}", to: "web/package.json")
        let result = try fixture.scan()

        #expect(fixture.indexedPaths(result) == ["web/package.json"])
        #expect(result.exclusions[.lockFile] == 2)
        #expect(result.fingerprints.keys.allSatisfy { !$0.contains("lock") })
    }

    @Test
    func minifiedBundledAndSourceMapFilesAreLeftOutByName() throws {
        let rules = FolderIndexingRules.standard
        for name in ["app.min.js", "site.MIN.css", "app.js.map", "vendor.bundle.js", "742.chunk.js"] {
            #expect(rules.exclusion(forFileNamed: name, byteCount: 10, extensionName: (name as NSString).pathExtension) == .generatedFile, "\(name)")
        }
        let fixture = try ScanFixture()
        try fixture.write("let a = 1\n", to: "static/app.min.js")
        try fixture.write("a{}\n", to: "static/site.min.css")
        try fixture.write("let b = 2\n", to: "static/vendor.bundle.js")
        try fixture.write("let c = 3\n", to: "static/742.chunk.js")
        try fixture.write("export const app = 1\n", to: "src/app.js")
        let result = try fixture.scan()

        #expect(fixture.indexedPaths(result) == ["src/app.js"])
        #expect(result.exclusions[.generatedFile] == 4)
    }

    @Test
    func generatedAndDeploymentOutputDirectoriesAreSkippedAtAnyDepth() throws {
        let fixture = try ScanFixture()
        let names = ["__generated__", ".svelte-kit", ".parcel-cache", ".expo", ".output", ".vercel", ".netlify"]
        for name in names {
            try fixture.write("export const excluded = 1\n", to: "\(name)/module.ts")
            try fixture.write("export const excluded = 2\n", to: "apps/web/\(name)/nested/module.ts")
        }
        try fixture.write("export const kept = 1\n", to: "apps/web/page.ts")
        try fixture.write("kept\n", to: "outbox/notes.md")
        let result = try fixture.scan()

        #expect(fixture.indexedPaths(result) == ["apps/web/page.ts", "outbox/notes.md"])
        #expect(result.exclusions[.excludedFolder] == names.count * 2)
    }

    @Test
    func outAndGeneratedAreSkippedOnlyNextToABuildMarker() throws {
        let fixture = try ScanFixture()
        // Projects: the folders are build output.
        try fixture.write("{\"name\": \"web\"}", to: "web/package.json")
        try fixture.write("export const built = 1\n", to: "web/out/index.js")
        try fixture.write("// swift-tools-version:6.0\n", to: "Tool/Package.swift")
        try fixture.write("let generated = 1\n", to: "Tool/generated/Api.swift")
        try fixture.write("<Project />\n", to: "Service/Service.csproj")
        try fixture.write("let built = 1\n", to: "Service/out/Program.cs")
        try fixture.write("export default {}\n", to: "site/vite.config.ts")
        try fixture.write("export const built = 2\n", to: "site/out/main.js")
        // Not projects: ordinary folders that happen to be called so.
        try fixture.write("Tax return notes\n", to: "Paperwork/out/2025.md")
        try fixture.write("Ideas generated in the workshop\n", to: "Workshop/generated/ideas.md")
        let result = try fixture.scan()

        #expect(fixture.indexedPaths(result) == [
            "Paperwork/out/2025.md", "Tool/Package.swift",
            "Workshop/generated/ideas.md", "site/vite.config.ts", "web/package.json"
        ])
        #expect(result.exclusions[.excludedFolder] == 4)
    }

    @Test
    func dataDumpsAreLeftOutOnlyAboveTheirSizeLimit() throws {
        let rules = FolderIndexingRules.standard
        for name in ["export.csv", "export.tsv", "events.jsonl", "events.ndjson", "table.parquet", "app.sqlite", "app.sqlite3", "cache.db"] {
            #expect(rules.exclusion(forFileNamed: name, byteCount: 300 * 1_024, extensionName: (name as NSString).pathExtension) == .dataDump, "\(name)")
            #expect(rules.exclusion(forFileNamed: name, byteCount: 200 * 1_024, extensionName: (name as NSString).pathExtension) == nil, "\(name)")
        }
        #expect(rules.exclusion(forFileNamed: "data.json", byteCount: 600 * 1_024, extensionName: "json") == .dataDump)
        #expect(rules.exclusion(forFileNamed: "data.json", byteCount: 400 * 1_024, extensionName: "json") == nil)

        let fixture = try ScanFixture()
        try fixture.write(Self.prettyJSON(bytes: 600 * 1_024), to: "fixtures/large.json")
        try fixture.write(Self.prettyJSON(bytes: 100 * 1_024), to: "fixtures/small.json")
        let result = try fixture.scan()

        #expect(fixture.indexedPaths(result) == ["fixtures/small.json"])
        #expect(result.exclusions[.dataDump] == 1)
    }

    @Test
    func codeAboveOneMebibyteIsLeftOutWhileDocumentsKeepTheTenMebibyteLimit() throws {
        let rules = FolderIndexingRules.standard
        #expect(rules.exclusion(forFileNamed: "big.swift", byteCount: 1_024 * 1_024 + 1, extensionName: "swift") == .tooLarge)
        #expect(rules.exclusion(forFileNamed: "big.swift", byteCount: 1_024 * 1_024, extensionName: "swift") == nil)
        for name in ["manual.pdf", "book.md", "notes.markdown", "transcript.txt"] {
            let ext = (name as NSString).pathExtension
            #expect(rules.exclusion(forFileNamed: name, byteCount: 5 * 1_024 * 1_024, extensionName: ext) == nil, "\(name)")
            #expect(rules.exclusion(forFileNamed: name, byteCount: 10 * 1_024 * 1_024 + 1, extensionName: ext) == .tooLarge, "\(name)")
        }
        #expect(rules.chunkLimit(extensionName: "md") == 1_000)
        #expect(rules.chunkLimit(extensionName: "pdf") == 1_000)
        #expect(rules.chunkLimit(extensionName: "swift") == 200)

        let fixture = try ScanFixture()
        try fixture.write(Self.codeLines(bytes: 1_200 * 1_024), to: "src/Huge.swift")
        try fixture.write(Self.codeLines(bytes: 20 * 1_024), to: "src/Small.swift")
        try fixture.write(Self.prose(bytes: 1_500 * 1_024), to: "notes/Journal.md")
        let result = try fixture.scan()

        #expect(fixture.indexedPaths(result) == ["notes/Journal.md", "src/Small.swift"])
        #expect(result.exclusions[.tooLarge] == 1)
        // Too large is reported apart from low-value files.
        #expect(result.exclusions.skippedFileCount == 0)
        #expect(result.exclusions.summary?.contains("1 file too large to index") == true)
    }

    @Test
    func textWithVeryLongLinesIsLeftOutAsMinifiedButShortFilesAndProseAreKept() throws {
        let fixture = try ScanFixture()
        // 10 KiB on one line: minified output.
        try fixture.write(String(repeating: "var a=1;", count: 1_280), to: "web/app.js")
        // Short single-line files are not judged.
        try fixture.write("export default 42", to: "web/answer.js")
        // Prose with one long paragraph per line is kept.
        let paragraph = String(repeating: "The launch plan covers every team in detail. ", count: 30)
        try fixture.write(Array(repeating: paragraph, count: 6).joined(separator: "\n\n"), to: "notes/plan.md")
        try fixture.write(Array(repeating: paragraph, count: 6).joined(separator: "\n"), to: "notes/plan.txt")
        let result = try fixture.scan()

        #expect(fixture.indexedPaths(result) == ["notes/plan.md", "notes/plan.txt", "web/answer.js"])
        #expect(result.exclusions[.minifiedText] == 1)
        #expect(FolderIndexingRules.standard.exclusion(
            forText: Data(("/*! license */\n" + String(repeating: "var a=1;", count: 6_000) + "\n//# sourceMappingURL=app.js.map\n").utf8),
            extensionName: "js"
        ) == .minifiedText)
        // Remembered, with no documents, so it is not read again until it changes.
        let key = fixture.root.appendingPathComponent("web/app.js").standardizedFileURL.path
        #expect(result.fingerprints[key]?.documentExternalIDs == [])
        #expect(result.fingerprints[key]?.scanNote == FolderScanExclusionReason.minifiedText.rawValue)
    }

    @Test
    func codeWithOneLargeLiteralAmongOrdinaryLinesIsKept() throws {
        // 100 ordinary lines and one 50 KB literal: the mean line is over 500
        // characters, but the file is source code.
        let lines = (0..<100).map { "    let value\($0) = compute(\($0)) // LITERAL-HOST-MARKER" }
        let literal = "let fixture = \"" + String(repeating: "QUJDRA", count: 8_500) + "\""
        let text = (lines.prefix(50) + [literal] + lines.suffix(50)).joined(separator: "\n")
        #expect(FolderIndexingRules.standard.exclusion(forText: Data(text.utf8), extensionName: "swift") == nil)

        let fixture = try ScanFixture()
        try fixture.write(text, to: "Tests/Fixtures.swift")
        try fixture.write(String(repeating: "var a=1;", count: 6_000), to: "web/bundle.js")
        let result = try fixture.scan()
        #expect(fixture.indexedPaths(result) == ["Tests/Fixtures.swift"])
        #expect(result.exclusions[.minifiedText] == 1)
    }

    @Test
    func aFileLeftOutForItsContentIsCountedAgainWithoutBeingReadAgain() throws {
        let fixture = try ScanFixture()
        try fixture.write(String(repeating: "var a=1;", count: 1_280), to: "web/app.js")
        try fixture.write("export const kept = 1\n", to: "web/kept.js")
        let first = try fixture.scan()
        #expect(first.exclusions[.minifiedText] == 1)

        // Reading the file now would fail the scan; trusting its fingerprint does not.
        let url = fixture.root.appendingPathComponent("web/app.js")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
        let second = try fixture.scan(knownFingerprints: first.fingerprints)

        #expect(second.changedDocuments.isEmpty)
        #expect(second.exclusions[.minifiedText] == 1)
        #expect(second.fingerprints == first.fingerprints)
    }

    @Test
    func aLongFileIsIndexedUpToTheChunkCapAndCounted() throws {
        let fixture = try ScanFixture()
        let paragraphs = (0..<900).map { "Section \($0) explains one more step of the long runbook in plain words." }
        let text = paragraphs.joined(separator: "\n\n") + "\n\nTAIL-MARKER only in the tail"
        try fixture.write(text, to: "docs/runbook.md")
        try fixture.write("# Short\nShort note.", to: "docs/short.md")
        var rules = FolderIndexingRules.standard
        rules.maximumChunksPerDocument = 20
        let result = try fixture.scan(rules: rules)

        let runbook = try #require(result.changedDocuments.first { $0.metadata["relativePath"] == "docs/runbook.md" })
        let chunks = DocumentChunker().chunks(for: StoredDocument(
            sourceID: runbook.connectorID, externalID: runbook.externalID, title: runbook.title,
            text: runbook.text, sourceLabel: runbook.sourceLabel, metadata: runbook.metadata
        ))
        #expect(chunks.count == 20)
        #expect(text.hasPrefix(runbook.text))
        #expect(runbook.metadata["truncated"] == "true")
        #expect(runbook.title.hasSuffix(LocalFileIndexer.indexedInPartTitleSuffix))
        #expect(result.changedDocuments.first { $0.metadata["relativePath"] == "docs/short.md" }?.metadata["truncated"] == nil)
        #expect(!runbook.text.contains("TAIL-MARKER"))
        #expect(result.changedDocuments.first { $0.metadata["relativePath"] == "docs/short.md" }?.text == "# Short\nShort note.")
        #expect(result.exclusions[.truncatedFile] == 1)
        let key = fixture.root.appendingPathComponent("docs/runbook.md").standardizedFileURL.path
        #expect(result.fingerprints[key]?.scanNote == FolderScanExclusionReason.truncatedFile.rawValue)
        #expect(result.fingerprints[key]?.documentExternalIDs == [key])
        // The standard caps: 200 chunks for code, 1,000 for documents.
        #expect(FolderIndexingRules.standard.maximumChunksPerFile == 200)
        #expect(FolderIndexingRules.standard.maximumChunksPerDocument == 1_000)
    }

    @Test
    func aPDFIsCappedAcrossItsPagesAndKeepsItsLeadingPages() throws {
        let url = URL(fileURLWithPath: "/tmp/notchbrain-cap/manual.pdf")
        let page = (0..<12).map { "Page paragraph \($0) of the manual, with enough words to fill a passage nicely." }
            .joined(separator: "\n\n")
        let pages = LocalFileIndexer.pdfDocuments(
            pageTexts: Array(repeating: page, count: 30),
            url: url, relativePath: "manual.pdf", connectorID: UUID(), sourceLabel: "Folder: Work",
            createdAt: nil, modifiedAt: nil
        )
        let chunker = DocumentChunker()
        func chunkCount(_ document: ConnectorDocument) -> Int {
            chunker.chunks(for: StoredDocument(
                sourceID: document.connectorID, externalID: document.externalID, title: document.title,
                text: document.text, sourceLabel: document.sourceLabel, metadata: document.metadata
            )).count
        }
        let perPage = chunkCount(pages[0])
        #expect(perPage >= 1)

        let capped = LocalFileIndexer.capChunks(of: pages, limit: perPage * 3 + 1)
        #expect(capped.truncated)
        #expect(capped.documents.map(\.externalID) == pages.prefix(4).map(\.externalID))
        #expect(capped.documents.allSatisfy { $0.metadata["truncated"] == "true" && $0.title.hasSuffix(LocalFileIndexer.indexedInPartTitleSuffix) })
        #expect(capped.documents.reduce(0) { $0 + chunkCount($1) } == perPage * 3 + 1)

        let whole = LocalFileIndexer.capChunks(of: pages, limit: perPage * 30)
        #expect(!whole.truncated)
        #expect(whole.documents == pages)
    }

    @Test
    func userExclusionsAcceptFileNamePatterns() throws {
        let fixture = try ScanFixture()
        try fixture.write("generated\n", to: "Sources/Model.generated.swift")
        try fixture.write("generated\n", to: "Sources/Deep/Api.generated.swift")
        try fixture.write("kept\n", to: "Sources/Model.swift")
        try fixture.write("kept\n", to: "archive/old.md")
        let result = try fixture.scan(excludedRelativePaths: ["*.generated.swift", "archive"])

        #expect(fixture.indexedPaths(result) == ["Sources/Model.swift"])
    }

    @Test
    func aUserExclusionWithPatternCharactersStillMatchesItsOwnFolderLiterally() throws {
        let fixture = try ScanFixture()
        try fixture.write("PRIVATE-MARKER tax 2019\n", to: "Archive [2019]/taxes.md")
        try fixture.write("PRIVATE-MARKER draft\n", to: "Drafts*/plan.md")
        try fixture.write("PRIVATE-MARKER what\n", to: "Why?/notes.md")
        try fixture.write("kept\n", to: "Archive 2020/notes.md")
        let result = try fixture.scan(excludedRelativePaths: ["Archive [2019]", "Drafts*", "Why?"])

        #expect(fixture.indexedPaths(result) == ["Archive 2020/notes.md"])
    }

    @Test
    func countsAreReportedByReasonForTheLogAndTheSourceCard() {
        var exclusions = FolderScanExclusions()
        exclusions.add(.lockFile, count: 2)
        exclusions.add(.minifiedText)
        exclusions.add(.excludedFolder, count: 3)
        exclusions.add(.truncatedFile)

        #expect(exclusions.skippedFileCount == 3)
        #expect(exclusions.logDescription == "excluded_folders 3, lock_files 2, generated_files 0, data_dumps 0, too_large 0, minified 1, duplicate_worktrees 0, git_ignored 0, truncated 1")
        #expect(exclusions.summary == "3 low-value files skipped · 3 dependency, build or tool folders skipped · 1 long file indexed in part")
        #expect(FolderScanExclusions().summary == nil)
    }

    static func prettyJSON(bytes: Int) -> String {
        var lines = ["["]
        var size = 2
        var index = 0
        while size < bytes {
            let line = "  {\"id\": \(index), \"name\": \"item \(index)\", \"enabled\": true},"
            lines.append(line)
            size += line.utf8.count + 1
            index += 1
        }
        lines.append("  {}\n]")
        return lines.joined(separator: "\n")
    }

    static func prose(bytes: Int) -> String {
        var paragraphs: [String] = []
        var size = 0
        var index = 0
        while size < bytes {
            let paragraph = "Entry \(index): the day went well and the plan for the next week is written down here."
            paragraphs.append(paragraph)
            size += paragraph.utf8.count + 2
            index += 1
        }
        return paragraphs.joined(separator: "\n\n")
    }

    static func codeLines(bytes: Int) -> String {
        var lines: [String] = []
        var size = 0
        var index = 0
        while size < bytes {
            let line = "let value\(index) = compute(\(index)) // step \(index) of the pipeline"
            lines.append(line)
            size += line.utf8.count + 1
            index += 1
        }
        return lines.joined(separator: "\n")
    }
}

/// Rule changes reach the index through the normal paths: a name rule changes
/// which files the scan fingerprints, a content rule makes the next sync read
/// every file again. Either way the verified commit removes what is now out.
struct FolderIndexingRuleChangeTests {
    @Test
    func filesANewNameRuleLeavesOutAreRemovedThroughTheVerifiedCommit() async throws {
        let fixture = try FolderSourceFixture()
        try fixture.write("{\"LOCK-MARKER\": true}", to: "web/package-lock.json")
        try fixture.write("export const GENERATED_MARKER = 1\n", to: "web/generated/api.ts")
        try fixture.write("{}", to: "web/tsconfig.json")
        try fixture.write("KEPT-MARKER launch plan", to: "plan.md")
        var legacyRules = FolderIndexingRules.standard
        legacyRules.fileNameRules.removeAll { $0.reason == .lockFile }
        legacyRules.buildOutputDirectoryNames.remove("generated")
        #expect(legacyRules.contentRulesVersion == FolderIndexingRules.standard.contentRulesVersion)

        let jobs = fixture.jobs(limit: 100)
        let legacy = fixture.coordinator(rules: legacyRules, indexingJobs: jobs)
        let record = try await legacy.create(kind: .folder, displayName: "Work", configuration: .init(localPath: fixture.root.path))
        _ = try await legacy.sync(id: record.id)
        _ = try await legacy.sync(id: record.id)
        let legacyHealth = try #require(await fixture.repository.verifiedIndexHealth(for: record.id))
        #expect(legacyHealth.documentCount == 4)
        #expect(try await fixture.database.searchChunks(matching: "LOCK-MARKER").count == 1)
        await jobs.processPending(using: OrderRecordingProvider(), embeddingModel: FolderEmbeddingBudgetTests.model)
        #expect(try await fixture.coverage(record.id)?.embeddedChunkCount == 4)

        let current = fixture.coordinator(rules: .standard, indexingJobs: jobs)
        let refreshed = try await current.sync(id: record.id)
        let health = try #require(await fixture.repository.verifiedIndexHealth(for: record.id))

        #expect(refreshed.documentCount == 2)
        #expect(health.documentCount == 2)
        #expect(try #require(health.lastVerifiedAt) > (try #require(legacyHealth.lastVerifiedAt)))
        #expect(try await fixture.database.searchChunks(matching: "LOCK-MARKER").isEmpty)
        #expect(try await fixture.database.searchChunks(matching: "GENERATED_MARKER").isEmpty)
        #expect(try await fixture.database.searchChunks(matching: "KEPT-MARKER").count == 1)
        #expect(refreshed.configuration.fileFingerprints.keys.allSatisfy { !$0.contains("lock") && !$0.contains("/generated/") })
        #expect(refreshed.scanExclusions?[.lockFile] == 1)
        #expect(refreshed.scanExclusions?[.excludedFolder] == 1)
        // Their vectors went with them: only the kept document still has one.
        let coverage = try #require(try await fixture.coverage(record.id))
        #expect(coverage.liveChunkCount == 2)
        #expect(coverage.embeddedChunkCount == 2)
        #expect(try fixture.count("SELECT COUNT(*) FROM embeddings") == 2)
        let vectors = try await fixture.database.nearestChunkMatches(
            to: [0.6, 0.8], indexIdentifier: fixture.identifier, limit: 10, sourceIDs: [record.id]
        )
        #expect(Set(vectors.matches.map { fixture.marker(in: $0.chunk.text) }) == ["KEPT-MARKER", "{}"])
    }

    @Test
    func aContentRuleChangeRereadsUnchangedFilesAndRemovesWhatTheyNowLeaveOut() async throws {
        let fixture = try FolderSourceFixture()
        try fixture.write("var MINIFIED_MARKER=1;" + String(repeating: "var a=1;", count: 1_280), to: "web/app.js")
        try fixture.write("KEPT-MARKER launch plan", to: "plan.md")
        var lenientRules = FolderIndexingRules.standard
        lenientRules.minifiedLongLineShare = 2
        #expect(lenientRules.contentRulesVersion != FolderIndexingRules.standard.contentRulesVersion)

        let lenient = fixture.coordinator(rules: lenientRules)
        let record = try await lenient.create(kind: .folder, displayName: "Work", configuration: .init(localPath: fixture.root.path))
        let indexed = try await lenient.sync(id: record.id)
        #expect(indexed.documentCount == 2)
        #expect(indexed.configuration.indexingRulesVersion == lenientRules.contentRulesVersion)
        #expect(try await fixture.database.searchChunks(matching: "MINIFIED_MARKER").count == 1)

        // Nothing changed on disk; only the content rules did.
        let current = fixture.coordinator(rules: .standard)
        let refreshed = try await current.sync(id: record.id)

        #expect(refreshed.documentCount == 1)
        #expect(refreshed.configuration.indexingRulesVersion == FolderIndexingRules.standard.contentRulesVersion)
        #expect(refreshed.scanExclusions?[.minifiedText] == 1)
        #expect(try await fixture.database.searchChunks(matching: "MINIFIED_MARKER").isEmpty)
        #expect(try await fixture.database.searchChunks(matching: "KEPT-MARKER").count == 1)

        // Under the same rules, the next refresh takes the unchanged shortcut
        // and still reports the count.
        let verified = try #require(await fixture.repository.verifiedIndexHealth(for: record.id))
        let again = try await current.sync(id: record.id)
        #expect(await fixture.repository.verifiedIndexHealth(for: record.id)?.lastVerifiedAt == verified.lastVerifiedAt)
        #expect(again.scanExclusions?[.minifiedText] == 1)
        #expect(try await fixture.database.connectorRecord(id: record.id)?.scanExclusions?[.minifiedText] == 1)
    }

    @Test
    func aSourceIndexedBeforeTheRulesExistedIsReadAgainInFull() async throws {
        let fixture = try FolderSourceFixture()
        try fixture.write("var MINIFIED_MARKER=1;" + String(repeating: "var a=1;", count: 1_280), to: "web/app.js")
        try fixture.write("KEPT-MARKER launch plan", to: "plan.md")
        var lenientRules = FolderIndexingRules.standard
        lenientRules.minifiedLongLineShare = 2
        let lenient = fixture.coordinator(rules: lenientRules)
        let record = try await lenient.create(kind: .folder, displayName: "Work", configuration: .init(localPath: fixture.root.path))
        _ = try await lenient.sync(id: record.id)
        // As an earlier build left it: fingerprints, and no rules version.
        var legacy = try #require(await fixture.repository.record(id: record.id))
        legacy.configuration.indexingRulesVersion = nil
        try await fixture.repository.save(legacy)

        let refreshed = try await fixture.coordinator(rules: .standard).sync(id: record.id)

        #expect(refreshed.documentCount == 1)
        #expect(try await fixture.database.searchChunks(matching: "MINIFIED_MARKER").isEmpty)
    }
}

/// A folder's chunks are embedded in priority order, up to a budget. The rest
/// stay keyword-searchable, and the backfill does not keep asking for them.
struct FolderEmbeddingBudgetTests {
    static let model = "test-embed"

    @Test
    func documentationAndProseRankBeforeCodeBeforeEverythingElseNewestFirst() {
        #expect(EmbeddingPriority.tier(forRelativePath: "README") == .documentation)
        #expect(EmbeddingPriority.tier(forRelativePath: "readme.rst") == .documentation)
        #expect(EmbeddingPriority.tier(forRelativePath: "notes/plan.md") == .documentation)
        #expect(EmbeddingPriority.tier(forRelativePath: "docs/conf.py") == .documentation)
        #expect(EmbeddingPriority.tier(forRelativePath: "manual.pdf") == .documentation)
        #expect(EmbeddingPriority.tier(forRelativePath: "src/App.swift") == .sourceCode)
        #expect(EmbeddingPriority.tier(forRelativePath: "scripts/deploy.sh") == .sourceCode)
        #expect(EmbeddingPriority.tier(forRelativePath: "config.yaml") == .other)
        #expect(EmbeddingPriority.tier(forRelativePath: "Dockerfile") == .other)

        let old = Date(timeIntervalSince1970: 1_500_000_000)
        let new = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(EmbeddingPriority.key(relativePath: "a.swift", modifiedAt: new) < EmbeddingPriority.key(relativePath: "b.swift", modifiedAt: old))
        #expect(EmbeddingPriority.key(relativePath: "old.md", modifiedAt: old) < EmbeddingPriority.key(relativePath: "new.swift", modifiedAt: new))
        #expect(EmbeddingPriority.key(relativePath: "b.swift", modifiedAt: old) < EmbeddingPriority.key(relativePath: "b.swift", modifiedAt: nil))
    }

    @Test
    func theTierIsJudgedFromThePathInsideTheFolder() {
        // A folder that itself lives under `docs/` does not make its code documentation.
        let root = "/Users/someone/docs/Work"
        let code = EmbeddingPriority.relativePath(externalID: "\(root)/src/App.swift", rootPath: root)
        #expect(code == "src/App.swift")
        #expect(EmbeddingPriority.tier(forRelativePath: code) == .sourceCode)
        #expect(EmbeddingPriority.relativePath(externalID: "\(root)/manual.pdf#page-2", rootPath: root) == "manual.pdf")
        #expect(EmbeddingPriority.tier(forRelativePath: "/Users/someone/docs/Work/src/App.swift") == .documentation)
    }

    @Test
    func theCapDefaultsTo150000AndCanBeSetInUserDefaults() throws {
        #expect(IndexingJobCoordinator.Configuration().folderEmbeddingChunkLimit == 150_000)
        let suite = "notchbrain-budget-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(IndexingJobCoordinator.Configuration(defaults: defaults).folderEmbeddingChunkLimit == 150_000)
        defaults.set(42, forKey: EmbeddingBudget.folderChunkLimitDefaultsKey)
        #expect(IndexingJobCoordinator.Configuration(defaults: defaults).folderEmbeddingChunkLimit == 42)
    }

    @Test(.timeLimit(.minutes(1)))
    func folderChunksAreEmbeddedInPriorityOrderUpToTheBudget() async throws {
        let fixture = try FolderSourceFixture()
        try fixture.write("README-MARKER how to start", to: "README.md", modified: 2020)
        try fixture.write("GUIDE-MARKER the full guide", to: "docs/guide.md", modified: 2021)
        try fixture.write("let OLD_CODE_MARKER = 1", to: "src/Old.swift", modified: 2019)
        try fixture.write("let NEW_CODE_MARKER = 2", to: "src/New.swift", modified: 2024)
        try fixture.write("CONFIG_MARKER: true", to: "config.yaml", modified: 2025)
        let jobs = fixture.jobs(limit: 4)
        let coordinator = fixture.coordinator(rules: .standard, indexingJobs: jobs)
        let record = try await coordinator.create(kind: .folder, displayName: "Work", configuration: .init(localPath: fixture.root.path))
        _ = try await coordinator.sync(id: record.id)

        let provider = OrderRecordingProvider()
        await jobs.processPending(using: provider, embeddingModel: Self.model)

        #expect(await provider.markers() == ["GUIDE-MARKER", "README-MARKER", "NEW_CODE_MARKER", "OLD_CODE_MARKER"])
        let coverage = try #require(try await fixture.coverage(record.id))
        #expect(coverage.liveChunkCount == 5)
        #expect(coverage.budgetedChunkCount == 4)
        #expect(coverage.embeddedChunkCount == 4)
        #expect(coverage.isLimitedByBudget)
        #expect(coverage.isComplete)
        // The keyword index still has everything.
        #expect(try await fixture.database.searchChunks(matching: "CONFIG_MARKER").count == 1)

        // No backlog: nothing is queued or sent for the chunks beyond the budget.
        #expect(try await fixture.database.queueEmbeddingBackfill(indexIdentifier: fixture.identifier).isEmpty)
        let second = OrderRecordingProvider()
        await jobs.processPending(using: second, embeddingModel: Self.model)
        #expect(await second.markers().isEmpty)
        #expect(try await fixture.database.indexingJobs(sourceID: record.id).allSatisfy { $0.state != .pending && $0.state != .processing })
    }

    @Test(.timeLimit(.minutes(1)))
    func aSmallerBudgetRemovesTheVectorsOfTheLastDocumentsAndALargerOneEmbedsThem() async throws {
        let fixture = try FolderSourceFixture()
        try fixture.write("README-MARKER how to start", to: "README.md", modified: 2020)
        try fixture.write("let OLD_CODE_MARKER = 1", to: "src/Old.swift", modified: 2019)
        try fixture.write("let NEW_CODE_MARKER = 2", to: "src/New.swift", modified: 2024)
        try fixture.write("CONFIG_MARKER: true", to: "config.yaml", modified: 2025)
        let wide = fixture.jobs(limit: 10)
        let coordinator = fixture.coordinator(rules: .standard, indexingJobs: wide)
        let record = try await coordinator.create(kind: .folder, displayName: "Work", configuration: .init(localPath: fixture.root.path))
        _ = try await coordinator.sync(id: record.id)
        await wide.processPending(using: OrderRecordingProvider(), embeddingModel: Self.model)
        let complete = try #require(try await fixture.coverage(record.id))
        #expect(complete.embeddedChunkCount == 4)
        #expect(complete.budgetedChunkCount == nil)

        await fixture.jobs(limit: 2).processPending(using: OrderRecordingProvider(), embeddingModel: Self.model)
        let narrowed = try #require(try await fixture.coverage(record.id))
        #expect(narrowed.budgetedChunkCount == 2)
        #expect(narrowed.embeddedChunkCount == 2)
        let vectors = try await fixture.database.nearestChunkMatches(
            to: [0.6, 0.8], indexIdentifier: fixture.identifier, limit: 10, sourceIDs: [record.id]
        )
        #expect(Set(vectors.matches.map { fixture.marker(in: $0.chunk.text) }) == ["README-MARKER", "NEW_CODE_MARKER"])

        let widened = OrderRecordingProvider()
        await fixture.jobs(limit: 3).processPending(using: widened, embeddingModel: Self.model)
        #expect(await widened.markers() == ["OLD_CODE_MARKER"])
        #expect(try await fixture.coverage(record.id)?.embeddedChunkCount == 3)
    }

    @Test(.timeLimit(.minutes(1)))
    func aFileEditedAfterTheRankingIsRankedAgainBeforeItIsEmbedded() async throws {
        let fixture = try FolderSourceFixture()
        try fixture.write("README-MARKER how to start", to: "README.md", modified: 2020)
        try fixture.write("let OLD_CODE_MARKER = 1", to: "src/Old.swift", modified: 2019)
        try fixture.write("let NEW_CODE_MARKER = 2", to: "src/New.swift", modified: 2024)
        let jobs = fixture.jobs(limit: 2)
        let coordinator = fixture.coordinator(rules: .standard, indexingJobs: jobs)
        let record = try await coordinator.create(kind: .folder, displayName: "Work", configuration: .init(localPath: fixture.root.path))
        _ = try await coordinator.sync(id: record.id)
        let first = OrderRecordingProvider()
        await jobs.processPending(using: first, embeddingModel: Self.model)
        #expect(await first.markers() == ["README-MARKER", "NEW_CODE_MARKER"])

        // The old file becomes the newest code: it moves into the budget and
        // the other code file moves out.
        try fixture.write("let OLD_CODE_MARKER = 3 // edited", to: "src/Old.swift", modified: 2026)
        _ = try await coordinator.sync(id: record.id)
        let second = OrderRecordingProvider()
        await jobs.processPending(using: second, embeddingModel: Self.model)

        #expect(await second.markers() == ["OLD_CODE_MARKER"])
        let coverage = try #require(try await fixture.coverage(record.id))
        #expect(coverage.embeddedChunkCount == 2)
        #expect(coverage.budgetedChunkCount == 2)
    }
}

/// Order ties, a folder under `docs/`, a budget shared by several folders,
/// and a folder that cannot be ranked.
struct FolderEmbeddingBudgetSharingTests {
    @Test(.timeLimit(.minutes(1)))
    func equalPriorityDocumentsAreEmbeddedInPathOrder() async throws {
        let fixture = try FolderSourceFixture()
        for name in ["c", "a", "d", "b"] {
            try fixture.write("\(name.uppercased())-MARKER note", to: "notes/\(name).md", modified: 2024)
        }
        let jobs = fixture.jobs(limit: 100)
        let coordinator = fixture.coordinator(rules: .standard, indexingJobs: jobs)
        let record = try await coordinator.create(kind: .folder, displayName: "Work", configuration: .init(localPath: fixture.root.path))
        _ = try await coordinator.sync(id: record.id)
        let provider = OrderRecordingProvider()
        await jobs.processPending(using: provider, embeddingModel: FolderEmbeddingBudgetTests.model)
        #expect(await provider.markers() == ["A-MARKER", "B-MARKER", "C-MARKER", "D-MARKER"])
    }

    @Test(.timeLimit(.minutes(1)))
    func aFolderInsideADocsDirectoryStillRanksItsCodeAfterItsNotes() async throws {
        let fixture = try FolderSourceFixture(rootName: "docs/Work")
        try fixture.write("let CODE_MARKER = 1", to: "src/New.swift", modified: 2025)
        try fixture.write("CONFIG_MARKER: 1", to: "config.yaml", modified: 2026)
        try fixture.write("NOTE-MARKER plan", to: "plan.md", modified: 2019)
        let jobs = fixture.jobs(limit: 100)
        let coordinator = fixture.coordinator(rules: .standard, indexingJobs: jobs)
        let record = try await coordinator.create(kind: .folder, displayName: "Work", configuration: .init(localPath: fixture.root.path))
        _ = try await coordinator.sync(id: record.id)
        let provider = OrderRecordingProvider()
        await jobs.processPending(using: provider, embeddingModel: FolderEmbeddingBudgetTests.model)
        #expect(await provider.markers() == ["NOTE-MARKER", "CODE_MARKER", "CONFIG_MARKER"])
    }

    @Test(.timeLimit(.minutes(1)))
    func theBudgetIsSharedByAllFolderSourcesInOnePriorityOrder() async throws {
        let fixture = try FolderSourceFixture()
        let second = fixture.root.deletingLastPathComponent().appendingPathComponent("Second", isDirectory: true)
        try fixture.write("FIRST-NOTE-MARKER", to: "notes.md", modified: 2024)
        try fixture.write("let FIRST_CODE_MARKER = 1", to: "First.swift", modified: 2023)
        try fixture.write("SECOND-NOTE-MARKER", to: "../Second/notes.md", modified: 2022)
        try fixture.write("let SECOND_CODE_MARKER = 1", to: "../Second/Second.swift", modified: 2026)
        let jobs = fixture.jobs(limit: 3)
        let coordinator = fixture.coordinator(rules: .standard, indexingJobs: jobs)
        let first = try await coordinator.create(kind: .folder, displayName: "First", configuration: .init(localPath: fixture.root.path))
        let other = try await coordinator.create(kind: .folder, displayName: "Second", configuration: .init(localPath: second.path))
        _ = try await coordinator.sync(id: first.id)
        _ = try await coordinator.sync(id: other.id)

        let provider = OrderRecordingProvider()
        await jobs.processPending(using: provider, embeddingModel: FolderEmbeddingBudgetTests.model)

        // Notes of both folders, then the newest code, three in all.
        #expect(Set(await provider.markers()) == ["FIRST-NOTE-MARKER", "SECOND-NOTE-MARKER", "SECOND_CODE_MARKER"])
        let firstCoverage = try #require(try await fixture.coverage(first.id))
        let secondCoverage = try #require(try await fixture.coverage(other.id))
        #expect(firstCoverage.embeddedChunkCount + secondCoverage.embeddedChunkCount == 3)
        #expect(firstCoverage.isLimitedByBudget)
        #expect(firstCoverage.targetChunkCount == 1)
        #expect(!secondCoverage.isLimitedByBudget)
        #expect(try await fixture.database.queueEmbeddingBackfill(indexIdentifier: fixture.identifier).isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func aFolderThatCannotBeRankedIsNotEmbeddedUncapped() async throws {
        let fixture = try FolderSourceFixture()
        try fixture.write("NOTE-MARKER plan", to: "plan.md")
        let coordinator = fixture.coordinator(rules: .standard)
        let record = try await coordinator.create(kind: .folder, displayName: "Work", configuration: .init(localPath: fixture.root.path))
        _ = try await coordinator.sync(id: record.id)
        // Ranking reads this table; without it ranking fails.
        try fixture.execute("DROP TABLE embedding_priority")
        try await fixture.database.save(job: IndexingJob(sourceID: record.id, kind: .embedding))

        let provider = OrderRecordingProvider()
        await fixture.jobs(limit: 100).processPending(using: provider, embeddingModel: FolderEmbeddingBudgetTests.model)

        #expect(await provider.markers().isEmpty)
        #expect(try await fixture.coverage(record.id)?.embeddedChunkCount == 0)
    }
}

/// Graph extraction works through a large job a page at a time, resumes after
/// the last saved page, and makes way for other index work.
struct GraphExtractionPagingTests {
    @Test(.timeLimit(.minutes(1)))
    func aLargeJobIsExtractedInPagesAndResumesAfterTheLastSavedPage() async throws {
        let fixture = try GraphFixture()
        let sourceID = try await fixture.seedSource(chunkCount: 1_050)
        let chunkIDs = try await fixture.chunkIDs(sourceID)
        try await fixture.database.save(job: IndexingJob(sourceID: sourceID, kind: .graphExtraction, chunkIDs: chunkIDs))
        var configuration = IndexingJobCoordinator.Configuration()
        configuration.graphExtractionPageSize = 100
        // Clock reads: the pass, the job start, then one per saved page.
        // Cancelling on the fourth read is a quit during the second page.
        let clockReads = OSAllocatedUnfairLock(initialState: 0)
        let interrupted = IndexingJobCoordinator(
            database: fixture.database,
            configuration: configuration,
            now: {
                if clockReads.withLock({ $0 += 1; return $0 }) == 4 {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                return .now
            }
        )
        await interrupted.processPending(using: NoEmbeddingProvider(), embeddingModel: "")

        let paused = try #require(try await fixture.graphJobs(sourceID).first)
        #expect(paused.state == .pending)
        #expect(paused.processedChunkCount == 200)
        #expect(try fixture.count("SELECT COUNT(DISTINCT chunk_id) FROM mentions") == 200)

        await IndexingJobCoordinator(database: fixture.database, configuration: configuration)
            .processPending(using: NoEmbeddingProvider(), embeddingModel: "")
        let finished = try #require(try await fixture.graphJobs(sourceID).first)
        #expect(finished.state == .completed)
        #expect(finished.processedChunkCount == 1_050)
        // Every chunk once, the repeated page included; one entity for the
        // repository named in every chunk, not one per page.
        #expect(try fixture.count("SELECT COUNT(DISTINCT chunk_id) FROM mentions") == 1_050)
        #expect(try fixture.count("SELECT COUNT(*) FROM mentions") == 1_050)
        #expect(try fixture.count("SELECT COUNT(*) FROM entities WHERE type = 'repository'") == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func aLargeJobMakesWayForAJobQueuedBehindIt() async throws {
        let fixture = try GraphFixture()
        let large = try await fixture.seedSource(chunkCount: 600)
        let small = try await fixture.seedSource(chunkCount: 5)
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        try await fixture.database.save(job: IndexingJob(
            sourceID: large, kind: .graphExtraction, chunkIDs: try await fixture.chunkIDs(large),
            createdAt: base, updatedAt: base
        ))
        try await fixture.database.save(job: IndexingJob(
            sourceID: small, kind: .graphExtraction, chunkIDs: try await fixture.chunkIDs(small),
            createdAt: base.addingTimeInterval(1), updatedAt: base.addingTimeInterval(1)
        ))
        var configuration = IndexingJobCoordinator.Configuration()
        configuration.graphExtractionPageSize = 100
        configuration.graphPagesBeforeYield = 2
        let tick = OSAllocatedUnfairLock(initialState: 0.0)
        let coordinator = IndexingJobCoordinator(
            database: fixture.database,
            configuration: configuration,
            now: { base.addingTimeInterval(10 + tick.withLock { $0 += 1; return $0 }) }
        )

        await coordinator.processPending(using: NoEmbeddingProvider(), embeddingModel: "")

        let largeJob = try #require(try await fixture.graphJobs(large).first)
        let smallJob = try #require(try await fixture.graphJobs(small).first)
        #expect(largeJob.state == .completed)
        #expect(smallJob.state == .completed)
        #expect(smallJob.updatedAt < largeJob.updatedAt)
        #expect(largeJob.attempts == 1)
        #expect(try fixture.count("SELECT COUNT(DISTINCT chunk_id) FROM mentions") == 605)
    }

    @Test
    func extractingTheSameChunksAgainProducesTheSameIdentifiers() {
        let sourceID = UUID()
        let chunk = StoredChunk(
            documentID: UUID(), sourceID: sourceID,
            text: "# Project: Atlas\nSee github.com/acme/atlas on 2026-01-02. Ada Lovelace and Ada Lovelace works on it.",
            startOffset: 0, endOffset: 10
        )
        let first = DeterministicGraphExtractor().extract(from: [chunk])
        let second = DeterministicGraphExtractor().extract(from: [chunk])
        #expect(!first.entities.isEmpty)
        #expect(Set(first.entities.map(\.id)) == Set(second.entities.map(\.id)))
        #expect(Set(first.mentions.map(\.id)) == Set(second.mentions.map(\.id)))
        #expect(Set(first.relationships.map(\.id)) == Set(second.relationships.map(\.id)))
    }
}

// MARK: - Fixtures

private struct ScanFixture {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchbrain-folder-rules-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func write(_ text: String, to relativePath: String) throws {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func scan(
        rules: FolderIndexingRules = .standard,
        knownFingerprints: [String: FileFingerprint] = [:],
        excludedRelativePaths: [String] = []
    ) throws -> LocalFileIndexer.ScanResult {
        try LocalFileIndexer.scan(
            rootURL: root,
            connectorID: UUID(),
            sourceLabel: "Folder: Work",
            knownFingerprints: knownFingerprints,
            excludedRelativePaths: excludedRelativePaths,
            rules: rules
        )
    }

    func indexedPaths(_ result: LocalFileIndexer.ScanResult) -> [String] {
        result.changedDocuments.compactMap { $0.metadata["relativePath"] }.sorted()
    }
}

private struct FolderSourceFixture {
    let root: URL
    let database: NotchBrainDatabase
    let repository: LocalSourceRepository
    let identifier = EmbeddingIndex.currentIdentifier(embeddingModel: FolderEmbeddingBudgetTests.model)

    let databaseURL: URL

    init(rootName: String = "Work") throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchbrain-folder-size-\(UUID().uuidString)", isDirectory: true)
        root = directory.appendingPathComponent(rootName, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        databaseURL = directory.appendingPathComponent("macbrain.sqlite")
        database = try NotchBrainDatabase(url: databaseURL)
        repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("local-sources.json"),
            database: database
        )
    }

    func coordinator(rules: FolderIndexingRules, indexingJobs: IndexingJobCoordinator? = nil) -> LocalSourceCoordinator {
        LocalSourceCoordinator(repository: repository, indexingJobs: indexingJobs, connectors: [FolderConnector(rules: rules)])
    }

    func jobs(limit: Int) -> IndexingJobCoordinator {
        var configuration = IndexingJobCoordinator.Configuration()
        configuration.embeddingBatchSize = 1
        configuration.folderEmbeddingChunkLimit = limit
        return IndexingJobCoordinator(database: database, configuration: configuration, sleep: { _ in })
    }

    func write(_ text: String, to relativePath: String, modified year: Int? = nil) throws {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        if let year {
            var components = DateComponents()
            components.year = year
            components.month = 6
            components.day = 1
            let date = try #require(Calendar(identifier: .gregorian).date(from: components))
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
    }

    func coverage(_ sourceID: UUID) async throws -> EmbeddingCoverage? {
        try await database.embeddingCoverage(indexIdentifier: identifier)[sourceID]
    }

    func count(_ sql: String) throws -> Int {
        Int(try sqlite(["-readonly", databaseURL.path, sql]).trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
    }

    func execute(_ sql: String) throws {
        _ = try sqlite([databaseURL.path, sql])
    }

    func marker(in text: String) -> String {
        OrderRecordingProvider.marker(in: text) ?? text
    }
}

private func sqlite(_ arguments: [String]) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
    process.arguments = arguments
    let output = Pipe()
    process.standardOutput = output
    try process.run()
    process.waitUntilExit()
    return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
}

private actor EmbeddedInputLog {
    private(set) var inputs: [String] = []
    func add(_ input: [String]) { inputs.append(contentsOf: input) }
}

/// Records what it was asked to embed, in order; every vector is the same.
private struct OrderRecordingProvider: InferenceProvider {
    let log = EmbeddedInputLog()

    static func marker(in text: String) -> String? {
        text.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" && $0 != "-" })
            .map(String.init)
            .first { $0.hasSuffix("MARKER") }
    }

    func markers() async -> [String] {
        await log.inputs.compactMap(Self.marker(in:))
    }

    func status() async -> InferenceProviderStatus { .ready(models: []) }
    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] {
        await log.add(input)
        return input.map { _ in InferenceEmbedding(values: [0.6, 0.8]) }
    }
    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

private struct NoEmbeddingProvider: InferenceProvider {
    func status() async -> InferenceProviderStatus { .ready(models: []) }
    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] { [] }
    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

private struct GraphFixture {
    let databaseURL: URL
    let database: NotchBrainDatabase

    init() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchbrain-graph-paging-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        databaseURL = directory.appendingPathComponent("macbrain.sqlite")
        database = try NotchBrainDatabase(url: databaseURL)
    }

    /// One document whose every chunk names the same repository once.
    func seedSource(chunkCount: Int) async throws -> UUID {
        let sourceID = UUID()
        try await database.save(source: StoredSource(id: sourceID, kind: "folder", displayName: "Graph"))
        let document = StoredDocument(
            sourceID: sourceID, externalID: "/graph/notes.md", title: "Notes", text: "notes", sourceLabel: "Fixture"
        )
        let chunks = (0..<chunkCount).map { index in
            StoredChunk(
                documentID: document.id, sourceID: sourceID,
                text: "passage \(index) mentions github.com/acme/atlas",
                startOffset: index, endOffset: index + 1
            )
        }
        try await database.replace(document: document, chunks: chunks, embeddings: [])
        return sourceID
    }

    func chunkIDs(_ sourceID: UUID) async throws -> [UUID] {
        try await database.chunksMissingEmbedding(sourceID: sourceID, indexIdentifier: "none", limit: 10_000).map(\.chunkID)
    }

    func graphJobs(_ sourceID: UUID) async throws -> [IndexingJob] {
        try await database.indexingJobs(sourceID: sourceID).filter { $0.kind == .graphExtraction }
    }

    func count(_ sql: String) throws -> Int {
        Int(try NotchBrainTests.sqlite(["-readonly", databaseURL.path, sql]).trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
    }

    func sqlite(_ sql: String) throws -> String {
        try NotchBrainTests.sqlite([databaseURL.path, sql])
    }
}

/// A linked Git worktree inside the folder is another copy of a repository
/// the folder already holds, but only when that can be verified.
struct DuplicateWorktreeTests {
    /// A repository at `repo` with a worktree at `worktree`, as `git worktree
    /// add` leaves them: the worktree's `.git` file, the admin directory and
    /// its back-pointer.
    private func makeWorktree(_ fixture: ScanFixture, repo: String, worktree: String, name: String, relative: Bool = false) throws {
        let root = fixture.root.path
        try fixture.write("[core]\n", to: "\(repo)/.git/config")
        try fixture.write("let main = 1\n", to: "\(repo)/Sources/App.swift")
        try fixture.write("let copy = 1\n", to: "\(worktree)/Sources/App.swift")
        let admin = "\(repo)/.git/worktrees/\(name)"
        try fixture.write("\(root)/\(worktree)/.git\n", to: "\(admin)/gitdir")
        if relative {
            let depth = worktree.split(separator: "/").count
            let up = Array(repeating: "..", count: depth).joined(separator: "/")
            try fixture.write("gitdir: \(up)/\(admin)\n", to: "\(worktree)/.git")
        } else {
            try fixture.write("gitdir: \(root)/\(admin)\n", to: "\(worktree)/.git")
        }
    }

    @Test
    func aVerifiedWorktreeOfARepositoryInsideTheFolderIsSkipped() throws {
        let fixture = try ScanFixture()
        try makeWorktree(fixture, repo: "Repo", worktree: "Repo/.claude/worktrees/feature", name: "feature")
        try makeWorktree(fixture, repo: "Repo", worktree: "Repo/.worktrees/fix", name: "fix", relative: true)
        // A submodule is its own content.
        try fixture.write("let module = 1\n", to: "Repo/Packages/Lib/Lib.swift")
        try fixture.write("gitdir: ../../.git/modules/Lib\n", to: "Repo/Packages/Lib/.git")
        // A worktree of a repository outside the folder is the only copy here.
        try fixture.write("let elsewhere = 1\n", to: "Other/Sources/Other.swift")
        try fixture.write("gitdir: /Volumes/Elsewhere/Repo/.git/worktrees/other\n", to: "Other/.git")

        let result = try fixture.scan()

        #expect(fixture.indexedPaths(result) == ["Other/Sources/Other.swift", "Repo/Packages/Lib/Lib.swift", "Repo/Sources/App.swift"])
        #expect(result.exclusions[.duplicateWorktree] == 2)

        var keepAll = FolderIndexingRules.standard
        keepAll.excludesDuplicateGitWorktrees = false
        #expect(fixture.indexedPaths(try fixture.scan(rules: keepAll)).count == 5)
    }

    @Test
    func aWorktreeWhoseMainCheckoutIsGoneIsKept() throws {
        let fixture = try ScanFixture()
        try makeWorktree(fixture, repo: "Repo", worktree: "Agents/feature", name: "feature")
        try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("Repo"))
        let result = try fixture.scan()
        #expect(fixture.indexedPaths(result) == ["Agents/feature/Sources/App.swift"])
        #expect(result.exclusions[.duplicateWorktree] == 0)
    }

    @Test
    func aPrunedOrMismatchedWorktreeIsKept() throws {
        let fixture = try ScanFixture()
        // Admin directory pruned (`git worktree prune`).
        try makeWorktree(fixture, repo: "Repo", worktree: "Agents/pruned", name: "pruned")
        try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("Repo/.git/worktrees/pruned"))
        // Admin directory now belongs to a worktree elsewhere.
        try makeWorktree(fixture, repo: "Repo", worktree: "Agents/moved", name: "moved")
        try fixture.write("/Volumes/Elsewhere/moved/.git\n", to: "Repo/.git/worktrees/moved/gitdir")
        let result = try fixture.scan()
        #expect(fixture.indexedPaths(result) == [
            "Agents/moved/Sources/App.swift", "Agents/pruned/Sources/App.swift", "Repo/Sources/App.swift"
        ])
        #expect(result.exclusions[.duplicateWorktree] == 0)
    }

    @Test
    func aWorktreeIsKeptWhenItsMainCheckoutIsItselfLeftOut() throws {
        let fixture = try ScanFixture()
        // The main repository sits under an excluded directory name ...
        try makeWorktree(fixture, repo: "vendor/Lib", worktree: "Agents/lib", name: "lib")
        // ... or under one of the source's own exclusions.
        try makeWorktree(fixture, repo: "Private/App", worktree: "Agents/app", name: "app")
        let result = try fixture.scan(excludedRelativePaths: ["Private"])
        #expect(fixture.indexedPaths(result) == ["Agents/app/Sources/App.swift", "Agents/lib/Sources/App.swift"])
        #expect(result.exclusions[.duplicateWorktree] == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func aFolderSourceCanChooseToIndexDuplicateWorktrees() async throws {
        let fixture = try FolderSourceFixture()
        try fixture.write("[core]\n", to: "Repo/.git/config")
        try fixture.write("MAIN-MARKER\n", to: "Repo/notes.md")
        try fixture.write("COPY-MARKER\n", to: "Repo/.worktrees/feature/notes.md")
        try fixture.write("\(fixture.root.path)/Repo/.worktrees/feature/.git\n", to: "Repo/.git/worktrees/feature/gitdir")
        try fixture.write("gitdir: \(fixture.root.path)/Repo/.git/worktrees/feature\n", to: "Repo/.worktrees/feature/.git")
        let coordinator = fixture.coordinator(rules: .standard)
        let record = try await coordinator.create(kind: .folder, displayName: "Work", configuration: .init(localPath: fixture.root.path))
        let skipped = try await coordinator.sync(id: record.id)
        #expect(skipped.documentCount == 1)
        #expect(skipped.scanExclusions?[.duplicateWorktree] == 1)
        #expect(!skipped.configuration.includesLinkedWorktrees)

        try await coordinator.setIncludesLinkedWorktrees(true, id: record.id)
        let included = try await coordinator.sync(id: record.id)
        #expect(included.documentCount == 2)
        #expect(try await fixture.database.searchChunks(matching: "COPY-MARKER").count == 1)

        try await coordinator.setIncludesLinkedWorktrees(false, id: record.id)
        let again = try await coordinator.sync(id: record.id)
        #expect(again.documentCount == 1)
        #expect(try await fixture.database.searchChunks(matching: "COPY-MARKER").isEmpty)
    }
}

/// A large graph job makes way for its own source's embedding job, and graph
/// rows saved with random IDs before this change are replaced once.
struct GraphExtractionSchedulingTests {
    @Test(.timeLimit(.minutes(1)))
    func aLargeGraphJobMakesWayForItsOwnSourcesEmbedding() async throws {
        let fixture = try GraphFixture()
        let source = try await fixture.seedSource(chunkCount: 600)
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        try await fixture.database.save(job: IndexingJob(
            sourceID: source, kind: .graphExtraction, chunkIDs: try await fixture.chunkIDs(source),
            createdAt: base, updatedAt: base
        ))
        try await fixture.database.save(job: IndexingJob(
            sourceID: source, kind: .embedding, createdAt: base.addingTimeInterval(1), updatedAt: base.addingTimeInterval(1)
        ))
        var configuration = IndexingJobCoordinator.Configuration()
        configuration.graphExtractionPageSize = 100
        configuration.graphPagesBeforeYield = 1
        configuration.batchesBeforeYield = 1_000
        let tick = OSAllocatedUnfairLock(initialState: 0.0)
        await IndexingJobCoordinator(
            database: fixture.database, configuration: configuration, sleep: { _ in },
            now: { base.addingTimeInterval(10 + tick.withLock { $0 += 1; return $0 }) }
        ).processPending(using: OrderRecordingProvider(), embeddingModel: FolderEmbeddingBudgetTests.model)

        let jobs = try await fixture.database.indexingJobs(sourceID: source)
        let graph = try #require(jobs.first { $0.kind == .graphExtraction })
        let embedding = try #require(jobs.first { $0.kind == .embedding })
        #expect(graph.state == .completed)
        #expect(embedding.state == .completed)
        #expect(embedding.updatedAt < graph.updatedAt)
    }

    @Test(.timeLimit(.minutes(1)))
    func graphRowsWithRandomIdentifiersAreReplacedByMigrationThirty() async throws {
        let fixture = try GraphFixture()
        let source = try await fixture.seedSource(chunkCount: 3)
        let chunks = try await fixture.database.chunks(ids: try await fixture.chunkIDs(source))
        // As an earlier build saved them: random IDs, the same entity twice.
        var legacy = GraphMutation()
        for chunk in chunks.prefix(2) {
            let entity = GraphEntity(sourceID: source, type: .repository, name: "acme/atlas", confidence: 0.98)
            legacy.entities.append(entity)
            legacy.mentions.append(GraphMention(entityID: entity.id, provenanceChunkID: chunk.id, startOffset: 0, endOffset: 4, confidence: 0.98))
        }
        try await fixture.database.save(graph: legacy)
        #expect(try fixture.count("SELECT COUNT(*) FROM entities") == 2)
        // Back to the schema before migration 30, then open it again.
        _ = try fixture.sqlite("DELETE FROM schema_migrations WHERE version = 30; PRAGMA user_version = 29;")
        let reopened = try NotchBrainDatabase(url: fixture.databaseURL)
        try await reopened.migrate()

        #expect(try fixture.count("SELECT COUNT(*) FROM entities") == 0)
        #expect(try fixture.count("SELECT COUNT(*) FROM mentions") == 0)
        let queued = try await reopened.indexingJobs(sourceID: source).filter { $0.kind == .graphExtraction && $0.state == .pending }
        #expect(queued.count == 1)
        #expect(Set(queued[0].chunkIDs) == Set(chunks.map(\.id)))

        await IndexingJobCoordinator(database: reopened).processPending(using: NoEmbeddingProvider(), embeddingModel: "")
        #expect(try fixture.count("SELECT COUNT(*) FROM entities WHERE type = 'repository'") == 1)
        #expect(try fixture.count("SELECT COUNT(*) FROM mentions") == 3)
    }
}

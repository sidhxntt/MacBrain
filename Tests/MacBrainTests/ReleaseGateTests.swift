import Foundation
import Testing
@testable import MacBrain

/// The scripts behind `make gate`, `make install-hooks` and `make release`,
/// over synthetic results and a throwaway repository. A gate that passes
/// when it should not is worse than none.
struct ReleaseGateTests {
    // MARK: Thresholds

    @Test func resultsThatMeetEveryThresholdPass() throws {
        let results = try ResultsDirectory()
        try results.write("20410101-000000-aaaaaaa.json", Self.report())

        let outcome = try results.check()

        #expect(outcome.status == 0, "\(outcome.output)")
        #expect(outcome.output.contains("answerCorrect 50/55"))
    }

    @Test(arguments: [
        (["answerCorrect": ["hits": 46, "total": 55]] as [String: any Sendable], "answerCorrect 46/55 (below 47)"),
        (["leakFailures": 1], "leakFailures 1 (above 0)"),
        (["hitAt6": ["hits": 0, "total": 0]], "hitAt6 0/0 (below 90%)"),
        (["citationSupportedFinal": NSNull()], "citationSupportedFinal missing (not in the results)"),
    ])
    func aMissedThresholdFailsAndIsNamed(change: [String: any Sendable], message: String) throws {
        let results = try ResultsDirectory()
        try results.write("20410101-000000-aaaaaaa.json", Self.report(changing: change))

        let outcome = try results.check()

        #expect(outcome.status == 1)
        #expect(outcome.output.contains(message), "\(outcome.output)")
    }

    @Test func theLatestFullResultDecides() throws {
        let results = try ResultsDirectory()
        try results.write("20410101-000000-aaaaaaa.json", Self.report())
        try results.write("20410102-000000-bbbbbbb.json", Self.report(changing: ["leakFailures": 2]))
        // A later run of a few questions says nothing about the whole set.
        try results.write("20410103-000000-ccccccc.json", Self.report(changing: ["n": 3]))
        // Another kind of result in the same directory.
        try results.write("20410104-000000-ddddddd.json", ["turns": 12])

        let outcome = try results.check()

        #expect(outcome.status == 1)
        #expect(outcome.output.contains("20410102-000000-bbbbbbb.json"))
        #expect(outcome.output.contains("passed over 1 newer result(s)"))
    }

    @Test func noResultFails() throws {
        let outcome = try ResultsDirectory().check()

        #expect(outcome.status == 1)
        #expect(outcome.output.contains("no result to check"))
    }

    @Test func resultsOfOtherCodeWarnAndFailWhenStrict() throws {
        let results = try ResultsDirectory()
        try results.write("20410101-000000-unknown.json", Self.report(revision: "unknown"))

        let lenient = try results.check()
        #expect(lenient.status == 0)
        #expect(lenient.output.contains("WARN  measured on other code"))
        #expect(try results.check("--strict").status == 1)
    }

    /// The thresholds name the metrics as the eval writes them, and hold
    /// nothing from the user's data.
    @Test func theCommittedThresholdsNameMetricsTheEvalWrites() throws {
        struct Thresholds: Decodable {
            struct Suite: Decodable {
                struct Check: Decodable { let metric: String }
                let row: String
                let checks: [Check]
            }
            let suites: [Suite]
        }
        let data = try Data(contentsOf: Self.repositoryRoot.appendingPathComponent("eval/thresholds.json"))
        let suite = try #require(try JSONDecoder().decode(Thresholds.self, from: data).suites.first)
        // `nil` metrics are left out, so none of these may be optional.
        let row = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(EvalSummaryRow(group: EvalSummaryRow.overallGroup, scores: []))
        ) as? [String: Any]

        #expect(suite.row == "summary[group=\(EvalSummaryRow.overallGroup)]")
        #expect(!suite.checks.isEmpty)
        for check in suite.checks {
            #expect(row?[check.metric] != nil, "\(check.metric)")
        }
    }

    // MARK: The hook

    @Test func theHookIsInstalledOnceAndNeverReplacesAnotherOne() throws {
        let repository = try temporaryDirectory()
        let files = FileManager.default
        try files.copyItem(
            at: Self.repositoryRoot.appendingPathComponent("script"),
            to: repository.appendingPathComponent("script")
        )
        #expect(try run("/usr/bin/git", ["init", "-q", repository.path]).status == 0)
        let install = repository.appendingPathComponent("script/install_hooks.sh").path
        let hook = repository.appendingPathComponent(".git/hooks/pre-push")

        // No settings of this Mac's Git (a shared hooks folder) take part.
        let environment = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_SYSTEM": "/dev/null"]
        #expect(try run("/bin/bash", [install], environment: environment).status == 0)
        #expect(files.isExecutableFile(atPath: hook.path))
        #expect(try run("/bin/bash", [install], environment: environment).status == 0, "Installing again updates it.")

        try Data("#!/bin/sh\necho mine\n".utf8).write(to: hook)
        let refused = try run("/bin/bash", [install], environment: environment)
        #expect(refused.status == 1)
        #expect(refused.output.contains("nothing was changed"))
        #expect(try String(contentsOf: hook, encoding: .utf8) == "#!/bin/sh\necho mine\n")
    }

    // MARK: The release

    /// Each stops before the build, and so before anything is signed or sent.
    @Test(arguments: [
        ([:] as [String: String], "set MACBRAIN_RELEASE_IDENTITY"),
        (["MACBRAIN_RELEASE_IDENTITY": "Apple Development: Someone"], "must be a \"Developer ID Application\" identity"),
        (["MACBRAIN_RELEASE_IDENTITY": "Developer ID Application: Nobody (0000000000)"], "no valid identity"),
        (["MACBRAIN_VERSION": "one"], "three numbers"),
    ])
    func aReleaseWithoutItsSettingsIsRefused(settings: [String: String], message: String) throws {
        let environment = ["MACBRAIN_RELEASE_IDENTITY": "", "MACBRAIN_NOTARY_PROFILE": ""].merging(settings) { $1 }
        let script = Self.repositoryRoot.appendingPathComponent("script/release.sh").path

        let outcome = try run("/bin/bash", [script], environment: environment)

        #expect(outcome.status == 1)
        #expect(outcome.output.contains(message), "\(outcome.output)")
        #expect(!outcome.output.contains("==> Building"))
    }

    // MARK: Fixtures

    fileprivate static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// A report shaped as the eval writes it, with made-up numbers above every
    /// threshold.
    private static func report(
        changing change: [String: any Sendable] = [:],
        revision: String = "0000000"
    ) -> [String: Any] {
        var overall: [String: Any] = [
            "group": "overall",
            "n": 55,
            "answerCorrect": ["hits": 50, "total": 55],
            "hitAt6": ["hits": 34, "total": 35],
            "evidenceHit": ["hits": 36, "total": 37],
            "citationSupportedFinal": ["hits": 34, "total": 34],
            "leakFailures": 0,
        ]
        overall.merge(change) { $1 }
        return ["revision": revision, "summary": [["group": "messages", "n": 9, "leakFailures": 9], overall]]
    }
}

private struct ResultsDirectory {
    let url: URL

    init() throws {
        url = try temporaryDirectory()
    }

    func write(_ name: String, _ report: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: report).write(to: url.appendingPathComponent(name))
    }

    func check(_ options: String...) throws -> ScriptOutcome {
        let root = ReleaseGateTests.repositoryRoot
        return try run("/usr/bin/env", [
            "python3", "-I", root.appendingPathComponent("script/check_eval_thresholds.py").path,
            root.appendingPathComponent("eval/thresholds.json").path, url.path,
        ] + options)
    }
}

private struct ScriptOutcome {
    let status: Int32
    let output: String
}

private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("macbrain-gate-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func run(
    _ executable: String,
    _ arguments: [String],
    environment: [String: String] = [:]
) throws -> ScriptOutcome {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return ScriptOutcome(status: process.terminationStatus, output: String(decoding: output, as: UTF8.self))
}

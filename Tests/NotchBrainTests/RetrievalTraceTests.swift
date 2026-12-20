import Foundation
import XCTest
@testable import NotchBrain

final class RetrievalTraceTests: XCTestCase {
    private var directory: URL?

    override func tearDown() {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        directory = nil
        super.tearDown()
    }

    func testTraceReportsRankedCandidatesEvidenceAndCitations() async throws {
        let (repository, notesSourceID) = try await notesRepository()
        let traces = EvalTraceBox()
        let responder = responder(
            repository: repository,
            answer: "The decision owner is Nila Quill. [S1]",
            traces: traces
        )

        let response = try await responder.respond(
            to: "Use my Apple Notes only. Who is the decision owner for AUDITNOTES417?"
        )

        let trace = try XCTUnwrap(traces.last)
        XCTAssertEqual(trace.plan, .evidenceSearch(scope: [.appleNotes]))
        XCTAssertEqual(trace.route, "evidence-search")
        XCTAssertEqual(trace.terminal, "ready")
        XCTAssertEqual(trace.answer, response)
        let top = try XCTUnwrap(trace.candidates.first)
        XCTAssertEqual(top.documentTitle, "Quartz decision")
        XCTAssertEqual(top.connectorKind, "appleNotes")
        XCTAssertEqual(top.sourceID, notesSourceID)
        XCTAssertNotNil(top.documentID)
        XCTAssertLessThanOrEqual(trace.candidates.count, RetrievalTrace.candidateLimit)
        XCTAssertEqual(trace.evidence.map(\.citationID), ["S1"])
        XCTAssertEqual(trace.evidence.first?.item, top, "Evidence resolves to its ranked candidate.")
        XCTAssertEqual(trace.citations, trace.evidence)
    }

    func testTraceMarksRawEvidenceFallbackWhenTheModelOmitsCitations() async throws {
        let (repository, _) = try await notesRepository()
        let traces = EvalTraceBox()
        let responder = responder(repository: repository, answer: "Nila Quill.", traces: traces)

        let response = try await responder.respond(
            to: "Use my Apple Notes only. Who is the decision owner for AUDITNOTES417?"
        )

        let trace = try XCTUnwrap(traces.last)
        XCTAssertEqual(trace.terminal, "citation-fallback")
        XCTAssertEqual(trace.answer, response)
        XCTAssertTrue(response.hasPrefix("Here is the matching local evidence:"))
        XCTAssertEqual(trace.citations.map(\.citationID), ["S1"])
    }

    func testTraceCoversRoutesThatSkipRetrieval() async throws {
        let (repository, _) = try await notesRepository()
        let traces = EvalTraceBox()
        let responder = responder(repository: repository, answer: "unused", traces: traces)

        let response = try await responder.respond(to: "How many notes do I have?")

        let trace = try XCTUnwrap(traces.last)
        XCTAssertEqual(trace.route, "connector-query")
        XCTAssertEqual(trace.terminal, "connector-query")
        XCTAssertEqual(trace.answer, response)
        XCTAssertTrue(trace.candidates.isEmpty)
        XCTAssertTrue(trace.evidence.isEmpty)
    }

    private func responder(
        repository: LocalSourceRepository,
        answer: String,
        traces: EvalTraceBox
    ) -> StreamingChatResponder {
        StreamingChatResponder(
            provider: ScriptedEvalProvider(answers: ["AUDITNOTES417": answer]),
            repository: repository,
            selectedModel: { "qwen3:8b" },
            fallback: LocalMockChatResponder(),
            retrievalTrace: { traces.record($0) }
        )
    }

    private func notesRepository() async throws -> (LocalSourceRepository, UUID) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchbrain-retrieval-trace-" + UUID().uuidString, isDirectory: true)
        self.directory = directory
        let database = try NotchBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("local-sources.json"),
            database: database
        )
        try await repository.bootstrap()
        let fixture = ConnectorAdversarialMatrix.fixture(for: .appleNotes)
        let record = ConnectorRecord(
            kind: .appleNotes,
            displayName: fixture.displayName,
            configuration: .init(initialSyncCompleted: true),
            status: .ready,
            lastSuccessfulSync: .now
        )
        _ = try await repository.commitSourceGeneration(
            record: record,
            documents: [
                fixture.document(connectorID: record.id, marker: fixture.currentMarker, rootDirectory: directory),
            ]
        )
        return (repository, record.id)
    }
}

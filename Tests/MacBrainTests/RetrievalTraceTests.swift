import Foundation
import XCTest
@testable import MacBrain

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
        XCTAssertTrue(trace.retrievalRan)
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
        // The semantic step ran and searched nothing: no source has vectors
        // yet. Nothing is pending, left out or failed.
        XCTAssertEqual(trace.semanticSearch, VectorSearchSummary())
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
        XCTAssertTrue(response.hasPrefix(StreamingChatResponder.evidenceFallbackOpening))
        XCTAssertFalse(response.contains("2041-01-17"), "The reply lists records to open, not their text.")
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
        XCTAssertFalse(trace.retrievalRan)
        XCTAssertTrue(trace.candidates.isEmpty)
        XCTAssertTrue(trace.evidence.isEmpty, "A count lists no documents.")
    }

    func testTraceListsTheDocumentsAConnectorQueryRenders() async throws {
        let (repository, notesSourceID) = try await notesRepository()
        let traces = EvalTraceBox()
        let responder = responder(repository: repository, answer: "unused", traces: traces)

        let response = try await responder.respond(to: "Which of my notes is the newest?")

        let trace = try XCTUnwrap(traces.last)
        XCTAssertEqual(trace.route, "connector-query")
        XCTAssertEqual(trace.terminal, "connector-query")
        XCTAssertFalse(trace.retrievalRan)
        XCTAssertTrue(response.contains("Quartz decision"))
        let listed = try XCTUnwrap(trace.evidence.first)
        XCTAssertEqual(trace.evidence.count, 1)
        XCTAssertEqual(listed.citationID, "")
        XCTAssertEqual(listed.item.documentTitle, "Quartz decision")
        XCTAssertEqual(listed.item.connectorKind, "appleNotes")
        XCTAssertEqual(listed.item.sourceID, notesSourceID)
        XCTAssertNotNil(listed.item.documentID)
        XCTAssertTrue(trace.citations.isEmpty, "The listing carries no citation markers.")
    }

    func testTraceCarriesTheFileAFileReadAnswerShows() async throws {
        let (repository, _) = try await notesRepository()
        let directory = try XCTUnwrap(directory)
        let fileURL = directory.appendingPathComponent("trace-brief.txt")
        try "TRACEFILE-CONTENT-204".write(to: fileURL, atomically: true, encoding: .utf8)
        let folder = ConnectorRecord(
            kind: .folder,
            displayName: "Controlled Folder",
            configuration: .init(localPath: directory.path, initialSyncCompleted: true),
            status: .ready,
            lastSuccessfulSync: .now
        )
        _ = try await repository.commitSourceGeneration(
            record: folder,
            documents: [
                ConnectorDocument(
                    connectorID: folder.id,
                    externalID: fileURL.path,
                    title: fileURL.lastPathComponent,
                    text: "TRACEFILE-CONTENT-204",
                    sourceLabel: "Controlled Folder",
                    metadata: ["path": fileURL.path, "relativePath": fileURL.lastPathComponent]
                ),
            ]
        )
        let traces = EvalTraceBox()
        let responder = responder(repository: repository, answer: "unused", traces: traces)

        let response = try await responder.respond(to: "Read trace-brief.txt")

        let trace = try XCTUnwrap(traces.last)
        XCTAssertEqual(trace.terminal, "file-ready")
        XCTAssertTrue(response.contains("TRACEFILE-CONTENT-204"))
        XCTAssertEqual(trace.answer, response)
        XCTAssertFalse(trace.retrievalRan)
        XCTAssertEqual(trace.evidence.map(\.citationID), ["S1"])
        let file = try XCTUnwrap(trace.evidence.first?.item)
        XCTAssertEqual(file.documentTitle, "trace-brief.txt")
        XCTAssertEqual(file.connectorKind, "folder")
        XCTAssertEqual(file.sourceID, folder.id)
        XCTAssertEqual(trace.citations, trace.evidence, "The rendered Sources line cites the file.")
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
            .appendingPathComponent("macbrain-retrieval-trace-" + UUID().uuidString, isDirectory: true)
        self.directory = directory
        let database = try MacBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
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

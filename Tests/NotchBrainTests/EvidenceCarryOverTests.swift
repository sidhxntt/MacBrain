import Foundation
import Testing
@testable import NotchBrain

struct EvidenceCarryOverTests {
    @Test("Cited chunks the fresh search missed come after the fresh evidence, two at most")
    func carriesAtMostTwoCitedChunks() {
        let fresh = result(["a", "b"])
        let cited = result(["x", "y", "z"])

        let merged = fresh.carryingOver(cited)

        #expect(merged.evidence.map(\.sourceTitle) == ["a", "b", "x", "y"])
        #expect(merged.evidence.map(\.citationID) == ["S1", "S2", "S3", "S4"])
        #expect(merged.isLowConfidence == fresh.isLowConfidence)
    }

    @Test("Ranked candidates stay those of the fresh search")
    func candidatesAreFreshOnly() {
        let fresh = result(["a", "b"])

        let merged = fresh.carryingOver(result(["x", "y"]))

        #expect(merged.rankedCandidates == fresh.rankedCandidates)
        #expect(EvidenceSearchResult.empty.carryingOver(result(["x"])).rankedCandidates.isEmpty)
    }

    @Test("A cited chunk is not carried when fresh evidence already holds its document")
    func citedChunkOfAFreshDocumentIsNotCarried() {
        let document = UUID()
        let fresh = result(["a", "b", "c"], documents: ["b": document])
        // The very chunk the fresh search returned, and another chunk of it.
        let cited = EvidenceSearchResult(
            evidence: [fresh.evidence[1], evidence("b, later part", citationID: "S2"), evidence("x", citationID: "S3")],
            isLowConfidence: false,
            rankedCandidates: []
        ).withCandidates(documents: ["b": document, "b, later part": document])

        let merged = fresh.carryingOver(cited)

        #expect(merged.evidence.map(\.sourceTitle) == ["a", "b", "c", "x"])
    }

    @Test("Fresh evidence keeps its order and all but two slots when the result is full")
    func freshEvidenceKeepsAtLeastAllButTwoSlots() {
        let fresh = result(["a", "b", "c", "d", "e", "f"])
        let cited = result(["x", "y", "z"])

        let merged = fresh.carryingOver(cited, limit: 6)

        #expect(merged.evidence.map(\.sourceTitle) == ["a", "b", "c", "d", "x", "y"])
        #expect(merged.evidence.map(\.citationID) == ["S1", "S2", "S3", "S4", "S5", "S6"])

        let oneCarried = fresh.carryingOver(result(["x"]), limit: 6)
        #expect(oneCarried.evidence.map(\.sourceTitle) == ["a", "b", "c", "d", "e", "x"])
    }

    @Test("Carried chunks alone are low-confidence evidence")
    func citedChunksAloneAreLowConfidence() {
        let merged = EvidenceSearchResult.empty.carryingOver(result(["x", "y", "z"]))

        #expect(merged.evidence.map(\.sourceTitle) == ["x", "y"])
        #expect(merged.evidence.map(\.citationID) == ["S1", "S2"])
        #expect(merged.isLowConfidence, "This question's own search found nothing acceptable.")
    }

    @Test("The per-document cap holds across fresh and carried chunks")
    func perDocumentCapHoldsAfterTheMerge() {
        let ledger = UUID()
        // The fresh search did not say which document its chunks are from;
        // the cited chunks' result did. They share the record's reference.
        let fresh = EvidenceSearchResult(
            evidence: [
                evidence("ledger", citationID: "S1", path: "notes://ledger"),
                evidence("ledger", citationID: "S2", path: "notes://ledger"),
                evidence("a", citationID: "S3"),
            ],
            isLowConfidence: false
        )
        let cited = EvidenceSearchResult(
            evidence: [
                evidence("ledger", citationID: "S1", path: "notes://ledger"),
                evidence("x", citationID: "S2"),
            ],
            isLowConfidence: false
        ).withCandidates(documents: ["ledger": ledger])

        let merged = fresh.carryingOver(cited)

        #expect(merged.evidence.map(\.sourceTitle) == ["ledger", "ledger", "a", "x"])

        // Two carried chunks of one document the fresh search does not hold
        // still count against that document's cap with each other.
        let three = EvidenceSearchResult(
            evidence: (1...3).map { evidence("ledger", citationID: "S\($0)") },
            isLowConfidence: false
        ).withCandidates(documents: ["ledger": ledger])
        let capped = result(["a"]).carryingOver(three, maximumCarried: 3, maximumPerDocument: 2)
        #expect(capped.evidence.map(\.sourceTitle) == ["a", "ledger", "ledger"])
        #expect(capped.evidence.map(\.citationID) == ["S1", "S2", "S3"])
    }

    @Test("Nothing cited leaves the fresh result untouched")
    func nothingToCarryIsANoOp() {
        let fresh = result(["a", "b"])

        #expect(fresh.carryingOver(.empty) == fresh)
        #expect(fresh.carryingOver(fresh) == fresh)
    }

    private func result(_ titles: [String], documents: [String: UUID] = [:]) -> EvidenceSearchResult {
        EvidenceSearchResult(
            evidence: titles.enumerated().map { index, title in
                evidence(title, citationID: "S\(index + 1)")
            },
            isLowConfidence: false
        ).withCandidates(documents: documents)
    }

    private func evidence(_ title: String, citationID: String, path: String? = nil) -> RetrievalEvidence {
        RetrievalEvidence(
            citationID: citationID,
            chunkID: UUID(),
            sourceTitle: title,
            sourceType: "appleNotes",
            sourcePath: path ?? title,
            sourceDate: nil,
            excerpt: "Text of \(title)",
            startOffset: 0,
            endOffset: 10,
            pageNumber: nil,
            score: 1
        )
    }
}

private extension EvidenceSearchResult {
    /// Ranks every evidence item as a candidate, in the named document or one
    /// of its own.
    func withCandidates(documents: [String: UUID]) -> EvidenceSearchResult {
        var result = self
        result.rankedCandidates = evidence.map { item in
            RetrievalTraceItem(
                chunkID: item.chunkID,
                documentID: documents[item.sourceTitle] ?? UUID(),
                sourceID: UUID(),
                connectorKind: "appleNotes",
                documentTitle: item.sourceTitle
            )
        }
        return result
    }
}

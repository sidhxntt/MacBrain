import Foundation
import Testing
@testable import NotchBrain

struct EvidenceCarryOverTests {
    @Test("Cited chunks the fresh search missed are appended, two at most")
    func carriesAtMostTwoCitedChunks() {
        let fresh = result(["a", "b"])
        let cited = result(["x", "y", "z"])

        let merged = fresh.carryingOver(cited)

        #expect(merged.evidence.map(\.sourceTitle) == ["a", "b", "x", "y"])
        #expect(merged.evidence.map(\.citationID) == ["S1", "S2", "S3", "S4"])
        #expect(merged.rankedCandidates.map(\.documentTitle) == ["a", "b", "x", "y"])
        #expect(merged.isLowConfidence == fresh.isLowConfidence)
    }

    @Test("A cited chunk the fresh search returned keeps its fresh rank and takes no extra slot")
    func freshlyRetrievedCitedChunkIsNotDuplicated() {
        let fresh = result(["a", "b", "c"])
        let cited = EvidenceSearchResult(
            evidence: [fresh.evidence[1], evidence("x", citationID: "S2"), evidence("y", citationID: "S3")],
            isLowConfidence: false,
            rankedCandidates: []
        )

        let merged = fresh.carryingOver(cited)

        #expect(merged.evidence.map(\.sourceTitle) == ["a", "b", "c", "x", "y"])
        #expect(Set(merged.evidence.map(\.chunkID)).count == 5)
    }

    @Test("Carried chunks displace only the lowest-ranked fresh evidence beyond the limit")
    func carriedChunksNeverCrowdOutMoreThanTheirShare() {
        let fresh = result(["a", "b", "c", "d", "e", "f"])
        let cited = result(["x", "y", "z"])

        let merged = fresh.carryingOver(cited, limit: 6)

        #expect(merged.evidence.map(\.sourceTitle) == ["a", "b", "c", "d", "x", "y"])
        #expect(merged.evidence.map(\.citationID) == ["S1", "S2", "S3", "S4", "S5", "S6"])
        #expect(
            merged.rankedCandidates.map(\.documentTitle) == ["a", "b", "c", "d", "e", "f", "x", "y"],
            "Fresh candidates keep their ranks; carried chunks come last."
        )
    }

    @Test("Without fresh evidence the cited chunks stand on their own")
    func citedChunksAloneAreEvidence() {
        let merged = EvidenceSearchResult.empty.carryingOver(result(["x", "y", "z"]))

        #expect(merged.evidence.map(\.sourceTitle) == ["x", "y"])
        #expect(merged.evidence.map(\.citationID) == ["S1", "S2"])
        #expect(!merged.isLowConfidence)
    }

    @Test("Nothing cited leaves the fresh result untouched")
    func nothingToCarryIsANoOp() {
        let fresh = result(["a", "b"])

        #expect(fresh.carryingOver(.empty) == fresh)
        #expect(fresh.carryingOver(fresh) == fresh)
    }

    private func result(_ titles: [String]) -> EvidenceSearchResult {
        let evidence = titles.enumerated().map { index, title in
            evidence(title, citationID: "S\(index + 1)")
        }
        return EvidenceSearchResult(
            evidence: evidence,
            isLowConfidence: false,
            rankedCandidates: evidence.map { item in
                RetrievalTraceItem(
                    chunkID: item.chunkID,
                    documentID: UUID(),
                    sourceID: UUID(),
                    connectorKind: "appleNotes",
                    documentTitle: item.sourceTitle
                )
            }
        )
    }

    private func evidence(_ title: String, citationID: String) -> RetrievalEvidence {
        RetrievalEvidence(
            citationID: citationID,
            chunkID: UUID(),
            sourceTitle: title,
            sourceType: "appleNotes",
            sourcePath: title,
            sourceDate: nil,
            excerpt: "Text of \(title)",
            startOffset: 0,
            endOffset: 10,
            pageNumber: nil,
            score: 1
        )
    }
}

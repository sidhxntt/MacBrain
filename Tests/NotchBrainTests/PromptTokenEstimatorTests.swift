import XCTest
@testable import NotchBrain

final class PromptTokenEstimatorTests: XCTestCase {
    /// Token counts qwen3:8b reported (`prompt_eval_count` less the chat
    /// template) for 1,200-character samples, measured against Ollama 0.40.21.
    private static let measured: [(name: String, text: String, tokens: Int)] = [
        ("English prose", fill("The boiler engineer will visit on Tuesday morning to complete the annual service and check the pressure valve. "), 205),
        ("email with names and numbers", fill("Hi Priyanka, following up on the Northgate invoice INV-20417 from 18 December: Tomasz confirmed 1,250.00 GBP is due by 05/01/2027. Reach me at dana.park@example.test or +44 20 7946 0958. Thanks, Dana\n"), 504),
        ("calendar lines", fill("Calendar: Work\nStart: 21/12/2026, 3:00 PM\nEnd: 21/12/2026, 4:00 PM\nLocation: Room 4B, Tower 2\nAttendees: Riya Sen, Dev Malhotra, Nila Quill\n\n"), 640),
        ("Markdown list", fill("- **Kitchen**: replace the tap washer, budget 47 pounds, due 10 January [S1]\n"), 370),
        ("JSON", fill(#"{"id": 48213, "name": "harbor-ledger", "tags": ["q4", "audit"], "ok": true, "ratio": 0.8125},"# + "\n"), 573),
        ("file paths", fill("/Users/alex/Documents/Projects/notchbrain/Sources/NotchBrain/Services/HybridEvidenceRetriever.swift\n"), 300),
        ("Spanish", fill("El técnico de la caldera vendrá el martes por la mañana para completar la revisión anual y comprobar la válvula de presión. "), 327),
        ("Hindi (Devanagari)", fill("बॉयलर इंजीनियर मंगलवार सुबह वार्षिक सर्विस पूरी करने और प्रेशर वाल्व की जाँच करने आएगा। "), 1_106),
        ("Chinese", fill("锅炉工程师将于星期二上午上门完成年度保养并检查压力阀，请提前准备好保修单据。"), 663),
        ("emoji", fill("Great job team 🎉🚀 see you Monday 👍 "), 411),
        ("Swift code", fill("guard let value = dictionary[key] as? [String: Any], !value.isEmpty else { return nil }\n    let result = try JSONDecoder().decode(Item.self, from: data)\n"), 297),
        ("digits", fill("0123456789"), 1_200),
        ("indented code", fill("        if (count > 0) {\n            total += values[index];\n        }\n"), 288),
        ("capitalised identifiers", fill("AUDITMESSAGE316 MESSAGEHARBOR316 REMINDERCEDAR204 "), 505),
    ]

    func testEstimateNeverFallsFarBelowTheModelsOwnCount() {
        for sample in Self.measured {
            let estimate = PromptTokenEstimator.tokens(in: sample.text)
            let ratio = Double(estimate) / Double(sample.tokens)
            XCTAssertGreaterThanOrEqual(ratio, 0.95, "\(sample.name): \(estimate) estimated, \(sample.tokens) measured")
            XCTAssertLessThanOrEqual(ratio, 2.0, "\(sample.name): \(estimate) estimated, \(sample.tokens) measured")
        }
    }

    func testDenseTextCostsAboutOneTokenPerCharacter() {
        let digits = String(repeating: "4", count: 1_000)
        let uuids = (0..<30).map { _ in UUID().uuidString.lowercased() }.joined(separator: " ")
        let devanagari = String(repeating: "क", count: 1_000)

        XCTAssertEqual(PromptTokenEstimator.tokens(in: digits), 1_000)
        XCTAssertGreaterThanOrEqual(PromptTokenEstimator.tokens(in: uuids), uuids.count * 8 / 10)
        // Three UTF-8 bytes each: about one token per character, counted on
        // scalars, not on the characters Swift would count.
        XCTAssertGreaterThanOrEqual(PromptTokenEstimator.tokens(in: devanagari), 1_000)
        XCTAssertGreaterThan(
            PromptTokenEstimator.tokens(in: "क्षि"),
            1,
            "One grapheme cluster of four scalars is not one token."
        )
    }

    func testSpacesJoinTheNextWordButLongRunsStillCount() {
        XCTAssertEqual(PromptTokenEstimator.tokens(in: "word word"), 2)
        XCTAssertEqual(PromptTokenEstimator.tokens(in: String(repeating: " ", count: 801)), 100)
    }

    func testPrefixIsTheLongestBeginningWithinTheLimit() {
        let text = String(repeating: "2026-12-21 ", count: 50)

        let prefix = PromptTokenEstimator.prefix(of: text, maximumTokens: 100)

        XCTAssertTrue(text.hasPrefix(prefix))
        XCTAssertLessThanOrEqual(PromptTokenEstimator.tokens(in: prefix), 100)
        XCTAssertGreaterThan(
            PromptTokenEstimator.tokens(in: text.prefix(prefix.count + 1)),
            100
        )
        XCTAssertEqual(PromptTokenEstimator.prefix(of: "short", maximumTokens: 100), "short")
        XCTAssertEqual(PromptTokenEstimator.prefix(of: "short", maximumTokens: 0), "")
    }

    private static func fill(_ unit: String) -> String {
        var text = ""
        while text.count < 1_200 { text += unit }
        // Python's slicing counts code points.
        return String(String.UnicodeScalarView(text.unicodeScalars.prefix(1_200)))
    }
}

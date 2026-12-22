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
        // Text outside the first calibration set, measured the same way.
        ("Romanized Hindi", fill("kal subah plumber aayega boiler theek karne, paise maine bhej diye hain bhaiya, dawai bhi le lena yaad se. "), 436),
        ("Romanized Hindi with numbers", fill("Bhaiya kal 5 baje tak aa jaana, mummy ne bola hai ki khana ready rahega. Ok? "), 437),
        ("Telugu", fill("బాయిలర్ ఇంజనీర్ మంగళవారం ఉదయం వార్షిక సేవను పూర్తి చేయడానికి వస్తారు. "), 1_715),
        ("Gujarati", fill("બોઇલર એન્જિનિયર મંગળવારે સવારે વાર્ષિક સેવા પૂર્ણ કરવા આવશે. "), 1_694),
        ("Tamil", fill("கொதிகலன் பொறியாளர் செவ்வாய்க்கிழமை காலை வருடாந்திர சேவையை முடிக்க வருவார். "), 1_424),
        ("Bengali", fill("বয়লার ইঞ্জিনিয়ার মঙ্গলবার সকালে বার্ষিক সার্ভিস সম্পূর্ণ করতে আসবেন। "), 1_268),
        ("spaced phone numbers", fill("+91 98765 43210, "), 1_130),
        ("emoji with joiners", fill("\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466} \u{1F3F3}\u{FE0F}\u{200D}\u{1F308} \u{1F469}\u{1F3FD}\u{200D}\u{1F4BB} ok "), 1_429),
        ("combining accents", fill("e\u{301}a\u{300}o\u{308}"), 1_400),
        ("zero-width spaces", fill("a\u{200B}b\u{200B}c\u{200B}"), 1_200),
        ("random lowercase", pseudoRandomLetters(1_200, from: "abcdefghijklmnopqrstuvwxyz", seed: 12_345), 645),
        ("consonant words", consonantWords(), 628),
    ]

    func testEstimateNeverFallsFarBelowTheModelsOwnCount() {
        for sample in Self.measured {
            let estimate = PromptTokenEstimator.tokens(in: sample.text)
            let ratio = Double(estimate) / Double(sample.tokens)
            XCTAssertGreaterThanOrEqual(ratio, 0.95, "\(sample.name): \(estimate) estimated, \(sample.tokens) measured")
            XCTAssertLessThanOrEqual(ratio, 2.5, "\(sample.name): \(estimate) estimated, \(sample.tokens) measured")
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
        XCTAssertEqual(PromptTokenEstimator.tokens(in: "water water"), 4, "2 + 2: the space joins the word")
        XCTAssertEqual(PromptTokenEstimator.tokens(in: "a 1"), 3, "A space before a digit is a token of its own.")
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

    /// The letters of a linear congruential sequence, so the sample is the
    /// same text that was measured.
    private static func pseudoRandomLetters(_ count: Int, from alphabet: String, seed: Int) -> String {
        let letters = Array(alphabet)
        var state = seed
        return String((0..<count).map { _ in
            state = (state * 1_103_515_245 + 12_345) % 2_147_483_648
            return letters[(state >> 16) % letters.count]
        })
    }

    /// Six-letter runs of consonants, one space apart.
    private static func consonantWords() -> String {
        let letters = Array(pseudoRandomLetters(1_200, from: "bcdfghjklmnpqrstvwxz", seed: 777))
        let words = stride(from: 0, to: 1_200, by: 7).map { String(letters[$0..<min($0 + 6, 1_200)]) }
        return String(words.joined(separator: " ").prefix(1_200))
    }

    private static func fill(_ unit: String) -> String {
        var text = ""
        while text.count < 1_200 { text += unit }
        // Python's slicing counts code points.
        return String(String.UnicodeScalarView(text.unicodeScalars.prefix(1_200)))
    }
}

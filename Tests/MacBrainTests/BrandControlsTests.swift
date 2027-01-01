import XCTest

/// Every control has MacBrain's own look. A new screen that uses a control of
/// macOS as it comes fails here; the ones to use are in `Views/Controls`.
final class BrandControlsTests: XCTestCase {
    private static let plainControls = [
        #"\bPicker\("#, #"\bMenu\b\s*[({]"#, #"\bForm\s*\{"#, #"\bTabView\b"#, #"\bStepper\("#, #"\bSlider\("#,
        #"\.confirmationDialog\("#, #"\.alert\("#, #"\.pickerStyle\("#, #"\.menuStyle\("#,
        #"\.buttonStyle\(\.(bordered|borderedProminent|borderless|automatic)\)"#,
        #"\.toggleStyle\(\.(checkbox|button|automatic)\)"#, #"\.textFieldStyle\(\.(roundedBorder|squareBorder|automatic)\)"#,
    ]

    func testScreensUseNoPlainSystemControls() throws {
        let views = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/MacBrain/Views")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: views, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 20)

        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: .newlines)
            for (index, line) in lines.enumerated() {
                guard !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") else { continue }
                for control in Self.plainControls where line.range(of: control, options: .regularExpression) != nil {
                    XCTFail("\(file.lastPathComponent):\(index + 1) uses a plain macOS control: \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
    }
}

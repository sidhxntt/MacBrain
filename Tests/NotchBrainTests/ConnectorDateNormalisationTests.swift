@testable import NotchBrain
import Foundation
import Testing

struct ConnectorDateNormalisationTests {
    private let newYork = TimeZone(identifier: "America/New_York")!

    @Test
    func parsedInstantReadsOffsetsZuluAndSQLiteUTCText() {
        #expect(ConnectorMetadataDate.normalizedInstantString("2026-08-24T10:00:00+05:30") == "2026-08-24T04:30:00Z")
        #expect(ConnectorMetadataDate.normalizedInstantString("2026-08-24T10:00:00-04:00") == "2026-08-24T14:00:00Z")
        #expect(ConnectorMetadataDate.normalizedInstantString("2026-08-24T10:00:00Z") == "2026-08-24T10:00:00Z")
        #expect(ConnectorMetadataDate.normalizedInstantString("2026-08-24 10:00:00") == "2026-08-24T10:00:00Z")
    }

    @Test
    func parsedInstantReadsFractionalSecondsAndLowercaseDesignators() {
        #expect(ConnectorMetadataDate.parsedInstant("2026-08-24T10:00:00.5Z")?.timeIntervalSince1970 == 1_787_565_600.5)
        #expect(ConnectorMetadataDate.normalizedInstantString("2026-08-24T10:00:00.123Z") == "2026-08-24T10:00:00Z")
        #expect(ConnectorMetadataDate.normalizedInstantString("2026-08-24t10:00:00z") == "2026-08-24T10:00:00Z")
        #expect(ConnectorMetadataDate.normalizedInstantString("2026-08-24t10:00:00.250+05:30") == "2026-08-24T04:30:00Z")
    }

    @Test
    func parsedInstantRefusesTextItCannotReadExactly() {
        for text in ["", "  ", "Friday, 18 December 2026 at 9:14:05 AM", "18/12/2026", "2026-13-01 10:00:00", "yesterday"] {
            #expect(ConnectorMetadataDate.parsedInstant(text) == nil, "\(text)")
        }
        #expect(ConnectorMetadataDate.parsedInstant(nil) == nil)
    }

    @Test
    func chromiumTimestampsCountMicrosecondsFrom1601() {
        #expect(ConnectorMetadataDate.chromiumDate(microsecondsSince1601: "13432089600000000")
            == ConnectorMetadataDate.instant("2026-08-25T00:00:00Z"))
        #expect(ConnectorMetadataDate.chromiumDate(microsecondsSince1601: "0") == nil)
        #expect(ConnectorMetadataDate.chromiumDate(microsecondsSince1601: "") == nil)
        #expect(ConnectorMetadataDate.chromiumDate(microsecondsSince1601: "not a number") == nil)
        #expect(ConnectorMetadataDate.chromiumDate(microsecondsSince1601: nil) == nil)
        // Before 1970 is not a real bookmark date.
        #expect(ConnectorMetadataDate.chromiumDate(microsecondsSince1601: "1000000") == nil)
    }

    @Test
    func localDatesUseTheOffsetInForceOnThatDate() {
        // 09:14:05 in New York: daylight time in July, standard time in December.
        #expect(ConnectorMetadataDate.localDate(year: 2026, month: 7, day: 4, secondOfDay: 33_245, timeZone: newYork)
            == ConnectorMetadataDate.instant("2026-07-04T13:14:05Z"))
        #expect(ConnectorMetadataDate.localDate(year: 2026, month: 12, day: 18, secondOfDay: 33_245, timeZone: newYork)
            == ConnectorMetadataDate.instant("2026-12-18T14:14:05Z"))
        // Fields that name no real day or time.
        #expect(ConnectorMetadataDate.localDate(year: 2026, month: 2, day: 30, secondOfDay: 0, timeZone: newYork) == nil)
        #expect(ConnectorMetadataDate.localDate(year: 2026, month: 13, day: 1, secondOfDay: 0, timeZone: newYork) == nil)
        #expect(ConnectorMetadataDate.localDate(year: 2026, month: 1, day: 1, secondOfDay: 86_400, timeZone: newYork) == nil)
        #expect(ConnectorMetadataDate.localDate(year: 2028, month: 2, day: 29, secondOfDay: 0, timeZone: .gmt)
            == ConnectorMetadataDate.instant("2028-02-29T00:00:00Z"))
    }

    @Test
    func appleScriptDatePartsAreReadAsLocalWallClockTime() {
        #expect(AppleScriptDateParts.date(from: "2026 7 4 33245", timeZone: newYork)
            == ConnectorMetadataDate.instant("2026-07-04T13:14:05Z"))
        for text in ["", "2026 7 4", "2026 7 4 33245 1", "2026 07 04 9:14", "Friday, 18 December 2026 at 9:14:05 AM", "2026 2 30 0"] {
            #expect(AppleScriptDateParts.date(from: text, timeZone: newYork) == nil, "\(text)")
        }
    }

    /// Runs the handler for real on dates built field by field, which does
    /// not depend on the locale, and with no app involved. It runs in a
    /// child `osascript` process rather than through `NSAppleScript`, so it
    /// never holds the main actor that timing-sensitive tests share.
    @Test
    func appleScriptDatePartsHandlerWritesLocaleIndependentNumbers() async throws {
        let script = """
            \(AppleScriptDateParts.handler)
            set dateValue to current date
            set day of dateValue to 1
            set year of dateValue to 2026
            set month of dateValue to 7
            set day of dateValue to 4
            set time of dateValue to 33245
            return my \(AppleScriptDateParts.handlerName)(dateValue) & "|" & my \(AppleScriptDateParts.handlerName)(missing value)
            """
        let output = try Self.runOsascript(script)
        #expect(output == "2026 7 4 33245|")
    }

    @Test
    func photoMetadataCarriesTheCaptureInstant() throws {
        let created = try #require(ConnectorMetadataDate.instant("2026-08-24T12:00:09Z"))
        let metadata = PhotosMetadataConnector.metadata(
            mediaType: "Photo", isFavorite: true, collections: "Trips",
            width: 4, height: 3, location: "", creationDate: created
        )
        #expect(metadata["created"] == "2026-08-24T12:00:09Z")
        #expect(metadata["favorite"] == "true")

        let undated = PhotosMetadataConnector.metadata(
            mediaType: "Photo", isFavorite: false, collections: "",
            width: 4, height: 3, location: "", creationDate: nil
        )
        #expect(undated["created"] == nil)
    }

    private static func runOsascript(_ script: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-"]
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        input.fileHandleForWriting.write(Data(script.utf8))
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
    }
}

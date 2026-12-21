import XCTest
@testable import NotchBrain

final class SystemProfileTests: XCTestCase {
    func testPromptContextIncludesUsefulLocalMachineAndAccountFacts() {
        let profile = SystemProfile(
            userDisplayName: "Siddhant Gupta",
            computerName: "Siddhant’s MacBook Pro",
            hardwareModel: "Mac16,7",
            processor: "Apple M5 Pro",
            memoryBytes: 24_000_000_000,
            operatingSystem: "macOS 26.0 (Build 25A123)",
            totalDiskBytes: 1_000_000_000_000,
            availableDiskBytes: 512_000_000_000,
            localeIdentifier: "en_IN",
            timeZoneIdentifier: "Asia/Kolkata"
        )

        let context = profile.promptContext

        XCTAssertTrue(context.contains("Siddhant Gupta"))
        XCTAssertTrue(context.contains("Apple M5 Pro"))
        XCTAssertTrue(context.contains("24 GB"))
        XCTAssertTrue(context.contains("macOS 26.0"))
        XCTAssertTrue(context.contains("Asia/Kolkata"))
        XCTAssertFalse(context.localizedCaseInsensitiveContains("serial"))
        XCTAssertFalse(context.localizedCaseInsensitiveContains("password"))
    }

    func testPromptContextOpensWithTheLocalDateWeekdayAndTime() {
        // 20:35 UTC on Sunday 20 December is 02:05 on Monday in Kolkata.
        let profile = Self.profile(
            timeZoneIdentifier: "Asia/Kolkata",
            currentDate: Date(timeIntervalSince1970: 1_797_798_900)
        )

        XCTAssertTrue(profile.promptContext.hasPrefix(
            "Current local date and time: Monday, 21 December 2026 (ISO 2026-12-21), 02:05 in 24-hour time, UTC+05:30. Yesterday was 2026-12-20 (Sunday); tomorrow is 2026-12-22 (Tuesday).\nLocal Mac context"
        ))
        XCTAssertTrue(profile.promptContext.contains("time zone: Asia/Kolkata"))
    }

    func testPromptContextDateFollowsTheProfileTimeZoneAcrossYearAndOffsetSign() {
        // 03:30 UTC on 1 January 2027 is still New Year's Eve in Los Angeles.
        let profile = Self.profile(
            timeZoneIdentifier: "America/Los_Angeles",
            currentDate: Date(timeIntervalSince1970: 1_798_774_200)
        )

        XCTAssertTrue(profile.promptContext.hasPrefix(
            "Current local date and time: Thursday, 31 December 2026 (ISO 2026-12-31), 19:30 in 24-hour time, UTC-08:00. Yesterday was 2026-12-30 (Wednesday); tomorrow is 2027-01-01 (Friday)."
        ))
    }

    func testLocalProfileProviderReadsTheDateFromItsClock() {
        let moment = Date(timeIntervalSince1970: 1_797_798_900)

        let profile = LocalSystemProfileProvider(now: { moment }).currentProfile()

        XCTAssertEqual(profile.currentDate, moment)
        XCTAssertTrue(profile.promptContext.hasPrefix("Current local date and time: "))
        XCTAssertTrue(profile.promptContext.contains(
            PromptDate(moment, timeZone: profile.timeZone).isoDate
        ))
    }

    private static func profile(timeZoneIdentifier: String, currentDate: Date) -> SystemProfile {
        SystemProfile(
            userDisplayName: "Test User",
            computerName: "Test Mac",
            hardwareModel: "Mac16,7",
            processor: "Apple M5 Pro",
            memoryBytes: 24_000_000_000,
            operatingSystem: "macOS 26.0",
            totalDiskBytes: 1_000_000_000_000,
            availableDiskBytes: 512_000_000_000,
            localeIdentifier: "en_IN",
            timeZoneIdentifier: timeZoneIdentifier,
            currentDate: currentDate
        )
    }

    func testLiveMemoryBreakdownUsesCurrentCountersWithoutMarkdownSourceSyntax() throws {
        let usage = SystemMemoryUsage(
            pageSize: 16_384,
            freeBytes: 2_000_000_000,
            activeBytes: 10_000_000_000,
            inactiveBytes: 4_000_000_000,
            wiredBytes: 3_000_000_000,
            compressedBytes: 1_000_000_000,
            purgeableBytes: 500_000_000
        )
        let profile = SystemProfile(
            userDisplayName: "Siddhant Gupta",
            computerName: "Siddhant’s MacBook Pro",
            hardwareModel: "Mac17,9",
            processor: "Apple M5 Pro",
            memoryBytes: 24_000_000_000,
            operatingSystem: "macOS 26.6.2",
            totalDiskBytes: 1_000_000_000_000,
            availableDiskBytes: 512_000_000_000,
            localeIdentifier: "en_IN",
            timeZoneIdentifier: "Asia/Kolkata",
            memoryUsage: usage
        )

        let response = try XCTUnwrap(profile.liveMemoryResponse)

        XCTAssertTrue(response.contains("## Memory now"))
        XCTAssertTrue(response.contains("Free now"))
        XCTAssertTrue(response.contains("Reclaimable estimate"))
        XCTAssertTrue(response.contains("Active"))
        XCTAssertTrue(response.contains("Wired"))
        XCTAssertFalse(response.contains("**"))
    }
}

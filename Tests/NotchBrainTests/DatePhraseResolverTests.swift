@testable import NotchBrain
import Foundation
import Testing

struct DatePhraseResolverTests {
    private static let london = TimeZone(identifier: "Europe/London")!
    /// Tuesday 22 December 2026, 10:00 in London (UTC in winter).
    private static let tuesday = ConnectorMetadataDate.instant("2026-12-22T10:00:00Z")!

    private func resolver(
        now: Date = tuesday,
        firstWeekday: Int = 2,
        locale: String = "en_GB",
        timeZone: TimeZone = london
    ) -> DatePhraseResolver {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: locale)
        calendar.firstWeekday = firstWeekday
        return DatePhraseResolver(now: { now }, calendar: calendar, timeZone: timeZone)
    }

    /// The first and last local day a phrase covers.
    private func days(
        _ phrase: String,
        _ resolver: DatePhraseResolver,
        preferring preference: DatePhrasePreference = .upcoming
    ) -> [String]? {
        resolver.resolve(phrase, preferring: preference).map { [$0.firstDay, $0.lastDay] }
    }

    private func instant(_ text: String) -> Date { ConnectorMetadataDate.instant(text)! }

    // MARK: Relative days

    @Test
    func relativeDaysAreWholeLocalDays() throws {
        let resolver = resolver()
        let today = try #require(resolver.resolve("today"))
        #expect(today.start == instant("2026-12-22T00:00:00Z"))
        #expect(today.end == instant("2026-12-23T00:00:00Z"))
        #expect(today.granularity == .day)
        #expect(today.startInstant == "2026-12-22T00:00:00Z")
        #expect(today.endInstant == "2026-12-23T00:00:00Z")

        #expect(days("Today", resolver) == ["2026-12-22", "2026-12-22"])
        #expect(days("tonight", resolver) == ["2026-12-22", "2026-12-22"])
        #expect(days("tomorrow", resolver) == ["2026-12-23", "2026-12-23"])
        #expect(days("yesterday", resolver) == ["2026-12-21", "2026-12-21"])
        #expect(days("the day after tomorrow", resolver) == ["2026-12-24", "2026-12-24"])
        #expect(days("the day before yesterday", resolver) == ["2026-12-20", "2026-12-20"])
    }

    @Test
    func rangesAreHalfOpen() throws {
        let today = try #require(resolver().resolve("today"))
        #expect(today.contains(instant("2026-12-22T00:00:00Z")))
        #expect(today.contains(instant("2026-12-22T23:59:59Z")))
        #expect(!today.contains(instant("2026-12-23T00:00:00Z")))
        #expect(today.interval == DateInterval(start: today.start, end: today.end))
    }

    @Test
    func theInjectedTimeZoneDecidesWhatTodayIs() {
        // 20:00 UTC on 22 December is already 23 December in Tokyo.
        let evening = instant("2026-12-22T20:00:00Z")
        let tokyo = resolver(now: evening, timeZone: TimeZone(identifier: "Asia/Tokyo")!)
        let today = tokyo.resolve("today")
        #expect(today?.firstDay == "2026-12-23")
        #expect(today?.start == instant("2026-12-22T15:00:00Z"))
        #expect(days("today", resolver(now: evening)) == ["2026-12-22", "2026-12-22"])
    }

    @Test
    func anAutumnDayIsTwentyFiveHoursLong() throws {
        // Clocks go back on Sunday 25 October 2026 in London.
        let saturday = instant("2026-10-24T12:00:00Z")
        let tomorrow = try #require(resolver(now: saturday).resolve("tomorrow"))
        #expect(tomorrow.start == instant("2026-10-24T23:00:00Z"))
        #expect(tomorrow.end == instant("2026-10-26T00:00:00Z"))
        #expect(tomorrow.end.timeIntervalSince(tomorrow.start) == 25 * 3_600)
        #expect([tomorrow.firstDay, tomorrow.lastDay] == ["2026-10-25", "2026-10-25"])
    }

    @Test
    func aDayWhoseMidnightIsSkippedStartsAtOneAndEndsAtTheNextMidnight() throws {
        // Santiago moves from -04:00 to -03:00 at midnight on 6 September
        // 2026, so that day begins at 01:00.
        let santiago = TimeZone(identifier: "America/Santiago")!
        let saturday = instant("2026-09-05T15:00:00Z")
        let resolver = resolver(now: saturday, timeZone: santiago)
        let tomorrow = try #require(resolver.resolve("tomorrow"))
        #expect(tomorrow.start == instant("2026-09-06T04:00:00Z"))
        #expect(tomorrow.end == instant("2026-09-07T03:00:00Z"))
        #expect([tomorrow.firstDay, tomorrow.lastDay] == ["2026-09-06", "2026-09-06"])
        let today = try #require(resolver.resolve("today"))
        #expect(today.end == tomorrow.start, "Adjacent days meet exactly")
    }

    @Test
    func aWeekAcrossADaylightSavingChangeIsAnHourShort() throws {
        // Wednesday 25 March 2026; clocks go forward on Sunday 29 March in London.
        let week = try #require(resolver(now: instant("2026-03-25T12:00:00Z")).resolve("this week"))
        #expect(week.start == instant("2026-03-23T00:00:00Z"))
        #expect(week.end == instant("2026-03-29T23:00:00Z"))
        #expect([week.firstDay, week.lastDay] == ["2026-03-23", "2026-03-29"])
        #expect(week.end.timeIntervalSince(week.start) == (7 * 24 - 1) * 3_600)
    }

    @Test
    func aDayAcrossADaylightSavingChangeIsShorterOrLonger() throws {
        let newYork = TimeZone(identifier: "America/New_York")!
        // Clocks go forward on Sunday 8 March 2026 in New York.
        let saturday = instant("2026-03-07T15:00:00Z")
        let tomorrow = try #require(resolver(now: saturday, firstWeekday: 1, locale: "en_US", timeZone: newYork).resolve("tomorrow"))
        #expect(tomorrow.start == instant("2026-03-08T05:00:00Z"))
        #expect(tomorrow.end == instant("2026-03-09T04:00:00Z"))
        #expect(tomorrow.end.timeIntervalSince(tomorrow.start) == 23 * 3_600)
    }

    // MARK: Weeks, months and years

    @Test
    func weeksFollowAMondayStartWeek() {
        let resolver = resolver(firstWeekday: 2)
        #expect(days("this week", resolver) == ["2026-12-21", "2026-12-27"])
        #expect(days("last week", resolver) == ["2026-12-14", "2026-12-20"])
        // Next week crosses into the new year.
        #expect(days("next week", resolver) == ["2026-12-28", "2027-01-03"])
        #expect(resolver.resolve("this week")?.granularity == .week)
    }

    @Test
    func weeksFollowASundayStartWeek() {
        let resolver = resolver(firstWeekday: 1, locale: "en_US")
        #expect(days("this week", resolver) == ["2026-12-20", "2026-12-26"])
        #expect(days("last week", resolver) == ["2026-12-13", "2026-12-19"])
        #expect(days("next week", resolver) == ["2026-12-27", "2027-01-02"])
    }

    @Test
    func lastWeekReachesBackAcrossTheYearBoundary() {
        // Saturday 2 January 2027.
        let resolver = resolver(now: instant("2027-01-02T12:00:00Z"))
        #expect(days("last week", resolver) == ["2026-12-21", "2026-12-27"])
        #expect(days("this week", resolver) == ["2026-12-28", "2027-01-03"])
        #expect(days("last month", resolver) == ["2026-12-01", "2026-12-31"])
        #expect(days("last year", resolver) == ["2026-01-01", "2026-12-31"])
        #expect(days("yesterday", resolver) == ["2027-01-01", "2027-01-01"])
    }

    @Test
    func monthsAndYearsRelativeToNow() {
        let resolver = resolver()
        #expect(days("this month", resolver) == ["2026-12-01", "2026-12-31"])
        #expect(days("next month", resolver) == ["2027-01-01", "2027-01-31"])
        #expect(days("last month", resolver) == ["2026-11-01", "2026-11-30"])
        #expect(days("this year", resolver) == ["2026-01-01", "2026-12-31"])
        #expect(days("next year", resolver) == ["2027-01-01", "2027-12-31"])
        #expect(resolver.resolve("next month")?.granularity == .month)
        #expect(resolver.resolve("this year")?.granularity == .year)
        #expect(days("in 2025", resolver) == ["2025-01-01", "2025-12-31"])
        #expect(days("2025", resolver) == ["2025-01-01", "2025-12-31"])
    }

    // MARK: Weekdays

    @Test
    func aBareWeekdayIsItsNextOccurrenceOrToday() {
        let resolver = resolver()
        #expect(days("Friday", resolver) == ["2026-12-25", "2026-12-25"])
        #expect(days("on Friday", resolver) == ["2026-12-25", "2026-12-25"])
        #expect(days("monday", resolver) == ["2026-12-28", "2026-12-28"])
        #expect(days("on Tuesday", resolver) == ["2026-12-22", "2026-12-22"], "Today is Tuesday")
        #expect(days("wed", resolver) == ["2026-12-23", "2026-12-23"])
        #expect(resolver.resolve("friday")?.granularity == .day)
    }

    @Test
    func aBareWeekdayInThePastIsItsLatestOccurrence() {
        let resolver = resolver()
        #expect(days("friday", resolver, preferring: .past) == ["2026-12-18", "2026-12-18"])
        #expect(days("tuesday", resolver, preferring: .past) == ["2026-12-22", "2026-12-22"])
        #expect(days("wednesday", resolver, preferring: .past) == ["2026-12-16", "2026-12-16"])
    }

    @Test
    func lastWeekdayIsTheLatestOneBeforeToday() {
        let resolver = resolver()
        #expect(days("last Friday", resolver) == ["2026-12-18", "2026-12-18"])
        #expect(days("last Monday", resolver) == ["2026-12-21", "2026-12-21"])
        #expect(days("last Tuesday", resolver) == ["2026-12-15", "2026-12-15"], "Never today")
    }

    @Test
    func thisAndNextWeekdayFollowTheCalendarWeek() {
        let mondayStart = resolver(firstWeekday: 2)
        #expect(days("this friday", mondayStart) == ["2026-12-25", "2026-12-25"])
        #expect(days("this sunday", mondayStart) == ["2026-12-27", "2026-12-27"])
        #expect(days("next friday", mondayStart) == ["2027-01-01", "2027-01-01"])
        #expect(days("next monday", mondayStart) == ["2026-12-28", "2026-12-28"])

        let sundayStart = resolver(firstWeekday: 1, locale: "en_US")
        #expect(days("this sunday", sundayStart) == ["2026-12-20", "2026-12-20"])
        #expect(days("next sunday", sundayStart) == ["2026-12-27", "2026-12-27"])
        #expect(days("next friday", sundayStart) == ["2027-01-01", "2027-01-01"])
    }

    // MARK: Months

    @Test
    func aMonthWithoutAYearIsInferredFromThePreference() {
        let resolver = resolver()
        #expect(days("March", resolver) == ["2027-03-01", "2027-03-31"])
        #expect(days("in march", resolver, preferring: .past) == ["2026-03-01", "2026-03-31"])
        // The current month is both the next and the latest one.
        #expect(days("december", resolver) == ["2026-12-01", "2026-12-31"])
        #expect(days("december", resolver, preferring: .past) == ["2026-12-01", "2026-12-31"])
        #expect(resolver.resolve("march")?.granularity == .month)
    }

    @Test
    func monthInferenceAcrossTheYearBoundary() {
        // 2 January 2027: December is behind, so upcoming means December 2027.
        let resolver = resolver(now: instant("2027-01-02T12:00:00Z"))
        #expect(days("december", resolver) == ["2027-12-01", "2027-12-31"])
        #expect(days("december", resolver, preferring: .past) == ["2026-12-01", "2026-12-31"])
        #expect(days("last december", resolver) == ["2026-12-01", "2026-12-31"])
        #expect(days("next january", resolver) == ["2028-01-01", "2028-01-31"])
    }

    @Test
    func monthsWithAYearOrAModifier() {
        let resolver = resolver()
        #expect(days("March 2025", resolver) == ["2025-03-01", "2025-03-31"])
        #expect(days("in feb 2028", resolver) == ["2028-02-01", "2028-02-29"])
        #expect(days("this march", resolver) == ["2026-03-01", "2026-03-31"])
        #expect(days("last march", resolver) == ["2026-03-01", "2026-03-31"])
        #expect(days("next march", resolver) == ["2027-03-01", "2027-03-31"])
        #expect(days("last december", resolver) == ["2025-12-01", "2025-12-31"])
        #expect(days("next december", resolver) == ["2027-12-01", "2027-12-31"])
    }

    // MARK: Dates

    @Test
    func datesWrittenWithMonthNames() {
        let resolver = resolver()
        #expect(days("on 24 December", resolver) == ["2026-12-24", "2026-12-24"])
        #expect(days("December 24th, 2027", resolver) == ["2027-12-24", "2027-12-24"])
        #expect(days("on the 24th of December", resolver) == ["2026-12-24", "2026-12-24"])
        #expect(days("dec 31", resolver) == ["2026-12-31", "2026-12-31"])
        #expect(days("on 29 February 2028", resolver) == ["2028-02-29", "2028-02-29"])
        #expect(resolver.resolve("30 february") == nil)
        #expect(resolver.resolve("31 april 2026") == nil)
    }

    @Test
    func aDateWithoutAYearIsInferredFromThePreference() {
        let resolver = resolver()
        #expect(days("1st January", resolver) == ["2027-01-01", "2027-01-01"])
        #expect(days("1st January", resolver, preferring: .past) == ["2026-01-01", "2026-01-01"])
        #expect(days("21 december", resolver) == ["2027-12-21", "2027-12-21"])
        #expect(days("21 december", resolver, preferring: .past) == ["2026-12-21", "2026-12-21"])
        #expect(days("22 december", resolver) == ["2026-12-22", "2026-12-22"], "Today")
        #expect(days("22 december", resolver, preferring: .past) == ["2026-12-22", "2026-12-22"], "Today")
        #expect(days("28 december", resolver, preferring: .past) == ["2025-12-28", "2025-12-28"])
        // No 29 February in 2026 or 2027: the nearest leap year has one.
        #expect(days("29 february", resolver) == ["2028-02-29", "2028-02-29"])
        #expect(days("29 february", resolver, preferring: .past) == ["2024-02-29", "2024-02-29"])
    }

    @Test
    func numericDatesFollowTheLocaleOrder() {
        let british = resolver(locale: "en_GB")
        let american = resolver(firstWeekday: 1, locale: "en_US")
        #expect(days("2026-02-03", british) == ["2026-02-03", "2026-02-03"])
        #expect(days("2026-02-03", american) == ["2026-02-03", "2026-02-03"])
        #expect(days("03/04/2026", british) == ["2026-04-03", "2026-04-03"])
        #expect(days("03/04/2026", american) == ["2026-03-04", "2026-03-04"])
        #expect(days("24.12.2026", british) == ["2026-12-24", "2026-12-24"])
        // A day over 12 decides the order in any locale.
        #expect(days("24/12/2026", american) == ["2026-12-24", "2026-12-24"])
        #expect(days("12/24/26", british) == ["2026-12-24", "2026-12-24"])
        #expect(days("on 24/12", british) == ["2026-12-24", "2026-12-24"])
        #expect(british.resolve("12-24") == nil)
        #expect(british.resolve("1.5") == nil)
    }

    // MARK: Spans

    @Test
    func betweenRunsFromTheStartOfOneToTheEndOfTheOther() throws {
        let resolver = resolver()
        // Both days of this December are behind, so ask about the past.
        let span = try #require(resolver.resolve("between 1 December and 15 December", preferring: .past))
        #expect([span.firstDay, span.lastDay] == ["2026-12-01", "2026-12-15"])
        #expect(span.granularity == .span)
        #expect(span.start == instant("2026-12-01T00:00:00Z"))
        #expect(span.end == instant("2026-12-16T00:00:00Z"))
        #expect(days("between last week and today", resolver) == ["2026-12-14", "2026-12-22"])
        #expect(days("from yesterday to tomorrow", resolver) == ["2026-12-21", "2026-12-23"])
        #expect(days("from November until next month", resolver, preferring: .past) == ["2026-11-01", "2027-01-31"])
        // Written backwards, the span is still the days between.
        #expect(days("between 2026-12-24 and 2026-12-01", resolver) == ["2026-12-01", "2026-12-24"])
    }

    @Test
    func betweenWeekdaysKeepsTheirOrder() {
        let resolver = resolver()
        // Monday upcoming is the 28th, so Friday is the one after it.
        #expect(days("between Monday and Friday", resolver) == ["2026-12-28", "2027-01-01"])
        #expect(days("between Wednesday and Friday", resolver) == ["2026-12-23", "2026-12-25"])
        // In the past, Monday moves back to before the latest Friday.
        #expect(days("between Monday and Friday", resolver, preferring: .past) == ["2026-12-14", "2026-12-18"])
        #expect(days("between mon and fri", resolver, preferring: .past) == ["2026-12-14", "2026-12-18"])
        // Across a year boundary, a month span keeps its order too.
        #expect(days("between November and February", resolver) == ["2027-11-01", "2028-02-29"])
        #expect(days("between November and February", resolver, preferring: .past) == ["2025-11-01", "2026-02-28"])
    }

    @Test
    func phrasesThatNameNoDate() {
        let resolver = resolver()
        for phrase in ["", "soon", "next", "last tuesday week", "week", "between friday", "between nothing and friday", "on"] {
            #expect(resolver.resolve(phrase) == nil, "\(phrase)")
        }
    }

    // MARK: Finding phrases in questions

    @Test
    func findsTheDatePhraseInAQuestion() throws {
        let resolver = resolver()
        let question = "What meetings do I have on Friday?"
        let match = try #require(resolver.bestMatch(in: question))
        #expect(match.phrase == "on Friday")
        #expect(String(question[match.phraseRange]) == "on Friday")
        #expect([match.range.firstDay, match.range.lastDay] == ["2026-12-25", "2026-12-25"])

        #expect(resolver.bestMatch(in: "emails from Riya last week")?.phrase == "last week")
        #expect(resolver.bestMatch(in: "Emails from Riya between Monday and Wednesday, please")?.phrase
            == "between Monday and Wednesday")
        #expect(resolver.bestMatch(in: "notes from 1 December to 15 December")?.phrase == "from 1 December to 15 December")
        #expect(resolver.bestMatch(in: "what's due tomorrow?")?.phrase == "tomorrow")
        #expect(resolver.bestMatch(in: "anything on the 24th of December?")?.phrase == "on the 24th of December")
        #expect(resolver.bestMatch(in: "photos in 2025")?.phrase == "in 2025")
        #expect(resolver.bestMatch(in: "Photos from December")?.phrase == "December")
        #expect(resolver.bestMatch(in: "photos in June")?.phrase == "in June")
    }

    @Test
    func wordsThatAreUsuallyNotDatesNeedACue() {
        let resolver = resolver()
        #expect(resolver.bestMatch(in: "May I see my notes?") == nil)
        #expect(resolver.bestMatch(in: "notes about the march to the sea") == nil)
        #expect(resolver.bestMatch(in: "where I sat with Ana") == nil)
        #expect(resolver.bestMatch(in: "the 2025 report") == nil)
        #expect(resolver.bestMatch(in: "release notes for version 1.5") == nil)
        #expect(resolver.bestMatch(in: "add 3/4 cup of sugar") == nil)

        #expect(resolver.bestMatch(in: "notes in May")?.phrase == "in May")
        #expect(resolver.bestMatch(in: "notes from May 2026")?.phrase == "May 2026")
        #expect(resolver.bestMatch(in: "where I sat with Ana on Sat")?.phrase == "on Sat")
        #expect(resolver.bestMatch(in: "lunch last sat")?.phrase == "last sat")
        // A phrase passed on its own is a date phrase by intent.
        #expect(days("may", resolver, preferring: .past) == ["2026-05-01", "2026-05-31"])
    }

    @Test
    func thePreferenceAppliesToPhrasesFoundInAQuestion() {
        let resolver = resolver()
        #expect(resolver.bestMatch(in: "emails on Friday", preferring: .past)?.range.firstDay == "2026-12-18")
        #expect(resolver.bestMatch(in: "meetings on Friday", preferring: .upcoming)?.range.firstDay == "2026-12-25")
    }

    // MARK: Review regressions: ordinary English is not a date

    @Test
    func anEarlyOrdinaryWordDoesNotHideTheRealPhrase() throws {
        let resolver = resolver()
        let question = "This may take a while… what did Riya send last week?"
        let match = try #require(resolver.bestMatch(in: question))
        #expect(match.phrase == "last week")
        #expect([match.range.firstDay, match.range.lastDay] == ["2026-12-14", "2026-12-20"])
        #expect(resolver.allMatches(in: question).map(\.phrase) == ["last week"])
    }

    @Test
    func ordinaryEnglishNamesNoDate() {
        let resolver = resolver()
        for question in [
            "photos in the sun",
            "notes on Jan's laptop",
            "interested in May's plan",
            "this may take a while",
            "next may be better",
            "the last march of the band",
            "it may rain",
            "what did Sat say",
        ] {
            #expect(resolver.allMatches(in: question).isEmpty, "\(question)")
        }
    }

    @Test
    func cuedForms() {
        let resolver = resolver()
        #expect(resolver.bestMatch(in: "photos on Sun")?.phrase == "on Sun")
        #expect(resolver.bestMatch(in: "lunch next wed")?.phrase == "next wed")
        #expect(resolver.bestMatch(in: "photos in March")?.phrase == "in March")
        #expect(resolver.bestMatch(in: "notes during May")?.phrase == "during May")
        #expect(resolver.bestMatch(in: "trip in Aug")?.phrase == "in Aug")
        #expect(resolver.bestMatch(in: "emails from last June")?.phrase == "last June")
        #expect(resolver.bestMatch(in: "invoices in June")?.phrase == "in June")
        #expect(resolver.bestMatch(in: "Jan 5 invoice")?.phrase == "Jan 5")
        #expect(resolver.bestMatch(in: "notes from March 2025")?.phrase == "March 2025")
    }

    @Test
    func possessivesOfDateWordsStayDates() throws {
        let resolver = resolver()
        let today = try #require(resolver.bestMatch(in: "what's on today's calendar?"))
        #expect(today.phrase == "on today's")
        #expect(today.range.firstDay == "2026-12-22")
        let lastWeek = try #require(resolver.bestMatch(in: "summarise last week’s emails"))
        #expect(lastWeek.phrase == "last week’s")
        #expect(lastWeek.range.firstDay == "2026-12-14")
        #expect(resolver.bestMatch(in: "notes from Friday's standup")?.range.firstDay == "2026-12-25")
    }

    @Test
    func theMostSpecificPhraseWins() throws {
        let resolver = resolver()
        let question = "photos from December, taken last week"
        #expect(resolver.allMatches(in: question).map(\.phrase) == ["December", "last week"])
        #expect(resolver.bestMatch(in: question)?.phrase == "last week")
        // Equally specific: the earliest.
        #expect(resolver.bestMatch(in: "today or tomorrow")?.phrase == "today")
        #expect(resolver.allMatches(in: "today or tomorrow").map(\.specificity) == [5, 5])
    }

    // MARK: Ambiguous next/last weekday

    @Test
    func nextAndLastWeekdayCarryTheOtherReading() throws {
        let resolver = resolver(firstWeekday: 2)
        // Today is Tuesday 22 December; the coming Friday is the 25th.
        let nextFriday = try #require(resolver.resolve("next friday"))
        #expect(nextFriday.firstDay == "2027-01-01")
        #expect(nextFriday.ambiguity?.kind == .nextWeekdayMeansNextWeek)
        #expect(nextFriday.ambiguity?.alternative.start == instant("2026-12-25T00:00:00Z"))
        #expect(nextFriday.ambiguity?.alternative.end == instant("2026-12-26T00:00:00Z"))
        // The coming Monday is already in next week: one reading only.
        #expect(resolver.resolve("next monday")?.ambiguity == nil)

        // The latest Monday is this week's; last week's Monday is the 14th.
        let lastMonday = try #require(resolver.resolve("last monday"))
        #expect(lastMonday.firstDay == "2026-12-21")
        #expect(lastMonday.ambiguity?.kind == .lastWeekdayMeansLatest)
        #expect(lastMonday.ambiguity?.alternative.start == instant("2026-12-14T00:00:00Z"))
        // The latest Friday is last week's: one reading only.
        #expect(resolver.resolve("last friday")?.ambiguity == nil)

        #expect(resolver.resolve("friday")?.ambiguity == nil)
        #expect(resolver.resolve("this friday")?.ambiguity == nil)
        #expect(resolver.resolve("between today and next friday")?.ambiguity?.kind == .nextWeekdayMeansNextWeek)
        #expect(resolver.bestMatch(in: "lunch next friday")?.range.ambiguity?.kind == .nextWeekdayMeansNextWeek)
    }

    // MARK: Task 10: cues, compounds and ordinary words

    @Test
    func boundingWordsAreMonthAndYearCues() throws {
        let resolver = resolver()
        let since = try #require(resolver.bestMatch(in: "emails since June", preferring: .past))
        #expect(since.phrase == "June")
        #expect(since.bound == .since)
        #expect(since.range.firstDay == "2026-06-01")
        #expect(resolver.bestMatch(in: "notes before May", preferring: .past)?.bound == .before)
        #expect(resolver.bestMatch(in: "notes before May", preferring: .past)?.range.firstDay == "2026-05-01")
        #expect(resolver.bestMatch(in: "mail after March", preferring: .past)?.bound == .after)
        #expect(resolver.bestMatch(in: "mail after March", preferring: .past)?.range.firstDay == "2026-03-01")
        let from = try #require(resolver.bestMatch(in: "notes from August", preferring: .past))
        #expect(from.phrase == "August")
        #expect(from.bound == nil)
        #expect(from.range.firstDay == "2026-08-01")
        #expect(resolver.bestMatch(in: "emails from Dec", preferring: .past)?.range.firstDay == "2026-12-01")
        #expect(resolver.bestMatch(in: "notes from Sept", preferring: .past)?.range.firstDay == "2026-09-01")
        let year = try #require(resolver.bestMatch(in: "photos since 2024"))
        #expect(year.phrase == "2024")
        #expect(year.bound == .since)
        #expect([year.range.firstDay, year.range.lastDay] == ["2024-01-01", "2024-12-31"])
        let until = try #require(resolver.bestMatch(in: "reminders due until Friday"))
        #expect(until.bound == .until)
        #expect(until.range.firstDay == "2026-12-25")
        // "by" is not a cue: "a song by June", "written by May".
        #expect(resolver.bestMatch(in: "reminders due by Friday")?.bound == nil)
        #expect(resolver.allMatches(in: "a song by June").isEmpty)
        #expect(resolver.allMatches(in: "written by May").isEmpty)
        #expect(resolver.bestMatch(in: "notes until 3/4")?.bound == .until)
        // The bounding word is found but is not part of the phrase.
        let question = "anything since last week?"
        let match = try #require(resolver.bestMatch(in: question))
        #expect(match.phrase == "last week")
        #expect(match.boundRange.map { String(question[$0]) } == "since")
    }

    @Test
    func aCueBeforeANameMonthMakesItAMonth() {
        // Since Task 10, "from" is a month cue: these name months.
        let resolver = resolver()
        #expect(resolver.allMatches(in: "emails from June").map(\.phrase) == ["June"])
        #expect(resolver.allMatches(in: "messages from April about August").map(\.phrase) == ["April"])
        #expect(resolver.allMatches(in: "notes from Mar").map(\.phrase) == ["Mar"])
    }

    @Test
    func modifiedMayAndMarchAreMonthsExceptTheVerb() {
        let resolver = resolver()
        #expect(resolver.bestMatch(in: "photos from last May")?.range.firstDay == "2026-05-01")
        #expect(resolver.bestMatch(in: "trip next March")?.range.firstDay == "2027-03-01")
        #expect(resolver.bestMatch(in: "budget this March")?.range.firstDay == "2026-03-01")
        #expect(resolver.bestMatch(in: "next may be better") == nil)
        #expect(resolver.bestMatch(in: "this may take a while") == nil)
        #expect(resolver.bestMatch(in: "the last march of the band") == nil)
        #expect(resolver.bestMatch(in: "what did I do in May I wonder")?.phrase == "in May")
    }

    @Test
    func compoundPhrasesNameOneRange() throws {
        let resolver = resolver()
        let june = try #require(resolver.bestMatch(in: "notes in June last year"))
        #expect(june.phrase == "in June last year")
        #expect([june.range.firstDay, june.range.lastDay] == ["2025-06-01", "2025-06-30"])
        #expect(resolver.allMatches(in: "notes in June last year").count == 1)
        #expect(resolver.bestMatch(in: "photos from June of next year")?.range.firstDay == "2027-06-01")

        let friday = try #require(resolver.bestMatch(in: "lunch on Friday next week"))
        #expect(friday.phrase == "on Friday next week")
        #expect([friday.range.firstDay, friday.range.lastDay] == ["2027-01-01", "2027-01-01"])
        #expect(friday.range.ambiguity == nil)
        #expect(resolver.bestMatch(in: "standup on Monday last week")?.range.firstDay == "2026-12-14")
        #expect(resolver.bestMatch(in: "lunch on Fri next week")?.range.firstDay == "2027-01-01")
        #expect(resolver.bestMatch(in: "party on 24 December last year")?.range.firstDay == "2025-12-24")
    }

    @Test
    func remainingOrdinaryEnglishNamesNoDate() {
        let resolver = resolver()
        for question in [
            "lunch on the sun deck",
            "what's on the sun",
            "May 5 people join?",
            "march 5 miles",
        ] {
            #expect(resolver.allMatches(in: question).isEmpty, "\(question)")
        }
        // A cue, a year or an ordinal still makes them dates.
        #expect(resolver.bestMatch(in: "meeting on May 5")?.range.firstDay == "2027-05-05")
        #expect(resolver.bestMatch(in: "meeting May 5th")?.range.firstDay == "2027-05-05")
        #expect(resolver.bestMatch(in: "meeting May 5 2026")?.range.firstDay == "2026-05-05")
        #expect(resolver.bestMatch(in: "lunch on Sun")?.range.firstDay == "2026-12-27")
        #expect(resolver.bestMatch(in: "lunch on the Friday")?.range.firstDay == "2026-12-25")
    }

    @Test
    func monthAndYearEndsAreTheStartOfTheNextPeriod() throws {
        // Paraguay skipped the midnight that began 1 October 2023 (00:00
        // became 01:00, UTC-4 to UTC-3).
        let asuncion = TimeZone(identifier: "America/Asuncion")!
        let resolver = resolver(now: instant("2023-12-15T12:00:00Z"), timeZone: asuncion)
        let october = try #require(resolver.resolve("October 2023"))
        #expect(october.start == instant("2023-10-01T04:00:00Z"))
        #expect(october.end == instant("2023-11-01T03:00:00Z"))
        let september = try #require(resolver.resolve("September 2023"))
        #expect(september.end == october.start)
        let year = try #require(resolver.resolve("2023"))
        #expect(year.start == instant("2023-01-01T03:00:00Z"))
        #expect(year.end == instant("2024-01-01T03:00:00Z"))
        #expect(year.granularity == .year)
    }
}

import Foundation
@testable import OtosKit
import Testing

struct RelativeDateTextTests {
    /// The day a date is read on as [year, month, day], the date as [year, month, day, hour],
    /// and the text it reads as.
    struct Case: Sendable, CustomTestStringConvertible {
        let now: [Int]
        let date: [Int]
        let expected: String

        var testDescription: String {
            expected
        }
    }

    static let cases: [Case] = [
        // Today and yesterday use named text, across a year's end too.
        Case(now: [2026, 6, 10], date: [2026, 6, 10, 1], expected: "Today"),
        Case(now: [2026, 6, 10], date: [2026, 6, 9, 23], expected: "Yesterday"),
        Case(now: [2026, 1, 1], date: [2025, 12, 31, 12], expected: "Yesterday"),
        // Two through six days ago use the last weekday.
        Case(now: [2026, 6, 10], date: [2026, 6, 8, 9], expected: "Last Monday"),
        Case(now: [2026, 6, 10], date: [2026, 6, 7, 9], expected: "Last Sunday"),
        Case(now: [2026, 6, 10], date: [2026, 6, 6, 9], expected: "Last Saturday"),
        Case(now: [2026, 6, 10], date: [2026, 6, 5, 9], expected: "Last Friday"),
        Case(now: [2026, 6, 10], date: [2026, 6, 4, 9], expected: "Last Thursday"),
        // Seven days ago and earlier in the same year use the month and day.
        Case(now: [2026, 6, 10], date: [2026, 6, 3, 12], expected: "June 3"),
        Case(now: [2026, 6, 10], date: [2026, 2, 14, 12], expected: "February 14"),
        // An older year adds the year; a future date is absolute.
        Case(now: [2026, 6, 10], date: [2022, 6, 5, 12], expected: "June 5, 2022"),
        Case(now: [2026, 6, 10], date: [2026, 6, 12, 12], expected: "June 12"),
    ]

    /// A date reads as Today or Yesterday (across a year's end too), as the last weekday two
    /// through six days back, as its month and day from seven days back in the same year or
    /// in the future, and with its year in an older year; "now" is noon.
    @Test(arguments: cases)
    func aDateReadsRelativeToToday(_ testCase: Case) throws {
        let calendar = fixedCalendar()
        let now = try fixedDate(year: testCase.now[0], month: testCase.now[1], day: testCase.now[2], hour: 12, calendar: calendar)
        let date = try fixedDate(
            year: testCase.date[0], month: testCase.date[1], day: testCase.date[2], hour: testCase.date[3], calendar: calendar
        )
        #expect(RelativeDateText.string(for: date, now: now, calendar: calendar) == testCase.expected)
    }
}

private func fixedCalendar() -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.locale = Locale(identifier: "en_US")
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    return calendar
}

private func fixedDate(
    year: Int,
    month: Int,
    day: Int,
    hour: Int,
    calendar: Calendar
) throws -> Date {
    try #require(calendar.date(from: DateComponents(
        calendar: calendar,
        timeZone: calendar.timeZone,
        year: year,
        month: month,
        day: day,
        hour: hour
    )))
}

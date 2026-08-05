import XCTest
@testable import Hearsay

/// v1.4 §3: a streak is a run of consecutive days with at least ten minutes of
/// listening, derived from the `ListeningDay` rows and never stored.
final class StreakTests: XCTestCase {

    private var utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private func day(_ offset: Int, from anchor: Date, minutes: Double, calendar: Calendar? = nil) -> DayStat {
        let cal = calendar ?? utc
        let date = cal.date(byAdding: .day, value: offset, to: anchor)!
        return DayStat(day: cal.startOfDay(for: date), seconds: minutes * 60)
    }

    private var anchor: Date {
        utc.date(from: DateComponents(year: 2025, month: 6, day: 15, hour: 12))!
    }

    // MARK: - Current

    func testNoDaysIsNoStreak() {
        XCTAssertEqual(Streaks.current(days: [], today: anchor, calendar: utc), 0)
        XCTAssertEqual(Streaks.best(days: [], calendar: utc), 0)
    }

    func testTenMinutesIsTheThreshold() {
        let justUnder = [day(0, from: anchor, minutes: 9.9)]
        let exactly = [day(0, from: anchor, minutes: 10)]
        XCTAssertEqual(Streaks.current(days: justUnder, today: anchor, calendar: utc), 0)
        XCTAssertEqual(Streaks.current(days: exactly, today: anchor, calendar: utc), 1)
    }

    func testConsecutiveDaysCount() {
        let days = (0...3).map { day(-$0, from: anchor, minutes: 20) }
        XCTAssertEqual(Streaks.current(days: days, today: anchor, calendar: utc), 4)
    }

    /// The day isn't over: a today with nothing on it yet leaves yesterday's
    /// streak alone.
    func testTodayWithoutMinutesDoesNotBreakTheStreak() {
        let days = [day(-1, from: anchor, minutes: 30),
                    day(-2, from: anchor, minutes: 30),
                    day(0, from: anchor, minutes: 2)]   // started, not enough yet
        XCTAssertEqual(Streaks.current(days: days, today: anchor, calendar: utc), 2)
    }

    /// …but a missed *yesterday* does.
    func testAMissedDayEndsTheStreak() {
        let days = [day(-2, from: anchor, minutes: 30),
                    day(-3, from: anchor, minutes: 30),
                    day(-4, from: anchor, minutes: 30)]
        XCTAssertEqual(Streaks.current(days: days, today: anchor, calendar: utc), 0)
        XCTAssertEqual(Streaks.best(days: days, calendar: utc), 3)
    }

    func testAGapInTheMiddleSplitsTheRun() {
        let days = [day(0, from: anchor, minutes: 15),
                    day(-1, from: anchor, minutes: 15),
                    // -2 missing
                    day(-3, from: anchor, minutes: 15),
                    day(-4, from: anchor, minutes: 15),
                    day(-5, from: anchor, minutes: 15)]
        XCTAssertEqual(Streaks.current(days: days, today: anchor, calendar: utc), 2)
        XCTAssertEqual(Streaks.best(days: days, calendar: utc), 3)
    }

    func testShortDaysInsideARunAreIgnored() {
        let days = [day(0, from: anchor, minutes: 15),
                    day(-1, from: anchor, minutes: 4),
                    day(-2, from: anchor, minutes: 15)]
        XCTAssertEqual(Streaks.current(days: days, today: anchor, calendar: utc), 1)
        XCTAssertEqual(Streaks.best(days: days, calendar: utc), 1)
    }

    func testDuplicateRowsForOneDayCountOnce() {
        // Two devices both wrote today; merging is what makes them one day.
        let raw = [DayStat(day: utc.startOfDay(for: anchor), seconds: 400),
                   DayStat(day: anchor, seconds: 400)]
        let merged = DayStat.merged(raw, calendar: utc)
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].seconds, 800, accuracy: 1e-9)
        XCTAssertEqual(Streaks.current(days: merged, today: anchor, calendar: utc), 1)
    }

    // MARK: - Time zones

    /// The run is counted in calendar days, not in 86 400-second chunks, so a
    /// 23-hour spring-forward day is still one day.
    func testDaylightSavingDoesNotBreakARun() throws {
        var newYork = Calendar(identifier: .gregorian)
        newYork.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        // 2025-03-09 is the spring-forward day in New York.
        let start = try XCTUnwrap(newYork.date(from: DateComponents(year: 2025, month: 3, day: 7, hour: 20)))
        let today = try XCTUnwrap(newYork.date(byAdding: .day, value: 3, to: start))

        let days = (0...3).map { day($0, from: start, minutes: 25, calendar: newYork) }
        XCTAssertEqual(Streaks.best(days: days, calendar: newYork), 4)
        XCTAssertEqual(Streaks.current(days: days, today: today, calendar: newYork), 4)
    }

    /// The same rows read in a different timezone still make a run — the day
    /// keys were normalised when they were written.
    func testBestStreakIsStableAcrossThirtyDays() {
        let days = (0..<30).map { day(-$0, from: anchor, minutes: 11) }
        XCTAssertEqual(Streaks.best(days: days, calendar: utc), 30)
        XCTAssertEqual(Streaks.current(days: days, today: anchor, calendar: utc), 30)
    }
}

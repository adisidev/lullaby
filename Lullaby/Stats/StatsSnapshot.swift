import Foundation

// MARK: - Streaks

/// Streaks are *derived*, never stored: a run of consecutive calendar days
/// each carrying at least `minimumSeconds` of listening (v1.4 §3).
enum Streaks {
    /// Ten minutes.
    static let minimumSeconds: Double = 600

    static func qualifies(_ stat: DayStat) -> Bool { stat.seconds >= minimumSeconds }

    /// The streak the user is *currently* on.
    ///
    /// A today with no minutes yet does not break it — the day isn't over.
    /// The run is therefore anchored at today if today qualifies, and at
    /// yesterday otherwise; anything older than yesterday means the streak has
    /// already lapsed and the answer is 0.
    static func current(days: [DayStat], today: Date, calendar: Calendar) -> Int {
        let qualifying = Set(days.filter(qualifies).map { calendar.startOfDay(for: $0.day) })
        guard !qualifying.isEmpty else { return 0 }

        let start = calendar.startOfDay(for: today)
        var cursor: Date
        if qualifying.contains(start) {
            cursor = start
        } else if let yesterday = calendar.date(byAdding: .day, value: -1, to: start),
                  qualifying.contains(calendar.startOfDay(for: yesterday)) {
            cursor = calendar.startOfDay(for: yesterday)
        } else {
            return 0
        }

        var length = 0
        while qualifying.contains(cursor) {
            length += 1
            guard let previous = calendar.date(byAdding: .day, value: -1, to: cursor) else { break }
            cursor = calendar.startOfDay(for: previous)
        }
        return length
    }

    /// The longest run ever recorded, today's included.
    static func best(days: [DayStat], calendar: Calendar) -> Int {
        let sorted = days.filter(qualifies)
            .map { calendar.startOfDay(for: $0.day) }
            .reduce(into: Set<Date>()) { $0.insert($1) }
            .sorted()
        guard !sorted.isEmpty else { return 0 }

        var best = 1
        var run = 1
        for index in 1..<sorted.count {
            // `dateComponents(.day)` rather than a 86 400 s subtraction, so a
            // DST transition (a 23- or 25-hour day) still reads as one day.
            let gap = calendar.dateComponents([.day], from: sorted[index - 1], to: sorted[index]).day ?? 0
            run = gap == 1 ? run + 1 : 1
            best = Swift.max(best, run)
        }
        return best
    }
}

// MARK: - Snapshot

/// Everything an achievement criterion — or `StatsView` — is allowed to look
/// at. Built once per evaluation from the `ListeningDay` rows plus a couple of
/// library counts; entirely a value type, so the whole catalog is unit
/// testable without SwiftData.
struct StatsSnapshot {
    /// Merged and sorted ascending.
    let days: [DayStat]
    /// Books the user has ever listened to (not merely imported).
    let booksStarted: Int
    /// Start of "today" in `calendar`.
    let today: Date
    let calendar: Calendar

    let totalSeconds: Double
    let totalWords: Int
    let booksFinished: Int
    let rsvpSeconds: Double
    /// Best wpm sustained over a continuous minute or more, all time.
    let topSustainedWPM: Double
    /// Longest continuous stretch at ≥ 600 wpm, all time.
    let longestFastRunSeconds: Double
    let maxFinishedBookPages: Int
    let maxFinishedBookWords: Int
    let didFinishABookInOneDay: Bool
    /// Union of the per-day hour masks: bit `h` set if the user has ever
    /// listened during local hour `h`.
    let hoursMask: Int

    let currentStreak: Int
    let bestStreak: Int

    /// `autoupdatingCurrent`, so a snapshot built after a timezone change
    /// agrees with the day keys `StatsRecorder` is writing. Tests inject fixed
    /// calendars and are unaffected.
    init(days: [DayStat],
         booksStarted: Int = 0,
         today: Date = Date(),
         calendar: Calendar = .autoupdatingCurrent) {
        let merged = DayStat.merged(days, calendar: calendar)
        self.days = merged
        self.booksStarted = booksStarted
        self.today = calendar.startOfDay(for: today)
        self.calendar = calendar

        var seconds = 0.0
        var words = 0
        var finished = 0
        var rsvp = 0.0
        var topWPM = 0.0
        var fastRun = 0.0
        var pages = 0
        var bookWords = 0
        var oneDay = false
        var hours = 0
        for stat in merged {
            seconds += stat.seconds
            words += stat.words
            finished += stat.booksFinished
            rsvp += stat.rsvpSeconds
            topWPM = Swift.max(topWPM, stat.topWPM)
            fastRun = Swift.max(fastRun, stat.fastRunSeconds)
            pages = Swift.max(pages, stat.maxFinishedBookPages)
            bookWords = Swift.max(bookWords, stat.maxFinishedBookWords)
            oneDay = oneDay || stat.finishedBookInOneDay
            hours |= stat.hoursMask
        }
        self.totalSeconds = seconds
        self.totalWords = words
        self.booksFinished = finished
        self.rsvpSeconds = rsvp
        self.topSustainedWPM = topWPM
        self.longestFastRunSeconds = fastRun
        self.maxFinishedBookPages = pages
        self.maxFinishedBookWords = bookWords
        self.didFinishABookInOneDay = oneDay
        self.hoursMask = hours

        self.currentStreak = Streaks.current(days: merged, today: today, calendar: calendar)
        self.bestStreak = Streaks.best(days: merged, calendar: calendar)
    }

    static let empty = StatsSnapshot(days: [])

    // MARK: Readouts for StatsView

    func stat(on day: Date) -> DayStat? {
        let key = calendar.startOfDay(for: day)
        return days.first { $0.day == key }
    }

    var todayStat: DayStat { stat(on: today) ?? DayStat(day: today) }

    /// The last `count` days ending today, zero-filled — a bar chart needs the
    /// empty days as much as the full ones.
    func recentDays(_ count: Int) -> [DayStat] {
        guard count > 0 else { return [] }
        let byDay = Dictionary(uniqueKeysWithValues: days.map { ($0.day, $0) })
        return (0..<count).reversed().compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: today) else { return nil }
            let key = calendar.startOfDay(for: date)
            return byDay[key] ?? DayStat(day: key)
        }
    }

    /// Rolling seven days (today and the six before it), which is what people
    /// mean by "this week" on a stats screen.
    var weekSeconds: Double { recentDays(7).reduce(0) { $0 + $1.seconds } }
    var weekWords: Int { recentDays(7).reduce(0) { $0 + $1.words } }

    /// Local hours the user has ever listened during, ascending.
    var hoursListened: [Int] { (0..<24).filter { hoursMask & (1 << $0) != 0 } }

    func didListen(inHours range: ClosedRange<Int>) -> Bool {
        range.contains { hoursMask & (1 << $0) != 0 }
    }
}

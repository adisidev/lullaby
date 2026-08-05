import Foundation
import SwiftData

/// One day of listening (v1.4 §3).
///
/// Same CloudKit rules as `Book`/`Folder`: every property has a default, none
/// is unique, and there are no relationships at all. `day` is the *local*
/// start-of-day at the moment the row was written and is never rewritten if
/// the user later changes timezone — a day already lived is a day already
/// lived.
///
/// There is deliberately no unique constraint on `day`, so two devices can
/// both create today's row and CloudKit will happily mirror both. Everything
/// that reads these rows goes through `DayStat.merged(_:)`, which coalesces
/// duplicates (sums the totals, maxes the maxima, ORs the flags).
@Model
final class ListeningDay {
    /// Start of day, in the calendar/timezone that was current when the first
    /// listening of that day was flushed.
    var day: Date = Date()
    /// Wall-clock seconds spent listening, gaps over 5 s excluded.
    var seconds: Double = 0
    var words: Int = 0
    var booksFinished: Int = 0
    /// Of `seconds`, how many were spent with RSVP on screen.
    var rsvpSeconds: Double = 0
    /// Best words-per-minute *sustained* over a continuous stretch of at
    /// least `StatsRecorder.sustainedRunMinimumSeconds`.
    var topWPM: Double = 0
    /// Longest continuous stretch listened at ≥ 600 wpm.
    var fastRunSeconds: Double = 0
    /// Bit `h` set when some listening happened during local hour `h`.
    var hoursMask: Int = 0
    /// Page count of the longest book finished on this day (0 for formats
    /// without pages, e.g. EPUB).
    var maxFinishedBookPages: Int = 0
    /// Word count of the longest book finished on this day.
    var maxFinishedBookWords: Int = 0
    /// A book was both started and finished on this day.
    var finishedBookInOneDay: Bool = false

    init(day: Date = Date(),
         seconds: Double = 0,
         words: Int = 0,
         booksFinished: Int = 0,
         rsvpSeconds: Double = 0,
         topWPM: Double = 0,
         fastRunSeconds: Double = 0,
         hoursMask: Int = 0,
         maxFinishedBookPages: Int = 0,
         maxFinishedBookWords: Int = 0,
         finishedBookInOneDay: Bool = false) {
        self.day = day
        self.seconds = seconds
        self.words = words
        self.booksFinished = booksFinished
        self.rsvpSeconds = rsvpSeconds
        self.topWPM = topWPM
        self.fastRunSeconds = fastRunSeconds
        self.hoursMask = hoursMask
        self.maxFinishedBookPages = maxFinishedBookPages
        self.maxFinishedBookWords = maxFinishedBookWords
        self.finishedBookInOneDay = finishedBookInOneDay
    }
}

/// One unlocked achievement. Rows are only ever inserted, never updated, so an
/// achievement can't be un-earned and the banner can't be shown twice.
@Model
final class AchievementState {
    var achievementID: String = ""
    var unlockedAt: Date = Date()

    init(achievementID: String = "", unlockedAt: Date = Date()) {
        self.achievementID = achievementID
        self.unlockedAt = unlockedAt
    }
}

// MARK: - The value type everything else reads

/// A `ListeningDay` as a plain value, so streaks, snapshots and achievement
/// criteria are all pure functions that can be tested without a model
/// container.
struct DayStat: Equatable {
    var day: Date
    var seconds: Double = 0
    var words: Int = 0
    var booksFinished: Int = 0
    var rsvpSeconds: Double = 0
    var topWPM: Double = 0
    var fastRunSeconds: Double = 0
    var hoursMask: Int = 0
    var maxFinishedBookPages: Int = 0
    var maxFinishedBookWords: Int = 0
    var finishedBookInOneDay: Bool = false

    var minutes: Double { seconds / 60 }

    /// Folds `other` into this row. Totals add, maxima max, flags OR — the
    /// semantics that make two mirrored copies of "today" behave like one.
    mutating func absorb(_ other: DayStat) {
        seconds += other.seconds
        words += other.words
        booksFinished += other.booksFinished
        rsvpSeconds += other.rsvpSeconds
        topWPM = Swift.max(topWPM, other.topWPM)
        fastRunSeconds = Swift.max(fastRunSeconds, other.fastRunSeconds)
        hoursMask |= other.hoursMask
        maxFinishedBookPages = Swift.max(maxFinishedBookPages, other.maxFinishedBookPages)
        maxFinishedBookWords = Swift.max(maxFinishedBookWords, other.maxFinishedBookWords)
        finishedBookInOneDay = finishedBookInOneDay || other.finishedBookInOneDay
    }

    /// Coalesces rows that share a day key and returns them sorted ascending.
    static func merged(_ stats: [DayStat], calendar: Calendar) -> [DayStat] {
        var byDay: [Date: DayStat] = [:]
        for stat in stats {
            let key = calendar.startOfDay(for: stat.day)
            var normalized = stat
            normalized.day = key
            if var existing = byDay[key] {
                existing.absorb(normalized)
                byDay[key] = existing
            } else {
                byDay[key] = normalized
            }
        }
        return byDay.values.sorted { $0.day < $1.day }
    }
}

extension ListeningDay {
    var stat: DayStat {
        DayStat(day: day,
                seconds: seconds,
                words: words,
                booksFinished: booksFinished,
                rsvpSeconds: rsvpSeconds,
                topWPM: topWPM,
                fastRunSeconds: fastRunSeconds,
                hoursMask: hoursMask,
                maxFinishedBookPages: maxFinishedBookPages,
                maxFinishedBookWords: maxFinishedBookWords,
                finishedBookInOneDay: finishedBookInOneDay)
    }
}

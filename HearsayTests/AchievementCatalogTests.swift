import XCTest
@testable import Hearsay

/// v1.4 §3: the catalog is pure data over a `StatsSnapshot`, so every
/// criterion can be pinned to its threshold without a model container, a clock
/// or a synthesizer.
final class AchievementCatalogTests: XCTestCase {

    private var utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private var anchor: Date {
        utc.date(from: DateComponents(year: 2025, month: 6, day: 15, hour: 12))!
    }

    private func snapshot(_ days: [DayStat] = [], booksStarted: Int = 0) -> StatsSnapshot {
        StatsSnapshot(days: days, booksStarted: booksStarted, today: anchor, calendar: utc)
    }

    private func day(_ offset: Int = 0, _ configure: (inout DayStat) -> Void = { _ in }) -> DayStat {
        var stat = DayStat(day: utc.startOfDay(for: utc.date(byAdding: .day, value: offset, to: anchor)!))
        configure(&stat)
        return stat
    }

    private func isUnlocked(_ id: String, _ snapshot: StatsSnapshot) throws -> Bool {
        try XCTUnwrap(AchievementCatalog.achievement(id: id)).criterion(snapshot)
    }

    // MARK: - Shape of the catalog

    func testCatalogIsWellFormed() {
        XCTAssertEqual(AchievementCatalog.all.count, 16, "the spec asks for 12–16")
        XCTAssertEqual(Set(AchievementCatalog.all.map(\.id)).count, AchievementCatalog.all.count,
                       "ids must be unique — they are the primary key of AchievementState")
        for achievement in AchievementCatalog.all {
            XCTAssertFalse(achievement.title.isBlank)
            XCTAssertFalse(achievement.detail.isBlank, "a locked tile shows the detail as its hint")
            XCTAssertFalse(achievement.symbol.isBlank)
        }
    }

    func testNothingIsUnlockedByAnEmptySnapshot() {
        let empty = snapshot()
        for achievement in AchievementCatalog.all {
            XCTAssertFalse(achievement.criterion(empty), "\(achievement.id) unlocked on an empty library")
        }
    }

    // MARK: - Firsts

    func testFirsts() throws {
        XCTAssertFalse(try isUnlocked("first.started", snapshot()))
        XCTAssertTrue(try isUnlocked("first.started", snapshot(booksStarted: 1)))

        let finished = snapshot([day { $0.booksFinished = 1 }])
        XCTAssertFalse(try isUnlocked("first.finished", snapshot()))
        XCTAssertTrue(try isUnlocked("first.finished", finished))
    }

    // MARK: - Volume

    func testWordTiers() throws {
        let almost = snapshot([day { $0.words = 9_999 }])
        XCTAssertFalse(try isUnlocked("words.10k", almost))
        XCTAssertTrue(try isUnlocked("words.10k", snapshot([day { $0.words = 10_000 }])))

        // Tiers accumulate across days.
        let spread = snapshot([day(-1) { $0.words = 60_000 }, day { $0.words = 40_000 }])
        XCTAssertTrue(try isUnlocked("words.100k", spread))
        XCTAssertFalse(try isUnlocked("words.1m", spread))
        XCTAssertTrue(try isUnlocked("words.1m", snapshot([day { $0.words = 1_000_000 }])))
    }

    func testHourTiers() throws {
        let oneHour = snapshot([day { $0.seconds = 3600 }])
        XCTAssertTrue(try isUnlocked("hours.1", oneHour))
        XCTAssertFalse(try isUnlocked("hours.10", oneHour))
        XCTAssertFalse(try isUnlocked("hours.1", snapshot([day { $0.seconds = 3599 }])))
        XCTAssertTrue(try isUnlocked("hours.10", snapshot([day { $0.seconds = 36_000 }])))
        XCTAssertTrue(try isUnlocked("hours.100", snapshot([day { $0.seconds = 360_000 }])))
    }

    // MARK: - Streaks

    func testStreakTiers() throws {
        let threeDays = snapshot((0..<3).map { offset in day(-offset) { $0.seconds = 700 } })
        XCTAssertTrue(try isUnlocked("streak.3", threeDays))
        XCTAssertFalse(try isUnlocked("streak.7", threeDays))

        let sevenDays = snapshot((0..<7).map { offset in day(-offset) { $0.seconds = 700 } })
        XCTAssertTrue(try isUnlocked("streak.7", sevenDays))
        XCTAssertFalse(try isUnlocked("streak.30", sevenDays))

        let month = snapshot((0..<30).map { offset in day(-offset) { $0.seconds = 700 } })
        XCTAssertTrue(try isUnlocked("streak.30", month))

        // Streak achievements read the *best* streak, so one lapsed month
        // still counts long after it ended.
        let lapsed = snapshot((5..<12).map { offset in day(-offset) { $0.seconds = 700 } })
        XCTAssertEqual(lapsed.currentStreak, 0)
        XCTAssertTrue(try isUnlocked("streak.7", lapsed))
    }

    // MARK: - Behaviour

    func testDoorstopperTakesPagesOrWords() throws {
        XCTAssertFalse(try isUnlocked("book.long", snapshot([day { $0.maxFinishedBookPages = 499 }])))
        XCTAssertTrue(try isUnlocked("book.long", snapshot([day { $0.maxFinishedBookPages = 500 }])))
        // EPUBs have no pages: 250 words a page stands in.
        XCTAssertTrue(try isUnlocked("book.long", snapshot([day { $0.maxFinishedBookWords = 125_000 }])))
        XCTAssertFalse(try isUnlocked("book.long", snapshot([day { $0.maxFinishedBookWords = 124_999 }])))
    }

    func testSpeedReaderNeedsTenSustainedMinutes() throws {
        XCTAssertFalse(try isUnlocked("speed.600", snapshot([day { $0.fastRunSeconds = 599 }])))
        XCTAssertTrue(try isUnlocked("speed.600", snapshot([day { $0.fastRunSeconds = 600 }])))
        // The run has to be one run: two five-minute stretches on two days is
        // not ten minutes straight.
        let split = snapshot([day(-1) { $0.fastRunSeconds = 300 }, day { $0.fastRunSeconds = 300 }])
        XCTAssertFalse(try isUnlocked("speed.600", split))
    }

    func testOneSittingAndRSVPAndSmallHours() throws {
        XCTAssertTrue(try isUnlocked("book.oneday", snapshot([day { $0.finishedBookInOneDay = true }])))
        XCTAssertFalse(try isUnlocked("book.oneday", snapshot([day { $0.booksFinished = 3 }])))

        XCTAssertFalse(try isUnlocked("rsvp.10", snapshot([day { $0.rsvpSeconds = 599 }])))
        // RSVP minutes accumulate across days.
        XCTAssertTrue(try isUnlocked("rsvp.10", snapshot([day(-1) { $0.rsvpSeconds = 300 },
                                                          day { $0.rsvpSeconds = 300 }])))

        XCTAssertFalse(try isUnlocked("night.owl", snapshot([day { $0.hoursMask = 1 << 9 }])))
        XCTAssertTrue(try isUnlocked("night.owl", snapshot([day { $0.hoursMask = 1 << 0 }])))
        XCTAssertTrue(try isUnlocked("night.owl", snapshot([day { $0.hoursMask = 1 << 6 }])))
        XCTAssertFalse(try isUnlocked("night.owl", snapshot([day { $0.hoursMask = 1 << 7 }])),
                       "seven in the morning is no longer a small hour")
    }

    // MARK: - Unlocking

    func testNewlyUnlockedSkipsWhatIsAlreadyEarned() {
        let snapshot = snapshot([day { $0.words = 10_000 }], booksStarted: 1)
        let first = AchievementCatalog.newlyUnlocked(in: snapshot, given: [])
        XCTAssertEqual(Set(first.map(\.id)), ["first.started", "words.10k"])

        let second = AchievementCatalog.newlyUnlocked(in: snapshot, given: Set(first.map(\.id)))
        XCTAssertTrue(second.isEmpty, "an achievement is never handed out twice")
    }

    // MARK: - Progress on locked tiles

    func testTieredAchievementsReportProgress() throws {
        let snapshot = snapshot([day { $0.words = 4_200; $0.seconds = 1_800; $0.rsvpSeconds = 180 },
                                 day(-1) { $0.seconds = 700; $0.fastRunSeconds = 300 }])

        let words = try XCTUnwrap(AchievementCatalog.achievement(id: "words.10k")?.progress)(snapshot)
        XCTAssertEqual(words.fraction, 0.42, accuracy: 1e-9)
        XCTAssertTrue(words.caption.contains("10,000"), words.caption)

        let hours = try XCTUnwrap(AchievementCatalog.achievement(id: "hours.1")?.progress)(snapshot)
        XCTAssertEqual(hours.fraction, 2_500.0 / 3_600.0, accuracy: 1e-9)

        let rsvp = try XCTUnwrap(AchievementCatalog.achievement(id: "rsvp.10")?.progress)(snapshot)
        XCTAssertEqual(rsvp.caption, "3 of 10 minutes")

        let fast = try XCTUnwrap(AchievementCatalog.achievement(id: "speed.600")?.progress)(snapshot)
        XCTAssertEqual(fast.fraction, 0.5, accuracy: 1e-9)

        // Both days clear ten minutes, so the best streak so far is two.
        let streak = try XCTUnwrap(AchievementCatalog.achievement(id: "streak.3")?.progress)(snapshot)
        XCTAssertEqual(streak.caption, "2 of 3 days")
    }

    /// Progress never runs past its own tier, so a locked tile can't read 400%.
    func testProgressIsClampedToItsTier() throws {
        let huge = snapshot([day { $0.words = 5_000_000; $0.seconds = 500_000 }])
        for id in ["words.10k", "words.100k", "hours.1", "hours.10", "streak.3", "rsvp.10", "speed.600"] {
            guard let progress = AchievementCatalog.achievement(id: id)?.progress else {
                return XCTFail("\(id) lost its progress closure")
            }
            XCTAssertLessThanOrEqual(progress(huge).fraction, 1)
            XCTAssertGreaterThanOrEqual(progress(huge).fraction, 0)
        }
    }

    /// The all-or-nothing ones get no bar: "finish a book" is not 40% done.
    func testAllOrNothingAchievementsHaveNoProgress() {
        for id in ["first.started", "first.finished", "book.long", "book.oneday", "night.owl"] {
            XCTAssertNil(AchievementCatalog.achievement(id: id)?.progress, id)
        }
    }

    // MARK: - Chart accessibility

    /// A streak-qualifying day is a shade of the tint and a dot on screen;
    /// VoiceOver has to hear it said.
    @MainActor
    func testChartValuesSpeakTheStreakFlag() {
        let quiet = DayStat(day: anchor, seconds: 300)
        let full = DayStat(day: anchor, seconds: 1_440)
        XCTAssertEqual(StatsView.dayValue(quiet), "5 minutes")
        XCTAssertEqual(StatsView.dayValue(full), "24 minutes, streak day")
        XCTAssertEqual(StatsView.dayValue(DayStat(day: anchor, seconds: 60)), "1 minute")
    }

    // MARK: - Snapshot arithmetic

    func testSnapshotAggregates() {
        let snapshot = snapshot([
            day(-1) { $0.seconds = 600; $0.words = 1_500; $0.topWPM = 320; $0.hoursMask = 1 << 2 },
            day { $0.seconds = 900; $0.words = 2_500; $0.topWPM = 180; $0.hoursMask = 1 << 22 }
        ])
        XCTAssertEqual(snapshot.totalSeconds, 1500, accuracy: 1e-9)
        XCTAssertEqual(snapshot.totalWords, 4_000)
        XCTAssertEqual(snapshot.topSustainedWPM, 320, accuracy: 1e-9, "maxima max, they don't add")
        XCTAssertEqual(snapshot.hoursListened, [2, 22])
        XCTAssertEqual(snapshot.todayStat.seconds, 900, accuracy: 1e-9)
        XCTAssertEqual(snapshot.weekSeconds, 1500, accuracy: 1e-9)
        XCTAssertEqual(snapshot.recentDays(14).count, 14, "the chart needs the empty days too")
        XCTAssertEqual(snapshot.recentDays(14).last?.seconds ?? 0, 900, accuracy: 1e-9)
    }

    func testWeekIsARollingSeven() {
        let old = snapshot([day(-8) { $0.seconds = 1000 }, day { $0.seconds = 100 }])
        XCTAssertEqual(old.totalSeconds, 1100, accuracy: 1e-9)
        XCTAssertEqual(old.weekSeconds, 100, accuracy: 1e-9)
    }
}

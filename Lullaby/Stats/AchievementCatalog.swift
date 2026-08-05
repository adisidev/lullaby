import Foundation

/// How far along a locked achievement the user is. Only the tiered ones — the
/// ones where "keep going" is meaningful — have it; "finish a book" either has
/// happened or hasn't.
struct AchievementProgress: Equatable {
    /// 0…1, already clamped.
    let fraction: Double
    /// "4,200 of 10,000 words".
    let caption: String

    init(_ current: Double, of target: Double, caption: String) {
        self.fraction = target > 0 ? Swift.min(1, Swift.max(0, current / target)) : 0
        self.caption = caption
    }
}

/// One earnable achievement. Pure data plus a criterion closure over a
/// `StatsSnapshot` — no view, no storage, no clock of its own — so the whole
/// catalog can be evaluated in a unit test against a hand-built snapshot.
struct Achievement: Identifiable, Hashable {
    let id: String
    let title: String
    /// Shown under the title: the hint while locked, the description once
    /// unlocked. Phrased as the thing you have to do.
    let detail: String
    /// SF Symbol.
    let symbol: String
    let criterion: (StatsSnapshot) -> Bool
    /// Where the user has got to, for the bar on a locked tile. `nil` — the
    /// default — means the achievement is all-or-nothing and gets no bar.
    /// (A `var` purely so the memberwise initializer offers it; nothing
    /// mutates an achievement.)
    var progress: ((StatsSnapshot) -> AchievementProgress)? = nil

    static func == (lhs: Achievement, rhs: Achievement) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    func isUnlocked(by snapshot: StatsSnapshot) -> Bool { criterion(snapshot) }
}

/// The 16 achievements of v1.4 §3, in display order: firsts, volume, streaks,
/// then the behavioural ones.
enum AchievementCatalog {

    // Thresholds are named so the tests can't drift from the criteria.
    static let wordTiers = [10_000, 100_000, 1_000_000]
    static let hourTiers = [1.0, 10.0, 100.0]
    static let streakTiers = [3, 7, 30]
    /// "A ≥ 500 page book". EPUBs have no pages, so a word count stands in at
    /// a conventional 250 words a page.
    static let longBookPages = 500
    static let longBookWords = 125_000
    /// "Listen at ≥ 600 wpm for 10 minutes."
    static let fastWPM: Double = 600
    static let fastRunSeconds: Double = 600
    static let rsvpSeconds: Double = 600
    /// "Before 7am or after midnight" — local hours 0…6.
    static let smallHours = 0...6

    static let all: [Achievement] = [
        // Firsts
        Achievement(id: "first.started",
                    title: "First Page",
                    detail: "Start listening to your first book.",
                    symbol: "book",
                    criterion: { $0.booksStarted >= 1 }),
        Achievement(id: "first.finished",
                    title: "The End",
                    detail: "Finish a book.",
                    symbol: "book.closed",
                    criterion: { $0.booksFinished >= 1 }),

        // Volume — words
        Achievement(id: "words.10k",
                    title: "Ten Thousand Words",
                    detail: "Hear 10,000 words.",
                    symbol: "textformat",
                    criterion: { $0.totalWords >= wordTiers[0] },
                    progress: { wordProgress($0, tier: 0) }),
        Achievement(id: "words.100k",
                    title: "A Hundred Thousand",
                    detail: "Hear 100,000 words.",
                    symbol: "textformat.size",
                    criterion: { $0.totalWords >= wordTiers[1] },
                    progress: { wordProgress($0, tier: 1) }),
        Achievement(id: "words.1m",
                    title: "Millionaire",
                    detail: "Hear 1,000,000 words.",
                    symbol: "crown",
                    criterion: { $0.totalWords >= wordTiers[2] },
                    progress: { wordProgress($0, tier: 2) }),

        // Volume — hours
        Achievement(id: "hours.1",
                    title: "An Hour In",
                    detail: "Listen for one hour.",
                    symbol: "clock",
                    criterion: { $0.totalSeconds >= hourTiers[0] * 3600 },
                    progress: { hourProgress($0, tier: 0) }),
        Achievement(id: "hours.10",
                    title: "Ten Hours",
                    detail: "Listen for ten hours.",
                    symbol: "clock.arrow.circlepath",
                    criterion: { $0.totalSeconds >= hourTiers[1] * 3600 },
                    progress: { hourProgress($0, tier: 1) }),
        Achievement(id: "hours.100",
                    title: "A Hundred Hours",
                    detail: "Listen for a hundred hours.",
                    symbol: "hourglass",
                    criterion: { $0.totalSeconds >= hourTiers[2] * 3600 },
                    progress: { hourProgress($0, tier: 2) }),

        // Streaks
        Achievement(id: "streak.3",
                    title: "Three in a Row",
                    detail: "Listen ten minutes a day, three days running.",
                    symbol: "flame",
                    criterion: { $0.bestStreak >= streakTiers[0] },
                    progress: { streakProgress($0, tier: 0) }),
        Achievement(id: "streak.7",
                    title: "A Full Week",
                    detail: "Listen ten minutes a day, seven days running.",
                    symbol: "flame.fill",
                    criterion: { $0.bestStreak >= streakTiers[1] },
                    progress: { streakProgress($0, tier: 1) }),
        Achievement(id: "streak.30",
                    title: "Thirty Days",
                    detail: "Listen ten minutes a day, thirty days running.",
                    symbol: "trophy",
                    criterion: { $0.bestStreak >= streakTiers[2] },
                    progress: { streakProgress($0, tier: 2) }),

        // Behaviour
        Achievement(id: "book.long",
                    title: "Doorstopper",
                    detail: "Finish a book of 500 pages or more.",
                    symbol: "books.vertical.fill",
                    criterion: {
                        $0.maxFinishedBookPages >= longBookPages
                            || $0.maxFinishedBookWords >= longBookWords
                    }),
        Achievement(id: "speed.600",
                    title: "Speed Reader",
                    detail: "Listen at 600 words a minute for ten minutes straight.",
                    symbol: "hare",
                    criterion: { $0.longestFastRunSeconds >= fastRunSeconds },
                    progress: {
                        minuteProgress($0.longestFastRunSeconds, of: fastRunSeconds)
                    }),
        Achievement(id: "book.oneday",
                    title: "One Sitting",
                    detail: "Start and finish a book on the same day.",
                    symbol: "sun.max",
                    criterion: { $0.didFinishABookInOneDay }),
        Achievement(id: "rsvp.10",
                    title: "Flash Reader",
                    detail: "Spend ten minutes in RSVP.",
                    symbol: "bolt.fill",
                    criterion: { $0.rsvpSeconds >= rsvpSeconds },
                    progress: { minuteProgress($0.rsvpSeconds, of: rsvpSeconds) }),
        Achievement(id: "night.owl",
                    title: "Small Hours",
                    detail: "Listen between midnight and seven in the morning.",
                    symbol: "moon.stars.fill",
                    criterion: { $0.didListen(inHours: smallHours) })
    ]

    static func achievement(id: String) -> Achievement? {
        all.first { $0.id == id }
    }

    // MARK: - Progress on the tiered achievements

    /// A tier is only worth a bar while it is the *next* one: showing 1 000 000
    /// words as "10,000 of 1,000,000" the moment somebody starts is dispiriting
    /// and useless. Everything here is capped at the tier itself, so a locked
    /// tile never reads over 100%.
    private static func wordProgress(_ snapshot: StatsSnapshot, tier: Int) -> AchievementProgress {
        let target = wordTiers[tier]
        return AchievementProgress(Double(snapshot.totalWords), of: Double(target),
                                   caption: "\(number(min(snapshot.totalWords, target))) of \(number(target)) words")
    }

    private static func hourProgress(_ snapshot: StatsSnapshot, tier: Int) -> AchievementProgress {
        let target = hourTiers[tier] * 3600
        return AchievementProgress(snapshot.totalSeconds, of: target,
                                   caption: "\(DurationFormatter.compact(min(snapshot.totalSeconds, target))) of \(DurationFormatter.compact(target))")
    }

    private static func streakProgress(_ snapshot: StatsSnapshot, tier: Int) -> AchievementProgress {
        let target = streakTiers[tier]
        let best = min(snapshot.bestStreak, target)
        return AchievementProgress(Double(snapshot.bestStreak), of: Double(target),
                                   caption: "\(best) of \(target) days")
    }

    private static func minuteProgress(_ seconds: Double, of target: Double) -> AchievementProgress {
        let done = Int((min(seconds, target) / 60).rounded(.down))
        return AchievementProgress(seconds, of: target,
                                   caption: "\(done) of \(Int(target / 60)) minutes")
    }

    private static let decimalFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter
    }()

    private static func number(_ value: Int) -> String {
        decimalFormatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    /// Every achievement `snapshot` satisfies that isn't in `unlocked`, in
    /// catalog order.
    static func newlyUnlocked(in snapshot: StatsSnapshot, given unlocked: Set<String>) -> [Achievement] {
        all.filter { !unlocked.contains($0.id) && $0.criterion(snapshot) }
    }
}

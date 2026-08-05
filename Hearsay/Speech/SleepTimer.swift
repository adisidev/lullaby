import Foundation

/// The sleep timer (v1.5 §G1). Falling asleep to a book being read aloud is
/// half the reason to have this app, and a book that reads on until dawn is a
/// book you have lost your place in.
///
/// Everything here is pure: what the engine keeps is a `Mode`, and every
/// question about it — has it fired, has it been abandoned, how long is left —
/// is answered by a static function that takes the clock as an argument. The
/// engine owns only the ticker and the `pause()` call.
enum SleepTimer {

    /// What the menu offers, in menu order.
    enum Option: Equatable, Hashable, Identifiable {
        case minutes(Int)
        case endOfChapter

        /// The minute choices the controls bar draws.
        static let minuteChoices = [5, 15, 30, 60]

        var id: String {
            switch self {
            case .minutes(let value): return "m\(value)"
            case .endOfChapter: return "chapter"
            }
        }

        var title: String {
            switch self {
            case .minutes(let value): return "\(value) minutes"
            case .endOfChapter: return "End of chapter"
            }
        }
    }

    /// What the engine is armed with.
    enum Mode: Equatable {
        case off
        /// Fires when the wall clock reaches `fireAt`.
        case clock(fireAt: Date)
        /// Fires at the first word boundary that lands outside `chapter`.
        /// `nil` for a book with no chapter structure, which then only ends
        /// with the book itself.
        case endOfChapter(chapter: Int?)

        var isArmed: Bool { self != .off }
    }

    enum Decision: Equatable {
        /// Nothing to do this tick.
        case wait
        /// Pause now.
        case fire
        /// Disarm without pausing: the timer was armed and then abandoned.
        case cancel
    }

    /// How long playback may sit paused before an armed clock timer is thrown
    /// away.
    ///
    /// Pausing by hand deliberately does *not* cancel the timer — the whole
    /// scenario is a user who stops interacting — but a timer armed on a book
    /// nobody then played must not fire in the middle of tomorrow afternoon.
    static let abandonedAfter: TimeInterval = 3600

    /// The one rule table. `pausedSince` is when playback last stopped, or nil
    /// while it is playing.
    static func decide(mode: Mode,
                       now: Date,
                       isPlaying: Bool,
                       pausedSince: Date?) -> Decision {
        guard mode.isArmed else { return .wait }
        if !isPlaying, let pausedSince, now.timeIntervalSince(pausedSince) > abandonedAfter {
            return .cancel
        }
        switch mode {
        case .off:
            return .wait
        case .clock(let fireAt):
            return now >= fireAt ? .fire : .wait
        case .endOfChapter:
            // Driven by word boundaries, not by the clock; see `crossedChapter`.
            return .wait
        }
    }

    /// True when the head has walked out of the chapter the timer was armed in.
    ///
    /// Deliberately asked only of *spoken* word boundaries: a seek is the user
    /// choosing where to listen, and it re-arms the timer rather than firing it.
    static func crossedChapter(mode: Mode, currentChapter: Int?) -> Bool {
        guard case .endOfChapter(let armed) = mode else { return false }
        guard let armed else { return false }
        guard let currentChapter else { return false }
        return currentChapter != armed
    }

    /// Seconds left on a clock timer, or nil when the mode has no countdown.
    static func remaining(mode: Mode, now: Date) -> TimeInterval? {
        guard case .clock(let fireAt) = mode else { return nil }
        return max(0, fireAt.timeIntervalSince(now))
    }

    /// "24:59" / "1:04:12" — a countdown, so seconds are shown.
    static func countdown(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let total = Int(seconds.rounded(.up))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, secs) }
        return String(format: "%d:%02d", minutes, secs)
    }

    /// What the menu button says it is doing, spelled out for VoiceOver and for
    /// the macOS tooltip.
    static func status(mode: Mode, remaining: TimeInterval?) -> String {
        switch mode {
        case .off:
            return "Sleep timer off"
        case .clock:
            guard let remaining, remaining > 0 else { return "Sleep timer" }
            return "Sleep timer, \(DurationFormatter.spoken(remaining)) left"
        case .endOfChapter:
            return "Sleep timer, pausing at the end of this chapter"
        }
    }
}

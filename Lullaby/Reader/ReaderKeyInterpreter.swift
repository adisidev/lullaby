import Foundation

/// The reader's key grammar: `[count] motion`, plus the four two-key
/// sequences (`gg`, `zz`, `m{a–z}`, `'{a–z}`).
///
/// Both key routes — `ReaderView`'s SwiftUI shortcut layer and
/// `ReaderPDFView`'s `keyDown`/`pressesBegan` — feed characters into one
/// instance of this, so a count typed over a PDF page and a count typed in the
/// text reader are the same count. It is deliberately *not* `@Observable`:
/// half-typed state must not redraw the reader.
///
/// Pending state expires lazily, on the next keystroke, rather than from a
/// timer: nothing is displayed while a sequence is half-typed, so there is
/// nothing to tick down, and `3` followed by a long pause and `w` has to mean
/// "one word" either way.
final class ReaderKeyInterpreter {

    /// What a resolved keystroke asks the reader to do. The two mark forms
    /// carry their slot letter, which is why this is a wider type than
    /// `ReaderKeyCommands.Command`.
    enum Action: Equatable {
        case command(ReaderKeyCommands.Command, count: Int)
        case setMark(Character)
        case jumpToMark(Character)

        var isRepeatable: Bool {
            switch self {
            case .command(let command, _): return command.isRepeatable
            case .setMark:                 return false
            case .jumpToMark:              return true
            }
        }

        /// Whether holding the key down should keep performing this. Setting or
        /// jumping to a mark is idempotent-but-noisy (it flashes a hint each
        /// time), so neither repeats.
        var allowsAutorepeat: Bool {
            switch self {
            case .command(let command, _): return command.allowsAutorepeat
            case .setMark, .jumpToMark:    return false
            }
        }
    }

    enum Outcome: Equatable {
        /// Resolved — run it.
        case perform(Action)
        /// Consumed as the start (or middle) of a longer command.
        case pending
        /// Nothing runs and the pending state is cleared. The two ways to get
        /// here are *not* the same thing and the reader treats them
        /// differently:
        ///
        /// - `byEscape: true` — the user pressed Esc, which also closes the
        ///   help overlay and the search field.
        /// - `byEscape: false` — a sequence that can't go anywhere (`m]`,
        ///   `gw`, `''`). It swallows the key and forgets the operator, and
        ///   that is all: a mistyped `m]` must not dismiss the panel the user
        ///   is reading.
        case cancelled(byEscape: Bool)
        /// Not the reader's key. Let it through to whoever is behind.
        case unhandled
    }

    static let escape: Character = "\u{1B}"
    /// How long a half-typed count or operator survives.
    static let pendingTimeout: TimeInterval = 0.6
    /// `999w` is already absurd; anything longer is a stuck key.
    private static let maximumCount = 999

    private let timeout: TimeInterval
    private let now: () -> Date

    private var pendingCount: Int?
    private var pendingOperator: Character?
    private var lastInputAt: Date = .distantPast

    /// `now` is injected so the timeout can be tested without sleeping.
    init(timeout: TimeInterval = ReaderKeyInterpreter.pendingTimeout,
         now: @escaping () -> Date = Date.init) {
        self.timeout = timeout
        self.now = now
    }

    // MARK: - State

    /// True when a count or an operator is half-typed *and* still live.
    var hasPendingInput: Bool {
        expireIfNeeded()
        return pendingCount != nil || pendingOperator != nil
    }

    /// The half-typed command, for a debug print or a future status pill.
    var pendingDescription: String? {
        expireIfNeeded()
        guard pendingCount != nil || pendingOperator != nil else { return nil }
        return (pendingCount.map(String.init) ?? "") + (pendingOperator.map(String.init) ?? "")
    }

    func reset() {
        pendingCount = nil
        pendingOperator = nil
    }

    // MARK: - Ownership

    /// Whether the reader should consume this character *right now*.
    ///
    /// This is the question `ReaderPDFView` really needs answered, and it is
    /// not a static one: the mark letters belong to the reader only while `m`
    /// or `'` is pending, and must fall through to `PDFView` otherwise.
    func owns(_ character: Character) -> Bool {
        expireIfNeeded()
        if ReaderKeyCommands.owns(character) { return true }
        if let pendingOperator,
           pendingOperator == ReaderKeyCommands.markSetOperator
            || pendingOperator == ReaderKeyCommands.markJumpOperator {
            return ReaderKeyCommands.isMarkLetter(character)
        }
        return false
    }

    // MARK: - Input

    func input(_ character: Character) -> Outcome {
        expireIfNeeded()

        if character == Self.escape {
            reset()
            return .cancelled(byEscape: true)
        }

        if let pending = pendingOperator {
            pendingOperator = nil
            let count = takeCount()
            switch pending {
            case ReaderKeyCommands.markSetOperator:
                guard ReaderKeyCommands.isMarkLetter(character) else { return .cancelled(byEscape: false) }
                return .perform(.setMark(character))
            case ReaderKeyCommands.markJumpOperator:
                guard ReaderKeyCommands.isMarkLetter(character) else { return .cancelled(byEscape: false) }
                return .perform(.jumpToMark(character))
            case "g":
                guard character == "g" else { return .cancelled(byEscape: false) }
                return .perform(.command(.bookStart, count: resolved(count, for: .bookStart)))
            case "z":
                guard character == "z" else { return .cancelled(byEscape: false) }
                return .perform(.command(.recenter, count: resolved(count, for: .recenter)))
            default:
                return .cancelled(byEscape: false)
            }
        }

        if character.isASCII, character.isNumber, let digit = character.wholeNumberValue {
            // vim's rule: `0` is a motion on its own, and a digit once a count
            // is already running — so `10w` moves ten words and `0` alone goes
            // to the start of the paragraph.
            if character == "0", pendingCount == nil {
                return .perform(.command(.paragraphStart, count: 1))
            }
            pendingCount = min(Self.maximumCount, (pendingCount ?? 0) * 10 + digit)
            touch()
            return .pending
        }

        if ReaderKeyCommands.operators.contains(character) {
            pendingOperator = character
            touch()
            return .pending
        }

        if let command = ReaderKeyCommands.command(for: character) {
            let count = takeCount()
            return .perform(.command(command, count: resolved(count, for: command)))
        }

        // An unknown key throws away whatever was half-typed, exactly as vim
        // does, and is then someone else's problem.
        reset()
        return .unhandled
    }

    // MARK: - Plumbing

    private func expireIfNeeded() {
        guard pendingCount != nil || pendingOperator != nil else { return }
        guard now().timeIntervalSince(lastInputAt) > timeout else { return }
        reset()
    }

    private func takeCount() -> Int {
        defer { pendingCount = nil }
        return max(1, pendingCount ?? 1)
    }

    /// A count only survives onto a command that takes one. The operator path
    /// has to apply the same rule as the direct one, or `3gg` and `3zz` smuggle
    /// a count past `acceptsCount`.
    private func resolved(_ count: Int, for command: ReaderKeyCommands.Command) -> Int {
        command.acceptsCount ? count : 1
    }

    private func touch() {
        lastInputAt = now()
    }
}

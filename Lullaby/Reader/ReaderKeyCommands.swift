import SwiftUI

/// The one table of bare-key reader shortcuts.
///
/// Two very different mechanisms need it and they must never disagree:
///
/// 1. SwiftUI `.keyboardShortcut(_, modifiers: [])` on a zero-size button
///    layer inside `ReaderView`, so the shortcuts also exist for the
///    extracted-text reader and for RSVP, where there is no `PDFView` at all.
/// 2. `ReaderPDFView`'s `keyDown` / `pressesBegan` override, because `PDFView`
///    otherwise eats space (page down), and would eat the vim keys too.
///
/// Both routes feed the same `ReaderKeyInterpreter` and land in the same
/// `ReaderView.perform(_:)`, so there is exactly one implementation of each
/// action and exactly one place counts and two-key sequences are resolved.
enum ReaderKeyCommands {

    enum Command: String, CaseIterable, Hashable {
        case playPause
        case nextWord
        case previousWord
        case nextSentence
        case previousSentence
        case nextParagraph
        case previousParagraph
        case nextChapter
        case previousChapter
        case forwardSeconds
        case backSeconds
        case paragraphStart
        case paragraphEnd
        case bookStart
        case bookEnd
        case speedUp
        case speedDown
        case openSearch
        case searchNext
        case searchPrevious
        case recenter
        case repeatLast
        case toggleHelp

        /// Every character that triggers this command directly. The first is
        /// the vim-canonical one; extras are the media-player synonyms (`j`/`k`
        /// for sentences, `h`/`l` for words) and the shifted twins of the speed
        /// keys, which are easy to hit by accident and should still work.
        ///
        /// Empty for the commands that are only reachable as a two-key
        /// sequence — see `sequence`.
        var characters: [Character] {
            switch self {
            case .playPause:         return [" "]
            case .nextWord:          return ["w", "l"]
            case .previousWord:      return ["b", "h"]
            case .nextSentence:      return [")", "j"]
            case .previousSentence:  return ["(", "k"]
            case .nextParagraph:     return ["}"]
            case .previousParagraph: return ["{"]
            case .nextChapter:       return ["]"]
            case .previousChapter:   return ["["]
            case .forwardSeconds:    return ["J"]
            case .backSeconds:       return ["K"]
            case .paragraphStart:    return ["0"]
            case .paragraphEnd:      return ["$"]
            case .bookStart:         return []
            case .bookEnd:           return ["G"]
            case .speedUp:           return ["=", "+"]
            case .speedDown:         return ["-", "_"]
            case .openSearch:        return ["/"]
            case .searchNext:        return ["n"]
            case .searchPrevious:    return ["N"]
            case .recenter:          return []
            case .repeatLast:        return ["."]
            case .toggleHelp:        return ["?"]
            }
        }

        /// The two-key sequence that resolves to this command, for the two
        /// that have one. `ReaderKeyInterpreter` owns the recognition; this is
        /// what the help overlay prints.
        var sequence: String? {
            switch self {
            case .bookStart: return "gg"
            case .recenter:  return "zz"
            default:         return nil
            }
        }

        /// True when a count prefix multiplies the command (`3w`, `2]`, `5J`).
        /// The jumps and the toggles ignore one.
        var acceptsCount: Bool {
            switch self {
            case .nextWord, .previousWord,
                 .nextSentence, .previousSentence,
                 .nextParagraph, .previousParagraph,
                 .nextChapter, .previousChapter,
                 .forwardSeconds, .backSeconds,
                 .speedUp, .speedDown,
                 .searchNext, .searchPrevious:
                return true
            default:
                return false
            }
        }

        /// True when holding the key down should keep firing it.
        ///
        /// Motions and the speed steps are cumulative, so a held key doing them
        /// repeatedly is exactly what the user asked for. Everything else is a
        /// toggle or opens something: at the OS repeat rate, a held space
        /// machine-guns play/pause and a held `?` flickers the overlay. Those
        /// fire once per physical press.
        var allowsAutorepeat: Bool {
            switch self {
            case .nextWord, .previousWord,
                 .nextSentence, .previousSentence,
                 .nextParagraph, .previousParagraph,
                 .nextChapter, .previousChapter,
                 .forwardSeconds, .backSeconds,
                 .speedUp, .speedDown,
                 .searchNext, .searchPrevious:
                return true
            default:
                return false
            }
        }

        /// True when `.` should replay it. Anything that opens a panel, toggles
        /// the transport or changes the speed is deliberately excluded — vim's
        /// `.` repeats a *change*, and here the analog is a movement.
        var isRepeatable: Bool {
            switch self {
            case .nextWord, .previousWord,
                 .nextSentence, .previousSentence,
                 .nextParagraph, .previousParagraph,
                 .nextChapter, .previousChapter,
                 .forwardSeconds, .backSeconds,
                 .paragraphStart, .paragraphEnd,
                 .bookStart, .bookEnd,
                 .searchNext, .searchPrevious:
                return true
            default:
                return false
            }
        }

        var title: String {
            switch self {
            case .playPause:         return "Play or pause"
            case .nextWord:          return "Next word"
            case .previousWord:      return "Previous word"
            case .nextSentence:      return "Next sentence"
            case .previousSentence:  return "Previous sentence"
            case .nextParagraph:     return "Next paragraph"
            case .previousParagraph: return "Previous paragraph"
            case .nextChapter:       return "Next chapter"
            case .previousChapter:   return "Previous chapter"
            case .forwardSeconds:    return "Forward \(Int(skipInterval)) seconds"
            case .backSeconds:       return "Back \(Int(skipInterval)) seconds"
            case .paragraphStart:    return "Start of paragraph"
            case .paragraphEnd:      return "End of paragraph"
            case .bookStart:         return "Start of book"
            case .bookEnd:           return "End of book"
            case .speedUp:           return "Speed up"
            case .speedDown:         return "Slow down"
            case .openSearch:        return "Search"
            case .searchNext:        return "Next match"
            case .searchPrevious:    return "Previous match"
            case .recenter:          return "Re-centre and follow"
            case .repeatLast:        return "Repeat the last motion"
            case .toggleHelp:        return "Keyboard help"
            }
        }

        /// What the help overlay prints in the key column.
        var keyLabel: String {
            if let sequence { return sequence }
            return characters.map { $0 == " " ? "space" : String($0) }.joined(separator: "  ")
        }

        var helpGroup: HelpGroup {
            switch self {
            case .playPause:
                return .transport
            case .nextWord, .previousWord,
                 .nextSentence, .previousSentence,
                 .nextParagraph, .previousParagraph,
                 .nextChapter, .previousChapter,
                 .forwardSeconds, .backSeconds:
                return .motion
            case .paragraphStart, .paragraphEnd, .bookStart, .bookEnd, .repeatLast:
                return .jumps
            case .speedUp, .speedDown:
                return .speed
            case .openSearch, .searchNext, .searchPrevious:
                return .find
            case .recenter, .toggleHelp:
                return .view
            }
        }
    }

    /// `J` / `K` step this far through the book.
    static let skipInterval: TimeInterval = 15
    /// `=` / `-` step the reading speed this far, in words per minute.
    static let speedStepWPM: Double = 10

    // MARK: - Operators (the first key of a two-key sequence)

    /// `m` and `'` take a mark letter; `g` and `z` take a repeat of themselves.
    static let markSetOperator: Character = "m"
    static let markJumpOperator: Character = "'"
    static let operators: Set<Character> = [markSetOperator, markJumpOperator, "g", "z"]

    /// The 26 mark slots, `a`–`z`.
    static func isMarkLetter(_ character: Character) -> Bool {
        guard let ascii = character.asciiValue else { return false }
        return ascii >= UInt8(ascii: "a") && ascii <= UInt8(ascii: "z")
    }

    // MARK: - The table

    private static let table: [Character: Command] = {
        var table: [Character: Command] = [:]
        for command in Command.allCases {
            for character in command.characters { table[character] = command }
        }
        return table
    }()

    /// Every character the reader claims *unconditionally*. Anything not in
    /// here — arrows, page up/down, home/end — is left to `PDFView` so browsing
    /// still works when follow-along is off.
    ///
    /// Digits are in: `1`–`9` always begin a count, and `0` is either the
    /// paragraph-start motion or the tail of one. The mark letters are *not* —
    /// they only become the reader's while `m` or `'` is pending, which is a
    /// question only `ReaderKeyInterpreter` can answer.
    static let ownedCharacters: Set<Character> = {
        var set = Set(table.keys)
        set.formUnion(operators)
        for digit in "123456789" { set.insert(digit) }
        return set
    }()

    /// What the SwiftUI shortcut layer registers **when there is no
    /// `ReaderPDFView` underneath** (the extracted-text reader, RSVP): a
    /// superset of `ownedCharacters` that also carries the 26 mark letters.
    /// `.keyboardShortcut` cannot be installed halfway through a sequence, so
    /// on that route they have to be claimed up front and the interpreter
    /// discards the presses that aren't meaningful yet.
    static let shortcutCharacters: [Character] = {
        var set = ownedCharacters
        for letter in "abcdefghijklmnopqrstuvwxyz" { set.insert(letter) }
        return set.sorted()
    }()

    /// What the SwiftUI shortcut layer registers **over a `PDFView`**: exactly
    /// the unconditionally-owned characters, and not the bare mark letters.
    ///
    /// This is what makes `ReaderKeyInterpreter`'s dynamic ownership reachable.
    /// A `.keyboardShortcut` wins before `keyDown` ever runs, so claiming all of
    /// `a`–`z` here would take them from `PDFView` permanently — the letters
    /// have to fall through to `ReaderPDFView.keyDown`, which asks the
    /// interpreter whether they are the reader's *right now*. `m` and `'`
    /// themselves are in `ownedCharacters`, so the sequence still starts on
    /// this route and finishes on the other one.
    static let pdfShortcutCharacters: [Character] = ownedCharacters.sorted()

    static func command(for character: Character) -> Command? {
        table[character]
    }

    static func owns(_ character: Character) -> Bool {
        ownedCharacters.contains(character)
    }

    static func title(forShortcut character: Character) -> String {
        if let command = command(for: character) { return command.title }
        switch character {
        case markSetOperator:  return "Set a mark"
        case markJumpOperator: return "Jump to a mark"
        case "g":              return "Start of book (gg)"
        case "z":              return "Re-centre (zz)"
        default:               return "Reader key \(character)"
        }
    }

    // MARK: - Help, generated from the table above

    enum HelpGroup: String, CaseIterable, Hashable {
        case transport = "Transport"
        case motion = "Motion"
        case jumps = "Jumps"
        case marks = "Marks"
        case find = "Find"
        case speed = "Speed"
        case view = "View"
    }

    struct HelpRow: Identifiable, Hashable {
        var keys: String
        var detail: String
        var id: String { keys + "\u{1}" + detail }
    }

    struct HelpSection: Identifiable, Hashable {
        var title: String
        var rows: [HelpRow]
        var id: String { title }
    }

    /// Rows the table cannot generate, because the keystrokes behind them carry
    /// modifiers and so are registered by the control they belong to
    /// (`ControlsBar`'s transport buttons) or by the shortcut layer directly
    /// (⌘F), not by the bare-key table.
    ///
    /// They are appended to their group the same way the mark rows are
    /// injected, so the overlay still describes everything the reader answers
    /// to and still cannot drift from a command's own title.
    private static let modifierHelpRows: [HelpGroup: [HelpRow]] = [
        .motion: [
            HelpRow(keys: "⌘ ← →", detail: "Previous / next chapter"),
            HelpRow(keys: "⌥⌘ ← →", detail: "Previous / next sentence"),
        ],
        .find: [
            HelpRow(keys: "⌘F", detail: "Search"),
        ],
    ]

    /// The `?` overlay's content. Derived from `Command.allCases` so it cannot
    /// drift from the table, plus the two mark forms, which take an argument
    /// and so aren't plain commands, plus the modifier rows above.
    static var helpSections: [HelpSection] {
        HelpGroup.allCases.compactMap { group in
            var rows = Command.allCases
                .filter { $0.helpGroup == group }
                .map { HelpRow(keys: $0.keyLabel, detail: $0.title) }
            if group == .marks {
                rows = [
                    HelpRow(keys: "m a–z", detail: "Set a mark at the current word"),
                    HelpRow(keys: "' a–z", detail: "Jump back to a mark"),
                ]
            }
            rows += modifierHelpRows[group] ?? []
            guard !rows.isEmpty else { return nil }
            return HelpSection(title: group.rawValue, rows: rows)
        }
    }

    /// The part of the grammar no single key can express.
    static let helpFootnotes: [String] = [
        "Prefix a motion with a count — 3w, 5}, 2], 3J. A half-typed count clears itself after \(Int(ReaderKeyInterpreter.pendingTimeout * 1000)) ms.",
        "0 on its own is the start-of-paragraph motion; inside a count it is just a digit, so 10w moves ten words.",
        "Marks are stored per book and sync with it.",
        "/ searches the whole book; n and N step through the matches and wrap around.",
        "Esc clears a half-typed command and closes this panel.",
    ]
}

import Foundation
import XCTest
@testable import Hearsay

/// The shared key table, the speed-key arithmetic, and the importer's
/// duplicate check — the parts of v1.2 §2 and §5 that are pure logic.
final class ReaderKeyCommandsTests: XCTestCase {

    // MARK: - The table (v1.4 §1 remap)

    func testEveryCommandInTheSpecIsBound() {
        let expected: [Character: ReaderKeyCommands.Command] = [
            " ": .playPause,
            "w": .nextWord,
            "l": .nextWord,
            "b": .previousWord,
            "h": .previousWord,
            ")": .nextSentence,
            "j": .nextSentence,
            "(": .previousSentence,
            "k": .previousSentence,
            "}": .nextParagraph,
            "{": .previousParagraph,
            "]": .nextChapter,
            "[": .previousChapter,
            "J": .forwardSeconds,
            "K": .backSeconds,
            "0": .paragraphStart,
            "$": .paragraphEnd,
            "G": .bookEnd,
            "=": .speedUp,
            "+": .speedUp,
            "-": .speedDown,
            "_": .speedDown,
            "/": .openSearch,
            "n": .searchNext,
            "N": .searchPrevious,
            ".": .repeatLast,
            "?": .toggleHelp,
        ]
        for (character, command) in expected {
            XCTAssertEqual(ReaderKeyCommands.command(for: character), command,
                           "‘\(character)’ should map to \(command)")
        }
    }

    /// The two commands with no key of their own are reachable only through
    /// `ReaderKeyInterpreter`, so the table must advertise their sequence and
    /// bind no character.
    func testTheSequenceOnlyCommandsHaveNoCharacter() {
        XCTAssertEqual(ReaderKeyCommands.Command.bookStart.characters, [])
        XCTAssertEqual(ReaderKeyCommands.Command.bookStart.sequence, "gg")
        XCTAssertEqual(ReaderKeyCommands.Command.recenter.characters, [])
        XCTAssertEqual(ReaderKeyCommands.Command.recenter.sequence, "zz")
        for command in ReaderKeyCommands.Command.allCases where command.sequence == nil {
            XCTAssertFalse(command.characters.isEmpty, "\(command) is reachable by neither key nor sequence")
        }
    }

    func testTheOwnedSetIsTheTablePlusOperatorsAndDigits() {
        // The four sequence starters.
        for character: Character in ["g", "z", "m", "'"] {
            XCTAssertTrue(ReaderKeyCommands.owns(character), "‘\(character)’ starts a sequence")
            XCTAssertNil(ReaderKeyCommands.command(for: character), "‘\(character)’ is an operator, not a command")
        }
        // Counts.
        for character: Character in "0123456789" {
            XCTAssertTrue(ReaderKeyCommands.owns(character), "digits are count material")
        }
        XCTAssertEqual(ReaderKeyCommands.ownedCharacters.count,
                       27 /* table */ + 4 /* operators */ + 9 /* 1–9; 0 is already a motion */)
    }

    /// Keys the reader does *not* claim must reach `PDFView`, or the user
    /// can't browse the document with the keyboard while follow-along is off.
    /// The mark letters are in this list on purpose — they are only the
    /// reader's while `m` or `'` is pending, which `ReaderKeyInterpreter`
    /// answers, not this table.
    func testNavigationKeysAreLeftToThePDFView() {
        for character: Character in ["a", "c", "p", "q", "x", "Z", "\t", "\u{1B}"] {
            XCTAssertFalse(ReaderKeyCommands.owns(character), "‘\(character)’ must fall through")
        }
    }

    func testTheShortcutLayerRegistersTheMarkLettersAsWell() {
        let registered = Set(ReaderKeyCommands.shortcutCharacters)
        XCTAssertTrue(registered.isSuperset(of: ReaderKeyCommands.ownedCharacters))
        for letter in "abcdefghijklmnopqrstuvwxyz" {
            XCTAssertTrue(registered.contains(letter), "‘\(letter)’ must be claimable for m/'")
        }
        XCTAssertEqual(ReaderKeyCommands.shortcutCharacters.count, registered.count,
                       "a character registered twice would be a duplicate shortcut")
        XCTAssertEqual(ReaderKeyCommands.shortcutCharacters, ReaderKeyCommands.shortcutCharacters.sorted(),
                       "the order is the ForEach identity; keep it stable")
    }

    /// Over a `PDFView` the letters must *not* be registered: a
    /// `.keyboardShortcut` resolves before `keyDown`, so claiming them would
    /// take them from `PDFView` for good and make the interpreter's dynamic
    /// ownership unreachable. `m` and `'` are still claimed, so the sequence
    /// starts on that route and the letter finishes it on the other one.
    func testTheShortcutLayerLeavesTheLettersToThePDFView() {
        let registered = Set(ReaderKeyCommands.pdfShortcutCharacters)
        XCTAssertEqual(registered, ReaderKeyCommands.ownedCharacters)
        for letter in "acdefipqrstuvxy" {
            XCTAssertFalse(registered.contains(letter),
                           "‘\(letter)’ is only the reader's while m or ' is pending")
        }
        XCTAssertTrue(registered.contains(ReaderKeyCommands.markSetOperator))
        XCTAssertTrue(registered.contains(ReaderKeyCommands.markJumpOperator))
        XCTAssertEqual(ReaderKeyCommands.pdfShortcutCharacters,
                       ReaderKeyCommands.pdfShortcutCharacters.sorted(),
                       "the order is the ForEach identity; keep it stable")
    }

    // MARK: - Auto-repeat

    /// A held key repeats the cumulative commands and nothing else. The
    /// interesting half is the `false` side: at the system repeat rate a held
    /// space machine-guns play/pause and a held `?` flickers the overlay.
    func testOnlyCumulativeCommandsAutorepeat() {
        let repeating: Set<ReaderKeyCommands.Command> = [
            .nextWord, .previousWord, .nextSentence, .previousSentence,
            .nextParagraph, .previousParagraph, .nextChapter, .previousChapter,
            .forwardSeconds, .backSeconds, .speedUp, .speedDown,
            .searchNext, .searchPrevious,
        ]
        for command in ReaderKeyCommands.Command.allCases {
            XCTAssertEqual(command.allowsAutorepeat, repeating.contains(command),
                           "\(command) is on the wrong side of the auto-repeat rule")
        }
        // Every command that repeats is one whose count means "do it n times",
        // which is the same property under a different name.
        for command in ReaderKeyCommands.Command.allCases {
            XCTAssertEqual(command.allowsAutorepeat, command.acceptsCount,
                           "\(command): repeating and counting are the same question")
        }
    }

    func testNoCharacterIsBoundTwice() {
        var seen = Set<Character>()
        for command in ReaderKeyCommands.Command.allCases {
            for character in command.characters {
                XCTAssertTrue(seen.insert(character).inserted,
                              "‘\(character)’ is bound by more than one command")
            }
        }
        for character in ReaderKeyCommands.operators {
            XCTAssertFalse(seen.contains(character),
                           "‘\(character)’ is both an operator and a command")
        }
    }

    func testMarkLettersAreExactlyAToZ() {
        for letter in "abcdefghijklmnopqrstuvwxyz" {
            XCTAssertTrue(ReaderKeyCommands.isMarkLetter(letter))
        }
        for character: Character in ["A", "Z", "0", "-", "é", " "] {
            XCTAssertFalse(ReaderKeyCommands.isMarkLetter(character))
        }
    }

    // MARK: - Counts and repeats

    func testOnlyMotionsTakeACount() {
        XCTAssertTrue(ReaderKeyCommands.Command.nextWord.acceptsCount)
        XCTAssertTrue(ReaderKeyCommands.Command.nextChapter.acceptsCount)
        XCTAssertTrue(ReaderKeyCommands.Command.forwardSeconds.acceptsCount)
        XCTAssertTrue(ReaderKeyCommands.Command.searchNext.acceptsCount)
        XCTAssertFalse(ReaderKeyCommands.Command.playPause.acceptsCount)
        XCTAssertFalse(ReaderKeyCommands.Command.bookStart.acceptsCount)
        XCTAssertFalse(ReaderKeyCommands.Command.paragraphStart.acceptsCount)
        XCTAssertFalse(ReaderKeyCommands.Command.toggleHelp.acceptsCount)
    }

    // MARK: - The generated help

    /// The `?` overlay is built from the table so it cannot drift. That
    /// guarantee is only real if every command actually reaches it.
    func testHelpCoversEveryCommand() {
        let rows = ReaderKeyCommands.helpSections.flatMap(\.rows)
        let details = Set(rows.map(\.detail))
        for command in ReaderKeyCommands.Command.allCases {
            XCTAssertTrue(details.contains(command.title), "\(command) is missing from the ? overlay")
        }
        XCTAssertTrue(details.contains("Set a mark at the current word"))
        XCTAssertTrue(details.contains("Jump back to a mark"))
        XCTAssertFalse(ReaderKeyCommands.helpFootnotes.isEmpty, "counts and marks need explaining")
    }

    /// The overlay is the only place the reader's keyboard is written down, so
    /// the shortcuts that carry a modifier — registered by `ControlsBar`'s
    /// buttons and by the ⌘F button, not by the bare-key table — have to be in
    /// it too, or a reader learns a keyboard the app doesn't have.
    func testHelpListsTheModifierShortcuts() {
        let sections = ReaderKeyCommands.helpSections
        let motion = sections.first { $0.title == ReaderKeyCommands.HelpGroup.motion.rawValue }
        let find = sections.first { $0.title == ReaderKeyCommands.HelpGroup.find.rawValue }
        XCTAssertNotNil(motion)
        XCTAssertNotNil(find)
        XCTAssertTrue(motion?.rows.contains { $0.keys == "⌘ ← →" } == true, "⌘ arrows change chapter")
        XCTAssertTrue(motion?.rows.contains { $0.keys == "⌥⌘ ← →" } == true, "⌥⌘ arrows change sentence")
        XCTAssertTrue(find?.rows.contains { $0.keys == "⌘F" } == true, "⌘F opens the search field")

        // They are appended, not substituted: the generated rows are still all
        // there in front of them.
        XCTAssertEqual(motion?.rows.first?.detail, ReaderKeyCommands.Command.nextWord.title)
    }

    func testHelpSectionsAreNonEmptyAndUniquelyTitled() {
        let sections = ReaderKeyCommands.helpSections
        XCTAssertEqual(Set(sections.map(\.title)).count, sections.count)
        for section in sections {
            XCTAssertFalse(section.rows.isEmpty, "‘\(section.title)’ would render as a bare heading")
        }
    }

    func testKeyLabelsAreReadable() {
        XCTAssertEqual(ReaderKeyCommands.Command.playPause.keyLabel, "space")
        XCTAssertEqual(ReaderKeyCommands.Command.bookStart.keyLabel, "gg")
        XCTAssertEqual(ReaderKeyCommands.Command.recenter.keyLabel, "zz")
        XCTAssertEqual(ReaderKeyCommands.Command.nextWord.keyLabel, "w  l")
    }

    // MARK: - Speed keys

    /// The key steps go through the same words-per-minute clamp the slider
    /// uses, so they stop at 95 and 798 rather than running off the scale.
    func testSpeedStepsClampAtTheSliderBounds() {
        func stepped(from multiplier: Double, by deltaWPM: Double) -> Double {
            RateMapper.multiplier(forWPM: RateMapper.clampWPM(RateMapper.wpm(for: multiplier) + deltaWPM))
        }

        var multiplier = 1.0
        for _ in 0..<200 { multiplier = stepped(from: multiplier, by: ReaderKeyCommands.speedStepWPM) }
        XCTAssertEqual(RateMapper.wpm(for: multiplier), RateMapper.maxWPM, accuracy: 0.001)
        XCTAssertEqual(RateMapper.wpm(for: multiplier), 798, accuracy: 0.001)

        for _ in 0..<200 { multiplier = stepped(from: multiplier, by: -ReaderKeyCommands.speedStepWPM) }
        XCTAssertEqual(RateMapper.wpm(for: multiplier), RateMapper.minWPM, accuracy: 0.001)
        XCTAssertEqual(RateMapper.wpm(for: multiplier), 95, accuracy: 0.001)
    }

    func testOneSpeedStepMovesTenWordsPerMinute() {
        let start = 1.0
        let up = RateMapper.multiplier(forWPM: RateMapper.clampWPM(RateMapper.wpm(for: start) + ReaderKeyCommands.speedStepWPM))
        XCTAssertEqual(RateMapper.wpm(for: up) - RateMapper.wpm(for: start), 10, accuracy: 0.001)
    }

    // MARK: - Import duplicate detection

    func testDuplicateNameMatching() {
        XCTAssertTrue(ImportController.isSameFileFamily(stored: "Moby Dick.pdf", picked: "Moby Dick.pdf"))
        XCTAssertTrue(ImportController.isSameFileFamily(stored: "Moby Dick 2.pdf", picked: "Moby Dick.pdf"))
        XCTAssertTrue(ImportController.isSameFileFamily(stored: "Moby Dick 13.pdf", picked: "Moby Dick.pdf"))

        XCTAssertFalse(ImportController.isSameFileFamily(stored: "Moby Dick.epub", picked: "Moby Dick.pdf"))
        XCTAssertFalse(ImportController.isSameFileFamily(stored: "Moby Dick Two.pdf", picked: "Moby Dick.pdf"))
        XCTAssertFalse(ImportController.isSameFileFamily(stored: "Moby Dickens.pdf", picked: "Moby Dick.pdf"))
        XCTAssertFalse(ImportController.isSameFileFamily(stored: "Moby Dick.pdf", picked: "Moby Dick 2.pdf"))
    }
}

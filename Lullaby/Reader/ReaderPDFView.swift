import PDFKit

#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// `PDFView` with the app's keyboard shortcuts carved out of it.
///
/// `PDFView` treats space as "page down" and swallows plain letters, so a
/// reader built on it loses the transport keys the rest of the app has. This
/// subclass offers every unmodified character to `keyHandler` and lets
/// everything it declines — arrows, page up/down, home/end, ⌘-anything —
/// reach `super`, so browsing the document by keyboard still works normally
/// while follow-along is off.
///
/// The ownership question is asked of the handler rather than of
/// `ReaderKeyCommands` directly, because it is not a static one: while `m` or
/// `'` is pending, `a`–`z` belong to the reader (they name a mark) and at
/// every other moment they belong to `PDFView`. Only `ReaderKeyInterpreter`
/// knows which it is, so only it gets to answer.
///
/// ## Why this cannot double-fire with the SwiftUI shortcut layer
///
/// `ReaderView` also installs `.keyboardShortcut(_, modifiers: [])` buttons for
/// the same table (they are what makes the keys work in the text reader and in
/// RSVP, where no `PDFView` exists). Both routes call the same
/// `ReaderView.perform(_:)`, and AppKit/UIKit guarantee only one of them sees a
/// given press:
///
/// - macOS: `NSWindow` runs `performKeyEquivalent(with:)` down the view tree
///   *before* dispatching `keyDown(with:)` to the first responder. When the
///   SwiftUI button claims the key it returns `true` and the event is consumed,
///   so `keyDown` below is never called for it.
/// - iOS: a matching `UIKeyCommand` anywhere in the responder chain (which is
///   how SwiftUI implements `.keyboardShortcut`) is dispatched instead of
///   `pressesBegan(_:with:)`, not in addition to it.
///
/// So in practice this override is the fallback for the cases where the SwiftUI
/// layer is not installed or not in the chain; it is never a second listener on
/// the same keystroke.
final class ReaderPDFView: PDFView {

    /// Returns true when the character was handled and must not reach `super`.
    ///
    /// `isRepeat` is the OS auto-repeat flag: the reader drops repeats for the
    /// commands that are toggles rather than motions (see
    /// `ReaderKeyCommands.Command.allowsAutorepeat`) but still *consumes* them,
    /// so a held space never reaches `PDFView`'s page-down.
    var keyHandler: ((_ character: Character, _ isRepeat: Bool) -> Bool)?

    #if os(macOS)

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        // `characters`, not `charactersIgnoringModifiers`: the latter folds
        // shift away, which would turn `}` back into `]`.
        if let character = event.characters?.first,
           !Self.hasCommandModifiers(event.modifierFlags),
           keyHandler?(character, event.isARepeat) == true {
            return
        }
        super.keyDown(with: event)
    }

    /// Shift is allowed through (`{`, `}`, `+`, `_` need it); ⌘/⌥/⌃
    /// combinations belong to menus and to `PDFView` itself.
    private static func hasCommandModifiers(_ flags: NSEvent.ModifierFlags) -> Bool {
        !flags.intersection([.command, .control, .option]).isEmpty
    }

    #else

    /// UIKit has no `isARepeat`: auto-repeat arrives as another `pressesBegan`
    /// for a key that never ended. Tracking which keys are physically down is
    /// the only way to tell the second press of a hold from a second tap.
    private var keysDown: Set<UIKeyboardHIDUsage> = []

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled = Set<UIPress>()
        for press in presses {
            guard let key = press.key,
                  key.modifierFlags.intersection([.command, .control, .alternate]).isEmpty,
                  let character = Self.character(for: key) else {
                unhandled.insert(press)
                continue
            }
            let isRepeat = !keysDown.insert(key.keyCode).inserted
            if keyHandler?(character, isRepeat) != true {
                unhandled.insert(press)
            }
        }
        if !unhandled.isEmpty {
            super.pressesBegan(unhandled, with: event)
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses { if let key = press.key { keysDown.remove(key.keyCode) } }
        super.pressesEnded(presses, with: event)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses { if let key = press.key { keysDown.remove(key.keyCode) } }
        super.pressesCancelled(presses, with: event)
    }

    /// `UIKey.characters` is empty for Escape, which the interpreter needs as
    /// its cancel key, so that one is read off the key code instead.
    private static func character(for key: UIKey) -> Character? {
        if key.keyCode == .keyboardEscape { return ReaderKeyInterpreter.escape }
        return key.characters.first
    }

    #endif
}

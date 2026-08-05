# Keyboard bindings

## Today (v1.4)

Bare keys work anywhere in the reader — text view, PDF view, RSVP. One table
(`ReaderKeyCommands`) and one state machine (`ReaderKeyInterpreter`) feed both
the SwiftUI shortcut layer and the `PDFView` subclass that stops PDFKit from
stealing keys (space used to mean "page down" there).

### Transport

| Key     | Action       |
|---------|--------------|
| `space` | play / pause |

### Motion

The audiobook analog of vim's motion hierarchy is
word → sentence → paragraph → chapter:

| Key       | Action                | vim-faithful?                          |
|-----------|-----------------------|----------------------------------------|
| `w` / `b` | next / prev word      | ✓ — same as vim                        |
| `h` / `l` | prev / next word      | ~ — vim's char motions; word is the smallest unit here |
| `)` / `(` | next / prev sentence  | ✓ — same as vim                        |
| `j` / `k` | next / prev sentence  | ~ — vim's line motions; sentence is the nearest analog |
| `}` / `{` | next / prev paragraph | ✓ — same as vim                        |
| `]` / `[` | next / prev chapter   | ~ — vim uses `]]` / `[[` for sections   |
| `J` / `K` | ±15 seconds           | n/a — the time skip, kept reachable    |

### Jumps

| Key    | Action                   | vim-faithful?               |
|--------|--------------------------|-----------------------------|
| `0`    | start of paragraph       | ✓ — vim's line start        |
| `$`    | end of paragraph         | ✓ — vim's line end          |
| `gg`   | start of book            | ✓                           |
| `G`    | end of book              | ✓                           |
| `.`    | repeat the last motion   | ~ — vim's `.` repeats a *change*; there is nothing to change here, so it repeats the motion |

### Marks

| Key       | Action                          |
|-----------|---------------------------------|
| `m{a–z}`  | set a mark at the current word  |
| `'{a–z}`  | jump back to a mark             |

26 slots, stored on the `Book` model as a JSON `[String: Int]` blob
(`marksData`), so they persist with the book and sync through CloudKit with
everything else.

### Find

| Key  | Action                                          |
|------|-------------------------------------------------|
| `/`  | open the search field (Return searches, Esc closes) |
| `⌘F` | the same, for the fingers that expect it        |
| `n`  | next match, wrapping                            |
| `N`  | previous match, wrapping                        |

Literal find over `fullText`, folding case, **diacritics** and width, so `cafe`
finds *café* and `resume` finds *résumé*. Straight quotes in the query are also
tried as their curly twins — `dont` finds *don’t*, `"quoted"` finds *“quoted”* —
by searching once per variant and taking the earliest hit. (The substitution is
uniform, so a query that mixes a straight and a curly quote of the same kind
only matches text that mixes them the same way.)

A hit is just a seek. A wrap is announced with a one-word hint rather than
silently teleporting you, and the hint is spoken as a VoiceOver announcement as
well as drawn. **While the field has focus the whole bare-key layer is taken
down** — typing is typing.

Any move the *user* makes — a motion, a jump, a mark, a tap on a word, a chapter
from the browser — forgets where `n` was stepping from, so the next `n` searches
forward from where you now are rather than from a match you have since left.

### Speed and view

| Key             | Action                        |
|-----------------|-------------------------------|
| `=` / `-`       | speed ±10 wpm                 |
| `zz`            | re-centre and resume following |
| `?`             | the help overlay              |
| `Esc`           | clear a half-typed command; close the overlay or the search field |
| `⌘←/→`, `⌥⌘←/→` | chapter / sentence — menu-style equivalents, kept |

The `⌘`/`⌥⌘` arrows and `⌘F` carry modifiers, so they are registered by the
control they belong to rather than by the bare-key table — but they are listed
in the `?` overlay all the same.

### Counts

Any motion takes a count prefix: `3w`, `5}`, `2]`, `3J` (= 45 s), `10w`. The
digit buffer clears itself 600 ms after the last keystroke, and `Esc` cancels
it outright. vim's `0` rule holds: `0` on its own is the start-of-paragraph
motion, and `0` after a digit is just a digit.

The jumps, the toggles and the transport ignore a count — including through the
operator path, so `3gg` is `gg` and `3zz` is `zz`.

### Holding a key down

Auto-repeat multiplies motions, which is what you want: holding `w` walks
forward, holding `=` ramps the speed. It does *not* repeat anything that is a
toggle or opens something — a held `space` would machine-gun play/pause at the
system repeat rate and a held `?` would flicker the overlay. Those fire once per
physical press. The repeat is still swallowed rather than passed on, so a held
`space` never reaches `PDFView`'s page-down.

The policy lives on `ReaderKeyCommands.Command.allowsAutorepeat`. It is applied
on the `keyDown` / `pressesBegan` route; the SwiftUI `.keyboardShortcut` route
cannot see the OS repeat flag, so keys that resolve there still repeat.

## How it fits together

- `ReaderKeyCommands` — the table. Characters → commands, plus which commands
  take a count, which repeat when held, which `.` will replay, and the `?`
  overlay's contents (which is *generated* from the table, so it cannot
  drift). The handful of rows the table can't generate — the ⌘/⌥⌘ arrows,
  which belong to `ControlsBar`'s buttons, and ⌘F — are appended to their
  group as static rows, the same way the two mark rows are injected.
- `ReaderKeyInterpreter` — the grammar. One instance per reader, fed by both
  key routes, holding the pending count and the pending operator (`g`, `z`,
  `m`, `'`). Its clock is injected, so the 600 ms timeout is tested without
  sleeping. It also answers "do you own this character *right now*?", which is
  the only correct answer for the mark letters: `a`–`z` belong to `PDFView`
  until `m` or `'` is pressed.
  It distinguishes the two ways a keystroke can come to nothing:
  `cancelled(byEscape: true)` is Esc, which also closes the help overlay and
  the search field, and `cancelled(byEscape: false)` is a sequence that went
  nowhere (`m]`, `gw`, `''`), which only swallows the key. Conflating them
  meant a mistyped `m]` dismissed the panel you were reading.
- `ReaderView.perform(_:)` — the single implementation of every action.
- `ReaderSearch` — pure `NSString` find-next / find-previous with wrap
  reporting, the quote/diacritic folding above, and `preservesCursor(_:)`, the
  allow-list of commands that *don't* invalidate `n`'s resume point.

### The two routes, and which characters each claims

Both routes feed one interpreter, and only one of them ever sees a given press
(`performKeyEquivalent` runs before `keyDown` on macOS; a matching
`UIKeyCommand` is dispatched instead of `pressesBegan` on iOS). What they
*register* is not the same set, though, and it can't be:

| Where                              | Registered                                                    |
|------------------------------------|---------------------------------------------------------------|
| text reader, RSVP (SwiftUI layer)  | `shortcutCharacters` — the table, the operators, the digits **and all of `a`–`z`** |
| over a `PDFView` (SwiftUI layer)   | `pdfShortcutCharacters` — the same **minus** the bare letters   |
| over a `PDFView` (`keyDown`)       | whatever the SwiftUI layer left, asked of the interpreter      |

A `.keyboardShortcut` wins before `keyDown` runs, so claiming `a`–`z` over a
PDF would take them from `PDFView` permanently and make the interpreter's
dynamic ownership unreachable. Scoping them out is what lets `m` start the
sequence on the SwiftUI route and the mark letter finish it on the `keyDown`
route, where the interpreter is asked whether the letter is the reader's *right
now*. Where there is no `PDFView` there is no second route, so the letters have
to be claimed up front and the interpreter discards the ones that aren't
meaningful yet.

## Still proposed

- `.` currently replays the last *resolved* motion including its count. vim's
  `.` is more subtle (it repeats a change, and `u`/`redo` interact with it);
  if anyone asks for that nuance it needs a real undo stack first.
- A visible pending-count indicator. The interpreter can already describe its
  half-typed state (`pendingDescription`), but showing it means making the
  interpreter observable, and a keystroke would then redraw the reader.
- `]]` / `[[` as true section motions, if books ever grow a level above
  chapters.
- `"` registers, `f`/`t` character search, visual mode: no.

## Explicitly rejected

- Modes (normal/insert): nothing to type, so modes add nothing. The search
  field is the one exception, and it suspends the key layer rather than
  introducing a mode.
- `hjkl` scrolling: scrolling is what follow-along does; navigation should
  move the *cursor*, not the viewport. `zz` is the one viewport command,
  because re-centring is about the cursor.
- Remapping/config file: one good scheme beats a config surface, at least
  until someone asks.

## Migration note (v1.3 → v1.4)

`w`/`b` moved from sentences to **words**, and `j`/`k` from ±15 seconds to
**sentences**; the time skip moved to `J`/`K`. Shipped in one release together
with the `?` overlay — retraining twice is worse than retraining once.

# CLAUDE.md — working notes for agents

## The Xcode project is GENERATED

`Hearsay.xcodeproj` is produced by [XcodeGen](https://github.com/yonaskolb/XcodeGen)
from `project.yml`, and it is **gitignored**.

- Edit `project.yml`, then run `xcodegen generate` (binary at
  `/opt/homebrew/bin/xcodegen`).
- **Never edit `Hearsay.xcodeproj/project.pbxproj` directly** — every change
  is destroyed on the next generate.
- `Hearsay/App/Info.plist` is also generated, from the `info.properties`
  block in `project.yml`. Same rule: edit the yml, not the plist.
- Entitlements files (`Hearsay/App/Hearsay-{iOS,macOS}.entitlements`) are
  hand-written and *are* tracked. They're wired up with
  `CODE_SIGN_ENTITLEMENTS[sdk=...]` conditionals in `project.yml`.
- New source files are picked up automatically (the target globs the
  `Hearsay/` directory), but the project must still be regenerated before
  Xcode sees them.

## Verification

The three commands that must pass before any change is considered done:

```sh
xcodegen generate
xcodebuild -project Hearsay.xcodeproj -scheme Hearsay \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project Hearsay.xcodeproj -scheme Hearsay \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project Hearsay.xcodeproj -scheme Hearsay \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO test
```

After every round of changes that passes verification, reinstall the app so
the copy in /Applications is never stale:

```sh
tools/install-macos.sh   # Release build → /Applications/hearsay.app
```

## The PDF test corpus

`HearsayTests/CorpusTests.swift` runs the parser over real public-domain /
open-access PDFs. The corpus is **not** in git (~120 MB) and the test
`XCTSkip`s when it is absent, so CI stays green without it.

```sh
tools/fetch-corpus.sh              # download into TestCorpus/ (gitignored)
tools/fetch-corpus.sh --verify     # check what's already there, download nothing
tools/fetch-corpus.sh --force      # re-download everything

# run just the corpus test (~85 s; the 2882-page CONAN volume, the 940-page
# Statistical Abstract and the two Vision scans are most of it)
xcodebuild -project Hearsay.xcodeproj -scheme Hearsay \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO \
  test -only-testing:HearsayTests/CorpusTests
```

- The manifest is `tools/corpus.tsv` (url, filename, provenance note). Add
  only public-domain or open-access files, and verify the URL resolves *and*
  the file parses before committing a row.
- The note says which dimension of the parser the file stresses — poetry,
  drama, a non-Latin script, rotated pages, an OCR'd scan, table soup. That
  is the whole point of a row; keep it specific.
- `HEARSAY_CORPUS_DIR` overrides the location for both the script and the
  test; the default is `<repo>/TestCorpus`.
- The test prints a per-file stats line (pages, chars, paragraphs, chapters,
  stripped furniture lines, tokenizer coverage, parse time). Read it when a
  parser change lands — a coverage drop is usually text that shouldn't be in
  `fullText`, and a jump in *stripped lines* is usually body text that
  shouldn't have been dropped.

Four tokens in the notes column are read by the test:

| token                   | meaning                                              |
|-------------------------|------------------------------------------------------|
| `image-only`            | no text layer; must come back through Vision with real text and word geometry (`BookContent.ocrGeometry`), not fail |
| `ocr-pages=N`           | recognise only the first N pages of that scan; all assertions then run on the capped prefix |
| `coverage-floor=NN`     | this file may sit under the 90% tokenizer-coverage floor because its text legitimately is not words (Hardy's display equations) |
| `known-bug-coverage=NN` | it sits under the floor because **the parser is wrong**; the stats line shouts, the row says what the bug is, and the token goes away when the bug does |

Per-file OCR content assertions live in `CorpusTests.ocrPhrases`, keyed by
filename. An `image-only` file with no entry there still gets every
structural and geometric check.

**Known parser bugs the corpus demonstrates**: none at present. Four rows used
to carry one each, and each is now the regression net for its fix — if one of
these numbers moves, the fix has come undone:

| file | what it guards | stripped lines |
|------|----------------|----------------|
| `usgs-water-supply-paper-234-rotated.pdf` | rects and cropBox are turned into display space before any span or y rule sees them (`PDFPageLayout.displayRect`), and `PDFLayoutModel` fits its span to one orientation only | 77 |
| `census-statistical-abstract-2012-tables.pdf` | `leaderRunEnd` steps over one- and two-space gaps, so space-separated leaders collapse (coverage 96%, was 81%) | 1920 |
| `gutenberg-crane-black-riders-poetry.pdf` | all-caps Roman numerals are only pagination when `isRomanPagination` says the sequence tracks the pages | 40 |
| `gutenberg-sophocles-electra-greek.pdf` | the body-occurrence veto: a key that is also a standalone body line on `geometricBodyVeto` pages is not a running head | 0 |

## The private corpus

Real books are copyrighted and can't go in `tools/corpus.tsv`. `PrivateCorpus/`
is a second, **gitignored** corpus directory: drop PDFs in it and
`CorpusTests.testPrivateCorpusParsesWithValidStructure` runs exactly the same
structural invariants over them and prints the same stats line. Absent, it
skips. `HEARSAY_PRIVATE_CORPUS_DIR` overrides the location.

Because the files vary by machine, nothing is baked into the test. Per-file
assertions live beside the books in `PrivateCorpus/expectations.tsv` (also
gitignored), tab-separated `filename <TAB> rule <TAB> value`:

| rule                | meaning                                        |
|---------------------|------------------------------------------------|
| `present`           | `fullText` must contain this substring         |
| `absent`            | it must not contain this substring             |
| `absent-regex`      | it must not match this ICU regular expression  |
| `chapters-at-least` | the outline must yield ≥ this many chapters    |

`absent` is how furniture regressions are caught: a running head that leaks
into `fullText` shows up as the literal `"270 Sophist"`, and a run of
Stephanus letters as `"b c d e"` (dropped lines contribute nothing, so
surviving marginalia end up space-joined into the surrounding block).

```sh
xcodebuild -project Hearsay.xcodeproj -scheme Hearsay \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO \
  test -only-testing:HearsayTests/CorpusTests/testPrivateCorpusParsesWithValidStructure
```

## Conventions that matter

- **Swift 5 language mode** (`SWIFT_VERSION = 5.0`, minimal strict
  concurrency). Chosen deliberately: `AVSpeechSynthesizerDelegate` callbacks
  fight Swift 6 sendability. Don't "upgrade" it without re-checking
  `SpeechEngine`.
- **One coordinate system.** All positions are UTF-16 offsets into
  `BookContent.fullText` (`NSRange`-compatible, and what AVSpeech reports).
  Never introduce `String.Index` or Character offsets into that pipeline.
- **Reader highlight is per-paragraph.** `ParagraphText` is `Equatable` and
  only the current paragraph builds an `AttributedString`. Never build an
  attributed string for the whole book. (With rich formatting on, a paragraph
  that carries `StyleRun`s also builds one — but only the ones `LazyVStack`
  has materialised, and `styles` is part of `==` so it still doesn't rebuild
  them. A paragraph with no styles takes the old path exactly.)
- **Inline formatting is visual only.** `TextStyle` is four traits, not a
  stylesheet, and nothing about it reaches the synthesiser — `AVSpeechUtterance`
  has no SSML. `RichText.runs` owns the range arithmetic; keep it pure and
  keep its tests, because a boundary off by one is a drifting word highlight.
- **On a PDF page the highlight is an annotation**, owned by
  `PDFHighlightLayer` as `(annotation, page)` pairs.
  `PDFView.highlightedSelections` does not invalidate the previous
  highlight's region reliably — that was the "dual cursor" bug. Don't go back
  to it.
- **One key table, one interpreter.** `ReaderKeyCommands` is the only place
  bare-key reader shortcuts are declared, and `ReaderKeyInterpreter` is the
  only place the grammar around them (counts, `gg`/`zz`, `m`/`'` marks, the
  600 ms timeout, Esc) is resolved. Both `ReaderView`'s hidden shortcut layer
  and `ReaderPDFView.keyDown`/`pressesBegan` feed the *same* interpreter
  instance and land in the same `ReaderView.perform(_:)`. Don't add a
  `.keyboardShortcut(_, modifiers: [])` anywhere else in the reader, and ask
  the interpreter — not the static table — whether a character is owned: the
  mark letters are only the reader's while `m` or `'` is pending. The `?`
  overlay is generated from the table so it can't drift; see
  `docs/KEYBINDINGS.md`.
- **CloudKit must degrade.** `Persistence.isCloudKitAvailable` gates the
  CloudKit `ModelContainer`; without it, unentitled builds crash inside
  CoreData's mirroring on a background queue (a `try`/`catch` is not enough).
  Likewise `FileStore` silently falls back to local Documents when there is
  no ubiquity container.
- **iOS-only APIs** (`AVAudioSession`, `MediaPlayer`, `UIKit`) live behind
  `#if os(iOS)`. Cross-platform image work goes through
  `Support/PlatformShims.swift`.

## Signing

`Base.xcconfig` optionally includes a gitignored `Signing.xcconfig` holding
`DEVELOPMENT_TEAM`. Don't commit a team id.

Entitlements have two flavours, selected by the `HEARSAY_ENTITLEMENTS_MACOS`
/ `HEARSAY_ENTITLEMENTS_IOS` settings (defaults in `Base.xcconfig`):

- `Hearsay-{macOS,iOS}-free.entitlements` (**default**) — no iCloud, signs
  with a free personal team. The app runs fully; storage is local-only.
- `Hearsay-{macOS,iOS}.entitlements` — full iCloud (CloudKit + Documents).
  Requires a **paid** Apple Developer team; personal teams cannot sign these
  ("do not support the iCloud capability"). Opt in by overriding the two
  settings in `Signing.xcconfig`.

## Don't

- Don't commit `Hearsay.xcodeproj/`, `Signing.xcconfig`, or `.DS_Store`.
- Don't add features to `docs/SPEC.md`'s "out of scope" list without asking.

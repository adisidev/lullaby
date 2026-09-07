# hearsay — spec

A macOS + iOS app that reads PDFs and EPUBs aloud using native system voices
(`AVSpeechSynthesizer`), with a follow-along word cursor, speed control, RSVP
mode, folders, iCloud sync, and a live time-remaining estimate.

The app was called **Lullaby** through v1.5 and was renamed **hearsay** on
2026-08-05 — the project, target, module, source directories and bundle id
(`zip.adi.hearsay`) all moved with it. This document has been renamed
throughout; nothing else about the versions it describes changed.

## Product features (v1)

1. **Library with folders** — sidebar of folders, grid of books with cover,
   title, progress % and estimated time left. Import PDFs/EPUBs via file
   picker (and drag & drop on macOS). Context menu: move to folder, rename,
   delete. Folders are flat (no nesting) in v1.
2. **Reader with follow-along cursor** — reflowed extracted text; the word
   currently being spoken is highlighted and the view auto-scrolls to keep it
   visible. If the user scrolls away, auto-follow pauses and a "resume
   follow" pill appears. Tapping a word jumps playback there.
3. **Speed control** — 0.5×–3.0× slider/stepper; changing speed restarts
   speech from the current word at the new rate (AVSpeech rate cannot change
   mid-utterance).
4. **Voice picker** — all installed `AVSpeechSynthesisVoice`s grouped by
   language, quality label (Default/Enhanced/Premium) shown.
5. **RSVP mode** — toggle in the reader; shows the current word large and
   centered with the ORP (optimal recognition point) letter tinted, driven by
   the same word-boundary events so it stays in sync with the audio.
6. **Progress + time remaining** — seekable progress bar (fraction of book by
   character offset) plus "~1h 23m left" computed from a live-calibrated
   seconds-per-word EWMA at the current speed.
7. **iCloud sync** — book metadata, folders, and reading positions via
   SwiftData + CloudKit; the book files themselves in the app's iCloud Drive
   container. Everything degrades gracefully to local-only when iCloud is
   unavailable (no entitlements / signed out).
8. **Background audio (iOS)** — keeps reading with the screen locked;
   play/pause + skip via `MPRemoteCommandCenter`, Now Playing info populated.

## Tech stack / structure

- Swift 6 mode may fight AVSpeech delegate concurrency; use Swift 5 language
  mode (`SWIFT_VERSION=5.0` semantics via `swiftLanguageMode`) if Swift 6
  strict concurrency causes friction. Prefer `@MainActor` observable classes.
- SwiftUI, `@Observable`, SwiftData. Deployment: iOS 18.0, macOS 15.0.
- XcodeGen `project.yml` → single app target `Hearsay` with
  `supportedDestinations: [iOS, macOS]`. If multiplatform-target generation
  misbehaves, fall back to two targets sharing the same sources.
- Bundle id `zip.adi.hearsay`; iCloud container `iCloud.zip.adi.hearsay`.
- SPM packages: ZIPFoundation (EPUB unzip), SwiftSoup (XHTML → text).
- Signing: `CODE_SIGN_STYLE=Automatic`; `DEVELOPMENT_TEAM` comes from an
  optional gitignored `Signing.xcconfig` (document this in README/CLAUDE.md).
  CI/verification builds use `CODE_SIGNING_ALLOWED=NO`.

```
Hearsay/
  App/            HearsayApp.swift, AppState
  Models/         Book, Folder (SwiftData)
  Parsing/        BookParser protocol, PDFParser, EPUBParser, BookContent
  Speech/         SpeechEngine, RateMapper, TimeRemainingEstimator
  Library/        LibraryView, BookCard, ImportController, FolderSidebar
  Reader/         ReaderView, ParagraphText, ControlsBar, RSVPView, VoicePicker
  Storage/        FileStore (iCloud/local container), ContentCache
  Support/        extensions, platform shims
docs/SPEC.md
project.yml, CLAUDE.md, README.md, .gitignore
HearsayTests/     (unit tests: parsers, offset math, rate mapping, ETA)
```

## Core design

### Text pipeline

- `BookContent`: `fullText: String` plus `chapters: [Chapter]` (`title`,
  range into fullText) and `paragraphs: [Paragraph]` (`range` into fullText).
  All positions are **UTF-16 offsets into fullText** — one coordinate system
  everywhere (NSRange-compatible, what AVSpeech reports).
- PDF: PDFKit `page.string` joined; collapse runs of whitespace, drop empty
  pages, de-hyphenate line-break hyphens (`-\n` → join). Chapters = none
  (single chapter) unless the PDF outline exists — if `document.outline` is
  present, map top-level outline entries to chapter boundaries by page.
- EPUB: unzip with ZIPFoundation → parse `META-INF/container.xml` → OPF →
  spine order → each XHTML chapter through SwiftSoup: block elements
  (`p, h1–h6, li, blockquote`) become paragraphs, headings tagged as such.
  Cover image from manifest (`properties="cover-image"` or `meta name="cover"`).
- Extraction runs once at import on a background task; result cached as JSON
  (`ContentCache`, keyed by book UUID) in Application Support (local, not
  synced — cheap to regenerate). Re-parse lazily if cache missing (e.g. book
  synced to a second device).

### SpeechEngine (the heart)

`@MainActor @Observable final class SpeechEngine: NSObject,
AVSpeechSynthesizerDelegate`.

- Splits `fullText` into sentences with `NLTokenizer` (sentence granularity)
  at load; groups ~2–4 sentences per `AVSpeechUtterance`. Each queued
  utterance remembers its `baseOffset` (UTF-16, into fullText).
- `willSpeakRangeOfSpeechString` → `currentGlobalRange = baseOffset + range`;
  published as `currentWordRange: NSRange?` + `currentWordIndex`. This single
  publication drives the reader highlight, RSVP, ETA, and progress persistence.
- Keeps ≤2 utterances queued ahead (enqueue next in `didFinish`) so
  stop/reseek is cheap and rate changes take effect quickly.
- `play(from offset: Int)`, `pause()`, `skipSentence(±1)`,
  `setRate(multiplier:)` and `setVoice(_:)` (both: stop, re-enqueue from
  current word), `seek(fraction:)`.
- Word index: precompute word ranges (`NLTokenizer` word granularity) once →
  `[NSRange]`; binary-search to map any offset ↔ word index (used by ETA,
  tap-to-jump, RSVP).
- Rate mapping: user multiplier 0.5–3.0 → AVSpeech rate. 1.0× =
  `AVSpeechUtteranceDefaultSpeechRate` (0.5). Below 1×: linear down to
  `AVSpeechUtteranceMinimumSpeechRate`. Above 1×: interpolate 0.5→0.9 s.t.
  2.0× ≈ 0.62, 3.0× ≈ 0.75 (perceived speech speed is very nonlinear in
  rate; exact curve in `RateMapper`, unit-tested monotonic).
- Persistence: write `currentOffset` to the Book model on pause, on utterance
  finish, and every ~5 s while playing (throttled).
- iOS: `AVAudioSession` `.playback` category (activate on play, deactivate on
  pause); `UIBackgroundModes: [audio]`; `MPRemoteCommandCenter` play/pause/
  skip; `MPNowPlayingInfoCenter` title/author/progress. Guard all of this
  with `#if os(iOS)`.

### TimeRemainingEstimator

- EWMA of seconds-per-word measured between consecutive word callbacks
  (ignore gaps > 2 s — pauses/chapter breaks), α ≈ 0.05.
- Seed: `60 / (190 × multiplier)` s/word before calibration.
- On speed change, rescale the calibrated value by the multiplier ratio
  rather than restarting calibration.
- `remaining = (totalWords − currentWordIndex) × secondsPerWord`; formatted
  "~2h 05m left" / "~7m left". Library cards use the seed formula at the
  user's current global speed (calibration is per-session).

### Reader UI

- `ScrollViewReader` + `LazyVStack` of paragraph views, each `id`'d by
  paragraph index. Only the paragraph containing `currentWordRange` renders
  an `AttributedString` with a background-highlighted word (accent color,
  rounded rect via `.background` on a run); all other paragraphs render a
  plain cached `AttributedString`. Never rebuild the whole book's attributed
  text per word — per-paragraph invalidation only.
- Auto-scroll: `scrollTo(paragraphIndex, anchor: .center)` when the current
  paragraph changes, only while `isFollowing`. Any user-initiated scroll
  gesture sets `isFollowing = false` and shows a "Resume following" capsule
  button; tapping it re-centers and re-enables.
- Tap-to-jump: **double** tap gesture on a paragraph → hit-test the tapped
  word, and read on from it. A single tap does nothing: a drag-scroll that
  barely moves is delivered as a tap, so a seeking single tap meant brushing
  the page lost your place.
  SwiftUI `Text` has no character hit-testing; implement pragmatically —
  tap location → fraction of paragraph height → approximate character offset
  within the paragraph's range, snapped to the nearest word start. (Document
  the approximation; it just needs to land within a word or two.)
- ControlsBar (bottom): play/pause, back/forward sentence, speed control
  (tap cycles presets, long-press/popover slider 0.5–3.0 in 0.1 steps),
  voice picker menu, RSVP toggle, then progress row: seekable `Slider`
  (fraction of book) + "~1h 23m left" + percent.
- RSVP: `RSVPView` replaces the scroll view when toggled. Current word in
  large monospaced-digit-stable layout, ORP letter (index ≈ len ≤ 1 ? 0 :
  len ≤ 5 ? 1 : len ≤ 9 ? 2 : 3) tinted red, thin vertical alignment marker,
  previous/next words ghosted small above/below. Same controls bar.

### Models (SwiftData, CloudKit-compatible)

CloudKit rules: every property optional **or** defaulted, no
`@Attribute(.unique)`, relationships optional with explicit inverses.

```swift
@Model final class Folder {
  var name: String = ""
  var createdAt: Date = Date()
  @Relationship(inverse: \Book.folder) var books: [Book]? = []
}
@Model final class Book {
  var id: UUID = UUID()
  var title: String = ""
  var author: String = ""
  var fileName: String = ""        // in the container's Books/ dir
  var format: String = "pdf"       // "pdf" | "epub"
  var addedAt: Date = Date()
  var lastReadAt: Date? = nil
  var currentOffset: Int = 0       // UTF-16 offset into fullText
  var totalLength: Int = 0         // fullText UTF-16 length
  var totalWords: Int = 0
  var coverData: Data? = nil       // small JPEG, ≤ ~200 KB
  var folder: Folder? = nil
}
```

- `ModelContainer`: try CloudKit config
  (`cloudKitDatabase: .private("iCloud.zip.adi.hearsay")`), on throw fall
  back to a local-only configuration. Log which mode is active; surface it
  subtly in Settings/About.
- `FileStore`: books live in
  `FileManager.url(forUbiquityContainerIdentifier:)/Documents/Books/` when
  available, else local Documents/Books. On open, if the file is a
  not-yet-downloaded ubiquitous item, call
  `startDownloadingUbiquitousItem` and show a downloading state.

### Library UI

- `NavigationSplitView`: sidebar — All Books, then folders (+ new folder
  field/button, swipe/context delete & rename); detail — adaptive
  `LazyVGrid` of `BookCard`s (cover or generated placeholder with title,
  progress bar, "% · ~time left"). Sort: last read desc.
- Import: toolbar button → `fileImporter` (`UTType.pdf`, `.epub`,
  `allowsMultipleSelection: true`); macOS also `.dropDestination` for file
  URLs. Import copies into `FileStore`, parses, fills metadata + cover,
  saves. Show per-file failure alerts (encrypted PDF, malformed EPUB) without
  aborting the batch. Scanned/image-only PDFs (no extractable text) → clear
  error at import time ("no readable text").
- Opening a book pushes `ReaderView`, which loads cached content async
  (spinner), then resumes at `currentOffset`.

## Entitlements & Info.plist

- iCloud: CloudKit services + container, ubiquity container (Documents),
  `NSUbiquitousContainers` plist entry so the Documents folder is visible in
  Files/Finder.
- macOS: App Sandbox on; `com.apple.security.network.client`,
  user-selected-files read-only (for import).
- iOS: `UIBackgroundModes: [audio]`.
- All iCloud behavior must no-op cleanly when built with
  `CODE_SIGNING_ALLOWED=NO` (no crash, local mode).

## Tests (`HearsayTests`, macOS destination is fine)

- `RateMapper`: monotonic, 1.0× → default rate, clamps.
- ETA math: seeded + EWMA update + speed-change rescale.
- Offset↔word-index mapping: binary search correctness incl. edges.
- `EPUBParser`: build a minimal EPUB fixture in-test (ZIPFoundation writes a
  tiny container.xml/OPF/two-chapter XHTML zip to a temp dir) → assert
  chapter count, order, paragraph text, title.
- `PDFParser`: generate a one-page PDF with PDFKit in-test → assert text
  extraction round-trips.

## Verification (must pass before done)

```sh
xcodegen generate
xcodebuild -project Hearsay.xcodeproj -scheme Hearsay \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project Hearsay.xcodeproj -scheme Hearsay \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project Hearsay.xcodeproj -scheme Hearsay \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO test   # unit tests
```

Zero warnings is not required; zero errors on both platforms is.

## Out of scope (v1)

Nested folders, OCR for scanned PDFs, sleep timer, per-book speed overrides,
watchOS, DRM'd EPUBs.

---

# v1.1 changes

Four changes; the PDF ones share one mechanism (the clean↔raw offset map).

## 1. Speed is a WPM slider

- The UI speaks **words per minute**, not multipliers. Nominal base stays
  190 wpm = 1.0×, so the range is 95–570 wpm (`multiplier = wpm / 190`).
- `RateMapper` gains `baseWPM = 190`, `wpm(for:)`, `multiplier(forWPM:)`,
  and min/max WPM constants derived from the multiplier bounds.
- `ControlsBar`: the preset-cycling speed *button* is replaced by an
  always-visible inline `Slider` (95...570, step 5) with a tortoise icon at
  the left end, hare at the right, and a monospaced "325 wpm" label.
  `SettingsView`'s default-speed slider switches to the same WPM units.
- `AppState` keeps storing the multiplier (`speedMultiplier`) so existing
  persisted values keep working; the WPM conversion lives at the UI edge.

## 2. In-place PDF highlighting (PDF page view)

PDF books now render the **actual PDF pages** (`PDFView`); the spoken word
is highlighted on the page itself. The extracted-text reader remains for
EPUBs only. RSVP stays available for both formats.

### The clean↔raw map

`PDFParser` emits, alongside the cleaned `fullText`, a Codable
`PDFPositionMap`:

```swift
struct PDFPositionMap: Codable {
  struct Segment: Codable { var cleanStart: Int; var rawStart: Int; var length: Int }
  struct Page:    Codable { var pageIndex: Int; var cleanStart: Int; var cleanLength: Int
                            var segments: [Segment] }   // rawStart is into page.string, UTF-16
  var pages: [Page]
}
```

- A segment is a maximal run where cleaned characters map 1:1 onto raw
  page characters. Whitespace collapse ends a segment; de-hyphenation
  (`-\n` join) ends a segment; a dot-leader run (v1.2, see §3 below) ends a
  segment; dropped header/footer lines simply produce no segments.
- Cleaning must be rewritten to emit segments as it goes (char-run copier),
  replacing any regex-based cleaning that loses provenance.
- Lookups (binary search pages by `cleanStart`, then segments):
  - clean offset → (pageIndex, raw offset).
  - clean `NSRange` → (pageIndex, raw `NSRange`) spanning from the first to
    the last mapped char (a de-hyphenated word maps to a raw range that
    includes the hyphen — visually correct). If a range crosses pages, clamp
    to the start page's portion.
  - raw (pageIndex, offset) → clean offset (for tap-to-jump), snapping into
    the nearest segment when the tap lands on stripped text.
- `BookContent` gains `var pdfMap: PDFPositionMap?`; bump the
  `ContentCache` version so stale caches re-parse.

### PDFReaderView

Platform-representable wrapping `PDFView` (`usePageViewController` off,
`displayMode = .singlePageContinuous`, `autoScales = true`):

- On `currentWordRange` change: map to (page, raw range) →
  `page.selection(for: rawRange)` → set as `highlightedSelections`
  (accent-ish color via `selection.color`) — never `currentSelection`.
- Auto-follow: if `isFollowing` and the selection is off-screen, scroll with
  `go(to:)`. Wrap programmatic scrolls in a flag; any visible-rect change
  without the flag set means the user scrolled → `isFollowing = false`
  (same "Resume following" pill as the text reader, overlaid on the view).
- Tap/click-to-jump: hit point → `page(for:nearest:)` →
  `PDFPage.characterIndex(at:)` → reverse-map to clean offset →
  `engine.seek(toOffset:)`. Ignore taps that reverse-map nowhere.
- The reader shows this view for `.pdf` books; `ReaderView` branches on
  format. Font-size setting doesn't apply to PDF pages (hide it there).

## 3. Structural cleanup — speak only the main text

`PDFParser` grows a pre-pass over all pages before text assembly:

- Per page, split `page.string` into lines with raw ranges. Candidate
  header/footer zone: the first 2 and last 2 non-blank lines of each page.
- **Recurring header/footer detection**: normalize candidates (lowercase,
  strip digits and whitespace); a normalized form seen on ≥ max(3, 30% of
  pages) is a running header/footer → those lines are dropped on every page
  where they appear in a candidate zone.
- **Page-number detection**: candidate-zone lines matching pure page-number
  shapes are dropped: `^\d{1,4}$`, roman numerals (`^[ivxlcdm]{1,7}$`,
  case-insensitive), `^(page\s+)?\d+(\s+of\s+\d+)?$`, and the same wrapped
  in common decorations (`- 12 -`, `— 12 —`, `[12]`, `· 12 ·`).
- Dropped lines never enter `fullText` (and thus are never spoken, never
  highlighted, never counted in the ETA). Everything else — including body
  lines that merely *contain* numbers — is kept.
- EPUBs are unchanged (spine + block extraction already skips furniture).

Unit tests: build multi-page PDFs in-test (Core Text) with running headers,
footers and page numbers in several decorations; assert they are stripped,
that body text survives verbatim, and that clean↔raw round-trips land on
the right page and raw offsets.

## 4. Chapter navigation

- `ControlsBar` gains previous/next-chapter buttons
  (`backward.end.fill` / `forward.end.fill`) flanking the sentence-skip
  buttons, wired to the existing `engine.skipChapter(±1)`; hidden when the
  book has ≤ 1 chapter.
- The current chapter title becomes a tappable `Menu` in the controls bar
  (replacing the toolbar-only chapters menu) listing all chapters with a
  checkmark on the current one — one tap to jump anywhere.
- macOS keyboard shortcuts: ⌘→ / ⌘← for next/previous chapter,
  ⌥⌘→ / ⌥⌘← for sentence skip, space for play/pause (via `.keyboardShortcut`
  on the controls; make sure they don't fight text fields).
- PDF chapters keep coming from the outline; with stripped headers the
  outline destinations must map through the position map (outline → page →
  that page's first clean offset at or after the destination's y, falling
  back to the page's `cleanStart`).

---

# v1.2 changes

Hardening + keyboard + test corpus + OCR.

## 1. Highlight correctness ("dual cursor") and PDF keyboard fixes

- **Replace `highlightedSelections` with a managed highlight annotation.**
  `PDFView.highlightedSelections` does not reliably invalidate the *previous*
  highlight's screen region, leaving a stale second highlight ("dual
  cursor"). Instead the coordinator owns at most one set of
  `PDFAnnotation(.highlight)` objects (one per selection bounds rect —
  hyphen-wrapped words legitimately produce two rects on two lines): on each
  word, remove the old annotations from their page and add the new ones
  (accent color, low alpha, no border). Annotation add/remove invalidates
  correctly on both platforms. This same mechanism is reused by OCR
  highlighting (§4).
- **`PDFView` must stop stealing keys.** Subclass (`ReaderPDFView`) and
  override `keyDown` (macOS) / `pressesBegan` (iOS hardware keyboards): keys
  the app owns — space, `w b { } [ ] j k = - _ +` — are forwarded to a
  `keyHandler: (Character) -> Bool` closure on the coordinator; everything
  else falls through to super. Space must ALWAYS toggle play/pause, never
  page-down.

## 2. Speed keys and vim navigation

One shared `ReaderKeyCommands` table, reachable from both the SwiftUI layer
(hidden buttons with bare `.keyboardShortcut(_, modifiers: [])`, attached to
the reader so they exist for text reader and RSVP too) and the `ReaderPDFView`
key forwarding:

| Key        | Action                                    |
|------------|-------------------------------------------|
| space      | play / pause                              |
| `w` / `b`  | next / previous sentence                  |
| `}` / `{`  | next / previous paragraph                 |
| `]` / `[`  | next / previous chapter                   |
| `j` / `k`  | forward / back 15 seconds                 |
| `=` (`+`)  | speed +10 wpm                             |
| `-` (`_`)  | speed −10 wpm                             |

- Existing ⌘/⌥⌘ arrow shortcuts stay.
- `SpeechEngine` gains `skipParagraph(_ delta: Int)` (via
  `content.paragraphs`, same clamping as sentences) and
  `skipSeconds(_ seconds: Double)` (seconds → words via the estimator's
  current seconds-per-word, then seek by word index).
- Speed changes via keys go through the same engine path as the slider and
  must update `AppState.speedMultiplier` so the slider/label track.

## 3. Public-domain PDF test corpus

- `tools/fetch-corpus.sh` — curl-based, idempotent, downloads a curated
  manifest (`tools/corpus.tsv`: url, filename, one-line provenance note) of
  ~8–12 public-domain / open-access PDFs into `TestCorpus/` (gitignored).
  Curate for diversity: text-native books (Internet Archive/Gutenberg-style
  scans WITH text layer, arXiv-style papers with running headers, government
  docs with page-number furniture, at least one with a PDF outline, at least
  one image-only scan for OCR). Verify every URL actually resolves before
  committing it to the manifest.
- `HearsayTests/CorpusTests.swift` — `XCTSkip`s when `TestCorpus/` is absent
  (CI-safe). For each PDF present: parse must either succeed or throw a
  typed `ParseError`; on success assert invariants: non-empty `fullText`;
  paragraphs contiguous, non-overlapping, in-bounds; chapters sorted and
  in-bounds; `pdfMap` present with every page slot valid; sampled word
  ranges (every ~200th word) round-trip clean→raw→clean to within the same
  word; tokenization covers ≥ 90% of characters. Log per-file stats
  (pages, chars, stripped-line count) so regressions are visible.
- Corpus location resolved via `HEARSAY_CORPUS_DIR` env var falling back to
  `<repo>/TestCorpus` (tests locate the repo root relative to `#filePath`).
- **Found by the corpus:** contents-page *dot leaders*
  ("Introduction ....... ix") were entering `fullText` — 725k characters, 8%
  of the Constitution Annotated. `PDFTextCleaner` now treats a run of leader
  dots worth four or more (`.` `·` `•` = 1, `‥` = 2, `…` = 3) exactly like a
  collapsed whitespace run: the segment ends, one unmapped space separates
  the entry from its page number, and a leader at the end of a block takes
  the space before it with it. A three-dot ellipsis is untouched.
  `ContentCache.version` → 3.
- **Found by the corpus:** `BookContentBuilder.beginChapter` recorded the
  chapter start *before* the paragraph separator, so seeking to a chapter
  snapped backwards into the previous chapter's last word. The location is
  now taken from the chapter's first paragraph.

## 4. OCR for image-only PDFs (Vision)

- **Detection**: after a normal parse, if the average extractable text per
  page is < 40 chars (or `fullText` is empty), the PDF is treated as
  image-only and takes the OCR path instead of throwing `noReadableText`.
- **Recognition**: per page, render via `PDFPage.thumbnail(of:for:)` at
  ~300 DPI equivalent (cap the long edge at 4000 px), run
  `VNRecognizeTextRequest` (`.accurate`, language correction on).
  Observations → lines sorted into reading order (by descending midY, then
  minX). Join lines into a **synthetic raw page text** (newline-separated).
- **Everything downstream is reused**: the synthetic page text flows through
  the existing `PDFTextCleaner` pipeline (furniture stripping works on OCR'd
  page numbers too) and produces a normal `PDFPositionMap` whose raw offsets
  index the synthetic text. New parallel structure `PDFOCRGeometry`
  (Codable, on `BookContent`): per page, per word, `rawRange` (into the
  synthetic text) + `rect` in PDF page space (convert Vision's normalized
  bottom-left coords through the page's crop box;
  `VNRecognizedText.boundingBox(for:)` gives per-word boxes). Bump
  `ContentCache.version` to 4 (§3's dot-leader change already took 3).
- **Reader**: `usesPDFPages` stays true for OCR books. Highlight: clean
  range → raw range → intersecting OCR words → union rect(s) per line →
  the same managed annotations as §1. Tap-to-jump: page point → nearest
  word rect (within a tolerance) → its rawRange.location → clean offset.
  Auto-follow scrolls to the annotation rect via `go(to:on:)`.
- **Import UX**: OCR happens at import (it's slow and cached);
  `ImportController.progressText` shows "Recognizing page 12 of 340…" via a
  progress callback. A book opened with a stale cache re-OCRs lazily with
  the same message in the reader's loading view.
- **Tests**: build an image-only PDF in-test (draw known text into a bitmap,
  wrap it in a PDF page with no text layer), OCR it, assert the text is
  recovered (fuzzy — Vision's exact output may vary; assert key words
  present), geometry maps a sampled word to a plausible rect, and a
  synthetic page-number line is stripped. Mark the test to skip gracefully
  if Vision is unavailable in the test environment.

## 5. Hardening (fix all)

- PDF with a valid cache but a missing/undownloadable file must fall back to
  the extracted-text reader (with the cached content) instead of failing the
  whole open.
- Window resize on macOS must not count as a user scroll (don't drop
  follow-along on live-resize; compare scroll origin, not bounds).
- `ImportController`: importing the same file twice should reuse/replace,
  not duplicate (compare stored file name + size).
- `FileStore.waitForDownload`: surface progress if trivially available;
  ensure the 60 s timeout produces the friendly error, not a spin.
- Audit every `try?`-swallowed error on the import/open path: each must
  either surface to the user or log via the existing `Logger`s.
- `SpeechEngine.skipSentence/skipParagraph/skipChapter` at the ends of the
  book must clamp silently (no crash, no wrap).

---

# v1.3 changes

## 1. Geometry-aware furniture removal (the Plato problem)

Real books (test case: Plato, *Complete Works* — Stephanus margin letters
`b c d e`, margin section numbers `33`/`249`, running heads `Apology 31` /
`270 Sophist`, bottom footnotes) defeat string-order heuristics: marginalia
arrive as runs of standalone lines anywhere in `page.string`, pushing real
furniture out of the first/last-2 candidate zone.

`PDFTextCleaner` classification moves from string order to **page geometry**:

- Each `PDFRawLine` gains a bounding rect and a line height, from
  `PDFPage.selection(for:)` + `PDFSelection.bounds(for:)` — one call per
  non-blank line. **Not** `PDFPage.characterBounds(at:)`, which this spec
  originally called for: its index space does not agree with
  `PDFPage.string`'s UTF-16 offsets (newlines and ligatures desynchronise
  it), so on a fifty-line page the later lines' rects belong to entirely
  different glyphs. `selection(for:)` is the same primitive the reader
  already highlights raw ranges with, and it is exact. Measured cost on the
  2,882-page CONAN file: +8.8 s. (Was: "`PDFPage.characterBounds(at:)` for
  the line's first + last characters".)
- **Body column detection**: per document (sample up to ~40 evenly spaced
  pages), histogram the x-extents of candidate body lines → dominant column
  [x0, x1] and median body line height.
- **Marginalia**: lines lying substantially outside the column (their
  x-range doesn't overlap the column's central 80%), or tiny-width lines
  (≤ ~4 chars) that start left of column x0 or end right of column x1 →
  dropped, wherever they appear in the string.
- **Running heads / footers / page numbers**: lines whose y places them
  above the body top or below the body bottom (top/bottom ~8% of the crop
  box, tuned against the corpus) are the new candidate zone — the existing
  recurrence (`furnitureKey`) and page-number-shape rules run on that zone
  instead of "first/last 2 non-blank".
- **Footnotes (conservative)**: contiguous run of lines at the bottom of
  the body whose line height is < 0.85 × body median AND whose first line
  matches a footnote-lead shape (`^\d{1,3}\.` or a superscript-ish marker).
  When in doubt, keep the text.
- Geometry can be unavailable (`characterBounds` returning zero rects; the
  OCR synthetic text path keeps its own geometry). The string-order
  classifier stays as the fallback; the geometric one is used whenever ≥
  ~80% of a page's lines have usable bounds. OCR pages can feed their
  Vision word boxes through the same classifier.
- Performance: this runs at import only. Budget: the 2,882-page CONAN
  corpus file must stay under ~4× its current parse time (10 s → ≤ 40 s);
  corpus stats print parse time per file.

**As built** — where measurement against the corpus moved the numbers above:

- The body span is fitted **per page parity**. Mirrored margins put the
  verso page's inner margin exactly where the recto page's body starts, so a
  single union span hides half the marginalia.
- Marginalia = a line whose overlap with the body *span* (not with a column;
  a display equation centred over a two-column gutter is outside both
  columns and is not marginalia) is under 25% of its width, and which is
  ≤ 8 characters or under 20% of the span wide.
- The running-head candidate zone is **the white gap under the head**, not a
  fixed 8% band: at most three lines, separated from the rest by a vertical
  gap ≥ 1.4× the page's own line pitch. A fixed band is either too generous
  (it reaches into the body's first lines and, at the bottom of a
  three-column tax publication, eats the last line of column one) or too
  tight (Plato sets its heads 9 pt above the text on a 648 pt page).
- Recurrence gets **two thresholds**. The string-order zone keeps v1.2's
  30%-of-pages bar; a line the geometry puts alone above the body needs only
  4 pages, because an anthology's running heads are per-work — "Sophist"
  heads 3% of Plato's *Complete Works*.
- Footnote height ratio is **0.90**, not 0.85: Plato's notes measure 0.84 to
  0.86 of the body depending on whether a superscript reference lifts the
  line box, and a hard 0.85 splits a note block in half.

## 2. Private (internal) corpus

Copyrighted books can't ship in `tools/corpus.tsv`. New: `PrivateCorpus/`
(gitignored) + `HEARSAY_PRIVATE_CORPUS_DIR` override. `CorpusTests` runs the
same structural invariants over every PDF found there (no baked-in
expectations, files vary by machine) and prints the same stats line.
Optional `PrivateCorpus/expectations.tsv` (filename → must-not-contain
substrings, e.g. Stephanus letters for Plato) consulted when present.
Document in CLAUDE.md.

## 3. Chapter browser UI

Replace the tiny chapter menu with a proper browser (macOS: popover from
the chapter title; iOS: sheet): list of chapters with title, location
(PDF: "p. 214" via `pdfMap`; EPUB: "37%"), per-chapter length as estimated
listening time at the current speed, a progress bar/checkmark state for
finished/current/upcoming, and the current chapter auto-scrolled into view.
Tap jumps and re-enables follow. The controls-bar title stays as the
trigger; ⌘/[ ] keys unchanged.

## 4. Visual folders

Folders become first-class in the library grid, Books-app style: when "All
Books" is selected, a "Folders" section renders folder cards (2×2 stack of
up-to-4 book covers, folder name, book count, aggregate time-left) above
the "Books" section listing loose books (books with no folder). Tapping a
folder card selects that folder (same navigation as the sidebar). Sidebar
stays for management (rename/delete) and drag-targets. Books inside a
folder show when the folder is selected, as today. Context menu on the
card: rename, delete (books go loose, not deleted).

## 5. Speed: range, honesty, per-voice calibration

- Raise the ceiling: multiplier range 0.5–4.2 → nominal WPM slider 95–800.
  Extend the `RateMapper` curve with an anchor ~4.2× → AVSpeech rate ≈ 0.88
  (still < 1.0 hard max), keeping it monotonic; presets/tests updated.
- Honesty: the label shows the target ("600 wpm"); while playing and
  calibrated, it also shows the measured rate ("≈ 583 actual"), from the
  existing estimator. Compact voices garble well before 800 — that's
  documented in the UI via a footnote in Settings, not blocked.
- Per-voice calibration: the estimator's calibrated seconds-per-word is
  persisted per voice identifier (`AppStorage` dictionary, updated on
  pause/unload) and seeds the estimator when that voice is next used, so
  the ETA and the "actual" label are immediately honest per voice.

## 6. Standalone macOS install

`tools/install-macos.sh`: Release build (own derived-data dir), `ditto`
into `/Applications/hearsay.app`, print the result. Document in README.

---

# v1.4 changes

## 1. Vim keybindings, phases 1–3 of docs/KEYBINDINGS.md

Implement the plan in docs/KEYBINDINGS.md: Phase 1 (fidelity remap: w/b
words, (/) and j/k sentences, h/l words, J/K ±15 s, gg/G book ends, 0/$
paragraph start/end, {/} paragraphs, [/] chapters unchanged), Phase 2
(count prefixes, digit buffer with ~600 ms timeout, Esc cancels), and from
Phase 3: `?` help overlay (generated from the command table), `zz`
re-center/re-follow, `m{a-z}` + `'{a-z}` marks persisted per book (offset
dictionary on the Book model, CloudKit-compatible), `/` search over
fullText with `n`/`N`. `.` repeat-last-motion may be dropped if time-boxed
out — note it. Engine gains `skipWord(±1)`. Two-key sequences (`gg`, `m a`,
`' a`) need a small pending-state machine in the key dispatch — same
machinery as counts. Update docs/KEYBINDINGS.md "Today" table to match
what shipped.

## 2. Speed row shows a whole-document estimate, not live "actual"

Drop the "≈ N actual" line. In its place: the estimated duration of the
ENTIRE current document at the chosen speed ("whole book ≈ 11h 04m"),
computed as totalWords × secondsPerWord (per-voice calibration and live
EWMA still feed secondsPerWord — the calibration plumbing stays, only the
readout changes). It must update live while the speed slider drags, so the
user can pick a speed by total duration. Library cards and the progress
row's time-left are unchanged.

## 3. Gamification: statistics + achievements

- New SwiftData models (CloudKit-compatible: defaulted properties, optional
  relationships): `ListeningDay` (day: Date normalized to start-of-day,
  seconds: Double, words: Int, booksFinished: Int) and `AchievementState`
  (achievementID: String, unlockedAt: Date).
- `StatsRecorder` (@MainActor, owned by the app, handed to SpeechEngine):
  accumulates listening seconds (wall clock between word boundaries, gaps
  > 5 s discarded) and words heard; flushes to the day's `ListeningDay` at
  most every 30 s and on pause/unload. Book finished → increments.
- Streaks derived, not stored: consecutive days with ≥ 10 minutes.
- `AchievementCatalog`: static definitions (id, title, detail, SF Symbol,
  criterion over a `StatsSnapshot`). 12–16 achievements across: firsts
  (first book started/finished), volume (10k/100k/1M words; 1h/10h/100h),
  streaks (3/7/30 days), behavior (finish a book ≥ 500 pages, listen at
  ≥ 600 wpm for 10+ min, finish a book entirely in one day, use RSVP for
  10 min, listen before 7am or after midnight). Evaluated on flush;
  new unlocks surface as a small in-app banner (auto-dismiss) and are
  never re-shown.
- `StatsView`: entry from the library toolbar (chart.bar icon) — macOS
  sheet/window, iOS sheet. Sections: today + this week summary; a Swift
  Charts bar chart of the last 14 days (minutes/day); all-time totals
  (hours, words, books finished, best streak, top sustained wpm); the
  achievements grid (unlocked in color with date, locked greyed with
  criterion hint).
- All stats work must degrade cleanly when the model container is
  local-only, and never block or stutter playback (writes off the hot
  path, throttled).

---

# v1.5 changes — workstream G (reading-app improvements)

Workstream F of the same wave (the deterministic duration model:
`BookDurationModel`, `SilentRenderer`, `DurationCache`) is described by its
own code; this section covers the six improvements that shipped beside it.

## G1. Sleep timer

Falling asleep to a book is half the point. `ControlsBar` gets a moon menu — 5 / 15 / 30 /
60 minutes, "End of chapter" (only for a book that has chapters), and Off
once armed — with the countdown shown beside the moon while it runs. The
rules are pure (`Speech/SleepTimer.swift`); the engine owns only the
one-second ticker and the `pause()` call, because it owns `pause()`.

- Firing **pauses**, never unloads: the reader is still open and the book is
  still where it was.
- "End of chapter" fires at the first *spoken* word boundary that lands in
  another chapter. A seek re-aims it rather than firing it.
- Pausing by hand does **not** disarm a clock timer — not interacting is the
  state the timer exists for — but a timer left idle for more than an hour
  is thrown away, so arming one and never playing can't fire tomorrow.
- Nothing is persisted; the timer dies with the reader (`unload`).

## G2. Voice preview

A speaker button on every `VoicePicker` row speaks one fixed sentence in
that voice at the reader's current rate. It runs on a **third**
`AVSpeechSynthesizer` (`Speech/VoicePreviewer.swift`): the playback
synthesizer is mid-book and the duration model's `SilentRenderer` is
measuring it, and neither may be disturbed to say eight words. Starting a
preview stops the previous one; closing the picker stops it.

## G3. Per-book voice and speed

`Book` gains `preferredVoiceIdentifier: String?` and
`preferredSpeedMultiplier: Double?` (optional and nil-defaulted, so CloudKit
mirrors them into the existing record type). The reader applies the book's
values when it has them and the `AppState` defaults otherwise, through the
ordinary `engine.load` / `setVoice` / `setSpeed` path — so a per-book speed
is keyed and cached by the duration model exactly like a global one.
Changing either in a loaded reader writes **both** the book override and the
global default: the last-used values stay the default for the next book, so
a user who never thinks about this sees no change. Library cards price a
book at its own speed.

## G4. Library search and sort

`.searchable` over the grid, matching title or author case- and
diacritic-insensitively ("bronte" finds "Brontë"), and a sort menu (Recent /
Title / Author, persisted in `AppState`). Both are pure functions in
`Library/LibrarySort.swift`. A search in "All Books" looks through the whole
library, folders included — the book you are searching for is the one you
can't see — and the folder shelf steps aside while it runs.

## G5. Accessibility sweep

Labels and values on the transport buttons (play/pause follows state), both
sliders, the sleep menu, the voice rows, and the library and folder cards.
Every spoken figure is built by a pure function so its wording is tested:
`DurationFormatter.spoken` ("1 hour 10 minutes", not "one h ten m"),
`RateMapper.spokenWPM` ("240 words a minute", not "240 w p m") and
`ReadingLabels`. The transport row's hit areas are ≥ 44 pt on iOS only —
the same minimum on macOS would double the height of a row of 17-point
glyphs. RSVP is `updatesFrequently`, so VoiceOver stops interrupting itself
several times a second over words that are already being read aloud.

## G6. Help and search discoverability

The key grammar and the search bar were both key-only, which on a phone
means unreachable. The reader toolbar gets a `?` button on macOS (tooltip
"Keyboard shortcuts") and a menu on iOS with "Search in Book" and "Keyboard
Shortcuts". No new key is bound anywhere: these are buttons onto commands
`ReaderKeyCommands` already owns.

# v1.6 changes — EPUB fidelity

Three things the XHTML walk did badly enough to be worth naming. All three
live in `Parsing/EPUBParser.swift`; none of them change the PDF pipeline.

## 1. `<br/>` is a line, not a space

A `<br/>` used to become a space, so verse arrived as one run-on paragraph.
It cannot simply end a paragraph either: the countless books converted from
hard-wrapped plain text put one at the end of every line, and splitting there
would shatter prose into one paragraph per line and read it with a pause
after each.

So `pieces(from:)` distinguishes the two by *how many* there are. A lone
break becomes a real newline inside the paragraph — the reader shows the
line, the synthesiser reads straight through it, and a stanza stays one
paragraph. A run of two or more, which is how those same converted books
write a paragraph break, starts a new paragraph. Leading and trailing breaks
contribute nothing.

Paragraph text may therefore contain `\n`. It is still one paragraph, one
range, one entry in `BookContent.paragraphs`; `Text` renders the break and
nothing downstream has to care.

## 2. MathML is spoken or dropped, never garbled

Every `<math>` was walked as prose, so a TeX `<annotation>` fallback came out
as glyph soup. Now `spokenMath(_:)` decides:

- `alttext` wins — it is what the author wrote for exactly this purpose;
- otherwise a **flat** expression (symbols, numbers, operators in a row) is
  folded into the sentence with a space between elements, which is how it
  would be read anyway: `<mi>x</mi><mo>=</mo><mn>2</mn>` → "x = 2";
- otherwise — a fraction, radical, matrix, any of `twoDimensionalMathTags` —
  it is dropped. Read in document order those lie: one-half says "1 2".

`annotation`, `annotation-xml` and `mphantom` join `skippedTags`, and the
invisible structural operators (U+2061–U+2064, U+200B) are stripped. Scripts
(`msup`, `msub` and friends) are deliberately *not* two-dimensional: "x 2"
and "H 2 O" are close enough to how they are read aloud.

## 3. SVG carries text

SVG was skipped wholesale, which is right for a decorative drawing and wrong
for a fixed-layout book — a comic, or a scan typeset as SVG text — where the
whole page lives inside the element and skipping it imported the book as "no
readable text". `svgText(_:)` keeps `<title>`, `<desc>` and `<text>` (walking
the `<tspan>`s inside a run), one line each, and ignores the geometry. A book
with genuinely no text layer still throws `noReadableText`, which already
says "scanned or image-only".

## 4. Inline formatting survives, behind a toggle

The parser threw away every inline tag: `<em>`, `<strong>`, `<code>` and the
rest were folded into the paragraph as plain text. Now a paragraph carries
`[StyleRun]` — paragraph-local UTF-16 ranges plus a `TextStyle` option set of
bold / italic / monospaced / underline — and the reader shows them.

Scope, stated once so it isn't relitigated: this is **visual only**.
`AVSpeechUtterance` has no SSML and no emphasis control, so nothing here can
reach the voice. It is also a small fixed set of *traits*, not a stylesheet:
fonts, sizes, colours and CSS stay discarded, because the reader owns its own
typography and always will.

- Traits accumulate down the tree (`styleTags`), so `<strong><em>` is both and
  `<pre><code>` is monospaced once.
- `pieces(from:)` collapses whitespace and records the spans **in one pass**.
  It has to: collapsing a run of spaces moves every boundary after it, so runs
  recorded against the raw markup would all be wrong by the time it is clean.
  A joining space takes the intersection of the styles either side, so a bold
  phrase stays one run and an underline never leaks past its word.
- `RichText.runs(length:styles:highlight:)` is pure and tested on its own: it
  cuts a paragraph at every boundary either the styles or the spoken-word
  highlight introduces, unions overlapping spans, merges runs that are the
  same, and clamps whatever nonsense a real book contains. A boundary off by
  one here is a highlight that drifts off the word, which is the one thing in
  this app that must never happen.
- `ParagraphText` keeps its performance contract. With no styles it takes the
  old path exactly — a plain `Text`, or one attributed string for the single
  paragraph being spoken. The `Equatable` conformance gained `styles`.

The toggle is `AppState.richFormattingEnabled` (UserDefaults, **on** by
default: a book that italicises a title means it). Reader toolbar — the "More"
menu on iOS, a `textformat` menu on macOS — shown only when the reader is
reflowing text, since a PDF is displayed as its own pages and already has its
formatting. Also in Settings ▸ Reader. Off passes an empty style list, which
costs exactly what it did before.

`ContentCache.version` → 6: every cached EPUB predates both the v1.6 text
changes and the styles.

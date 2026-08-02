# Lullaby — spec

A macOS + iOS app that reads PDFs and EPUBs aloud using native system voices
(`AVSpeechSynthesizer`), with a follow-along word cursor, speed control, RSVP
mode, folders, iCloud sync, and a live time-remaining estimate.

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
- XcodeGen `project.yml` → single app target `Lullaby` with
  `supportedDestinations: [iOS, macOS]`. If multiplatform-target generation
  misbehaves, fall back to two targets sharing the same sources.
- Bundle id `zip.adi.lullaby`; iCloud container `iCloud.zip.adi.lullaby`.
- SPM packages: ZIPFoundation (EPUB unzip), SwiftSoup (XHTML → text).
- Signing: `CODE_SIGN_STYLE=Automatic`; `DEVELOPMENT_TEAM` comes from an
  optional gitignored `Signing.xcconfig` (document this in README/CLAUDE.md).
  CI/verification builds use `CODE_SIGNING_ALLOWED=NO`.

```
Lullaby/
  App/            LullabyApp.swift, AppState
  Models/         Book, Folder (SwiftData)
  Parsing/        BookParser protocol, PDFParser, EPUBParser, BookContent
  Speech/         SpeechEngine, RateMapper, TimeRemainingEstimator
  Library/        LibraryView, BookCard, ImportController, FolderSidebar
  Reader/         ReaderView, ParagraphText, ControlsBar, RSVPView, VoicePicker
  Storage/        FileStore (iCloud/local container), ContentCache
  Support/        extensions, platform shims
docs/SPEC.md
project.yml, CLAUDE.md, README.md, .gitignore
LullabyTests/     (unit tests: parsers, offset math, rate mapping, ETA)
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
- Tap-to-jump: tap gesture on a paragraph → hit-test the tapped word.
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
  (`cloudKitDatabase: .private("iCloud.zip.adi.lullaby")`), on throw fall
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

## Tests (`LullabyTests`, macOS destination is fine)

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
xcodebuild -project Lullaby.xcodeproj -scheme Lullaby \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project Lullaby.xcodeproj -scheme Lullaby \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project Lullaby.xcodeproj -scheme Lullaby \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO test   # unit tests
```

Zero warnings is not required; zero errors on both platforms is.

## Out of scope (v1)

Nested folders, PDF page-image view with in-page highlight, OCR for scanned
PDFs, sleep timer, per-book speed overrides, watchOS, DRM'd EPUBs.

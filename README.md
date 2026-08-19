<p align="center">
  <img src="Hearsay/Assets.xcassets/AppIcon.appiconset/icon_256.png" alt="" width="160">
</p>

# hearsay

A macOS + iOS app that reads PDFs and EPUBs aloud with native system voices,
a follow-along word cursor, speed control, RSVP mode, folders, iCloud sync
and a deterministic time-remaining estimate. There is a sleep timer, voices
can be auditioned before they are chosen, each book remembers its own voice
and speed, and the library is searchable and sortable. An EPUB's own emphasis
— italics, bold, code — is shown in the reflowed text, and can be switched
off.

Full behavioural spec: [`docs/SPEC.md`](docs/SPEC.md).

## Requirements

- Xcode 26 or newer (built against iOS 26.5 / macOS 26.5 SDKs)
- Deployment targets: iOS 18.0, macOS 15.0
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)

## Getting started

```sh
xcodegen generate
open Hearsay.xcodeproj
```

`Hearsay.xcodeproj` is **generated** and is not in git. Edit `project.yml`
and re-run `xcodegen generate` after any change to targets, sources,
build settings or Info.plist keys.

Swift package dependencies (ZIPFoundation, SwiftSoup) resolve automatically
on the first build.

### Signing

The project builds unsigned out of the box. To run on a device, drop a
gitignored `Signing.xcconfig` next to `Base.xcconfig`:

```
DEVELOPMENT_TEAM = ABCDE12345
```

`Base.xcconfig` pulls it in with an optional `#include?`, so its absence is
harmless. Verification builds use `CODE_SIGNING_ALLOWED=NO`.

By default the app signs with the **free-team entitlements** (no iCloud) —
personal development teams cannot sign the iCloud capability, and the app
degrades to local-only storage automatically. With a paid Apple Developer
team, opt into iCloud sync by adding to `Signing.xcconfig`:

```
HEARSAY_ENTITLEMENTS_MACOS = Hearsay/App/Hearsay-macOS.entitlements
HEARSAY_ENTITLEMENTS_IOS = Hearsay/App/Hearsay-iOS.entitlements
```

and registering the `iCloud.zip.adi.hearsay` container in the developer
portal.

## Install on your Mac

To use hearsay as a normal app rather than running it from Xcode:

```sh
tools/install-macos.sh
```

It regenerates the project, builds the **Release** configuration into its own
derived-data directory (`build/install-dd`, gitignored), and `ditto`s the
result into `/Applications/hearsay.app`, replacing any previous copy
atomically. Override the destination with
`HEARSAY_INSTALL_DIR=~/Applications` (useful when `/Applications` needs
`sudo`).

Release builds sign exactly like Debug ones: through the optional
`Signing.xcconfig` described above. With no `Signing.xcconfig` the app is
signed to run locally, which is fine for your own machine but not for
distribution. And with the default free-team entitlements, **iCloud stays
off** — the installed app keeps its library and book files on the device.
Opt into iCloud by setting a paid team's `DEVELOPMENT_TEAM` and the two
`HEARSAY_ENTITLEMENTS_*` overrides in `Signing.xcconfig` before running the
script.

## Verification

All three must pass:

```sh
xcodegen generate
xcodebuild -project Hearsay.xcodeproj -scheme Hearsay \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project Hearsay.xcodeproj -scheme Hearsay \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project Hearsay.xcodeproj -scheme Hearsay \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO test
```

## Layout

```
Hearsay/
  App/        HearsayApp, AppState, SettingsView, Info.plist, entitlements
  Models/     Book, Folder (SwiftData, CloudKit-compatible)
  Parsing/    BookContent, BookParser, PDFParser, EPUBParser
  Speech/     SpeechEngine, RateMapper, TimeRemainingEstimator, Tokenization,
              VoiceCalibration (per-voice measured pace)
  Library/    LibraryView, BookCard, FolderCard, FolderSidebar, ImportController
  Reader/     ReaderView, ParagraphText, ControlsBar, ChapterBrowser, RSVPView,
              VoicePicker
  Storage/    FileStore, ContentCache, Persistence
  Support/    extensions, platform shims
HearsayTests/ parsers, offset math, rate mapping, ETA
```

## How it works

**One coordinate system.** Every position — reading progress, the spoken
word, paragraph and chapter boundaries — is a UTF-16 offset into
`BookContent.fullText`. That is what `NSRange` uses and what
`AVSpeechSynthesizer` reports, so nothing ever has to be converted.

**Speech.** `SpeechEngine` splits the text into sentences with `NLTokenizer`,
groups 2–4 of them per `AVSpeechUtterance`, and keeps at most two queued so
re-seeking and speed changes take effect quickly. Each utterance remembers
its base offset; `willSpeakRangeOfSpeechString` is republished as one global
word range that drives the reader highlight, RSVP, the ETA and progress
persistence. `AVSpeechUtterance.rate` cannot change mid-utterance, so
changing speed stops and re-enqueues from the current word.

**Reader performance.** Only the paragraph containing the current word builds
an `AttributedString`; every other paragraph renders plain `Text`.
`ParagraphText` is `Equatable`, so untouched paragraphs are not re-rendered.
The book's attributed text is never rebuilt as a whole.

**Storage.** Library metadata lives in SwiftData, backed by CloudKit when the
iCloud entitlement and an iCloud account are both present and by a local
store otherwise. Book files go to the app's iCloud Drive container, or local
Documents when there isn't one. Extracted text is cached as JSON in
Application Support — local only, since it is cheap to regenerate.

The active storage mode is shown in Settings (macOS: ⌘,; iOS: the gear in
the library toolbar).

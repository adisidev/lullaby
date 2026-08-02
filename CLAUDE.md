# CLAUDE.md — working notes for agents

## The Xcode project is GENERATED

`Lullaby.xcodeproj` is produced by [XcodeGen](https://github.com/yonaskolb/XcodeGen)
from `project.yml`, and it is **gitignored**.

- Edit `project.yml`, then run `xcodegen generate` (binary at
  `/opt/homebrew/bin/xcodegen`).
- **Never edit `Lullaby.xcodeproj/project.pbxproj` directly** — every change
  is destroyed on the next generate.
- `Lullaby/App/Info.plist` is also generated, from the `info.properties`
  block in `project.yml`. Same rule: edit the yml, not the plist.
- Entitlements files (`Lullaby/App/Lullaby-{iOS,macOS}.entitlements`) are
  hand-written and *are* tracked. They're wired up with
  `CODE_SIGN_ENTITLEMENTS[sdk=...]` conditionals in `project.yml`.
- New source files are picked up automatically (the target globs the
  `Lullaby/` directory), but the project must still be regenerated before
  Xcode sees them.

## Verification

The three commands that must pass before any change is considered done:

```sh
xcodegen generate
xcodebuild -project Lullaby.xcodeproj -scheme Lullaby \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project Lullaby.xcodeproj -scheme Lullaby \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project Lullaby.xcodeproj -scheme Lullaby \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO test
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
  attributed string for the whole book.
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

Entitlements have two flavours, selected by the `LULLABY_ENTITLEMENTS_MACOS`
/ `LULLABY_ENTITLEMENTS_IOS` settings (defaults in `Base.xcconfig`):

- `Lullaby-{macOS,iOS}-free.entitlements` (**default**) — no iCloud, signs
  with a free personal team. The app runs fully; storage is local-only.
- `Lullaby-{macOS,iOS}.entitlements` — full iCloud (CloudKit + Documents).
  Requires a **paid** Apple Developer team; personal teams cannot sign these
  ("do not support the iCloud capability"). Opt in by overriding the two
  settings in `Signing.xcconfig`.

## Don't

- Don't commit `Lullaby.xcodeproj/`, `Signing.xcconfig`, or `.DS_Store`.
- Don't add features to `docs/SPEC.md`'s "out of scope" list without asking.

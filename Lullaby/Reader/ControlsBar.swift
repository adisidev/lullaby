import PDFKit
import SwiftUI

/// Transport + chapter navigation + speed (words per minute) + voice + RSVP +
/// a seekable progress row.
struct ControlsBar: View {
    let engine: SpeechEngine
    @Binding var rsvpEnabled: Bool
    @Binding var voiceIdentifier: String?
    @Binding var speedMultiplier: Double
    /// Present for PDF books whose pages loaded. Only the chapter browser uses
    /// it, and only to read the *printed* page labels off the document.
    var pdfDocument: PDFDocument?
    /// Called whenever the user jumps somewhere, so the reader can re-enable
    /// follow-along.
    var onNavigate: () -> Void = {}

    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0
    @State private var showVoicePicker = false
    @State private var showChapters = false

    private var chapters: [Chapter] { engine.content?.chapters ?? [] }
    private var hasChapters: Bool { chapters.count > 1 }

    var body: some View {
        VStack(spacing: 10) {
            transportRow
            speedRow
            progressRow
        }
        // Eight 44-point targets and the row's own padding is more than an
        // iPhone SE is wide, so the touch build spends less on the margin.
        .padding(.horizontal, barHorizontalPadding)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .background(.bar)
        .sheet(isPresented: $showVoicePicker) {
            VoicePicker(selection: $voiceIdentifier, multiplier: speedMultiplier) { identifier in
                engine.setVoice(identifier)
            }
        }
    }

    /// iOS wants 44×44 under every finger; on macOS the same minimum would
    /// stretch a dense transport row of 17pt glyphs into something twice the
    /// height it needs. Only the touch platform pays for it (v1.5 §G5).
    private var tapTarget: CGFloat {
        #if os(iOS)
        44
        #else
        28
        #endif
    }

    private var barHorizontalPadding: CGFloat {
        #if os(iOS)
        8
        #else
        16
        #endif
    }

    // MARK: - Transport

    private var transportRow: some View {
        HStack(spacing: 6) {
            if hasChapters {
                Button {
                    engine.skipChapter(-1)
                    onNavigate()
                } label: {
                    transportIcon("backward.end.fill")
                }
                .keyboardShortcut(.leftArrow, modifiers: .command)
                .help("Previous chapter")
                .accessibilityLabel("Previous chapter")
            }

            Button {
                engine.skipSentence(-1)
                onNavigate()
            } label: {
                transportIcon("backward.fill")
            }
            .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            .help("Previous sentence")
            .accessibilityLabel("Previous sentence")

            Button {
                // Reading the flag first: `togglePlayPause` clears it. A
                // restart jumps the head back to word one, so follow-along has
                // to come back on exactly as it does for any other jump.
                let restarting = engine.didFinishBook && !engine.isPlaying
                engine.togglePlayPause()
                if restarting { onNavigate() }
            } label: {
                Image(systemName: playButtonSymbol)
                    .font(.system(size: 38))
                    .symbolRenderingMode(.hierarchical)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(minWidth: tapTarget, minHeight: tapTarget)
                    .contentShape(Rectangle())
            }
            // No `.keyboardShortcut(.space)` here: every bare-key shortcut is
            // owned by `ReaderView`'s `ReaderKeyCommands` layer, so there is
            // exactly one registration per key. The ⌘/⌥⌘ arrow equivalents
            // below stay on the buttons they belong to.
            .help(playButtonHelp)
            .accessibilityLabel(playButtonHelp)

            Button {
                engine.skipSentence(1)
                onNavigate()
            } label: {
                transportIcon("forward.fill")
            }
            .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            .help("Next sentence")
            .accessibilityLabel("Next sentence")

            // A finished book is otherwise indistinguishable from one paused on
            // its last word — and pressing play there used to re-speak that one
            // word and stop again (D10). Say what the button will do.
            if engine.didFinishBook {
                Text("Finished")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .accessibilityHidden(true)
            }

            if hasChapters {
                Button {
                    engine.skipChapter(1)
                    onNavigate()
                } label: {
                    transportIcon("forward.end.fill")
                }
                .keyboardShortcut(.rightArrow, modifiers: .command)
                .help("Next chapter")
                .accessibilityLabel("Next chapter")
            }

            Spacer(minLength: 0)

            sleepMenu

            Button {
                showVoicePicker = true
            } label: {
                transportIcon("waveform")
            }
            .help("Choose voice")
            .accessibilityLabel("Choose voice")

            Button {
                rsvpEnabled.toggle()
            } label: {
                transportIcon(rsvpEnabled ? "text.viewfinder" : "text.alignleft")
                    .foregroundStyle(rsvpEnabled ? Color.accentColor : Color.primary)
            }
            .help(rsvpEnabled ? "Show the page" : "Rapid reading (RSVP)")
            .accessibilityLabel("Rapid reading")
            .accessibilityValue(rsvpEnabled ? "On" : "Off")
        }
        .font(.system(size: 17))
        .buttonStyle(.plain)
    }

    /// Every transport glyph carries its own hit area, so the thing under a
    /// thumb is at least 44 points on iOS rather than the 17-point glyph.
    private func transportIcon(_ name: String) -> some View {
        Image(systemName: name)
            .frame(minWidth: tapTarget, minHeight: tapTarget)
            .contentShape(Rectangle())
    }

    // MARK: - Sleep timer (v1.5 §G1)

    /// The moon. Filled while armed, with the countdown beside it, because a
    /// timer you can't see the state of is a timer you don't trust to fall
    /// asleep to.
    private var sleepMenu: some View {
        Menu {
            Section("Sleep timer") {
                ForEach(SleepTimer.Option.minuteChoices, id: \.self) { minutes in
                    Button("\(minutes) minutes") { engine.armSleepTimer(.minutes(minutes)) }
                }
                if hasChapters {
                    Button("End of chapter") { engine.armSleepTimer(.endOfChapter) }
                }
                if engine.isSleepTimerArmed {
                    Divider()
                    Button("Off") { engine.cancelSleepTimer() }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: engine.isSleepTimerArmed ? "moon.fill" : "moon")
                    .foregroundStyle(engine.isSleepTimerArmed ? Color.accentColor : Color.primary)
                if let remaining = engine.sleepSecondsRemaining, remaining > 0 {
                    Text(SleepTimer.countdown(remaining))
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(Color.accentColor)
                }
            }
            .frame(minWidth: tapTarget, minHeight: tapTarget)
            .contentShape(Rectangle())
        }
        .menuIndicator(.hidden)
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(SleepTimer.status(mode: engine.sleepTimerMode, remaining: engine.sleepSecondsRemaining))
        .accessibilityLabel("Sleep timer")
        .accessibilityValue(SleepTimer.status(mode: engine.sleepTimerMode,
                                              remaining: engine.sleepSecondsRemaining))
    }

    /// Three states, not two: playing, paused, and *finished* — where the
    /// button restarts the book rather than resuming it (D10).
    private var playButtonSymbol: String {
        if engine.isPlaying { return "pause.circle.fill" }
        return engine.didFinishBook ? "arrow.counterclockwise.circle.fill" : "play.circle.fill"
    }

    private var playButtonHelp: String {
        if engine.isPlaying { return "Pause" }
        return engine.didFinishBook ? "Play again from the start" : "Play"
    }

    // MARK: - Speed (words per minute)

    /// The UI speaks words per minute; `AppState` keeps storing the multiplier
    /// so speeds persisted before v1.1 keep working. The conversion lives here,
    /// at the very edge.
    private var wpmBinding: Binding<Double> {
        Binding(get: { RateMapper.wpm(for: speedMultiplier) },
                set: { newValue in
                    speedMultiplier = RateMapper.multiplier(forWPM: newValue)
                })
    }

    private var speedRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "tortoise.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            Slider(value: wpmBinding,
                   in: RateMapper.minWPM...RateMapper.maxWPM,
                   step: 5) { editing in
                // Rate changes restart the current utterance, so only apply on
                // release rather than on every tick of the drag.
                if !editing { engine.setSpeed(speedMultiplier) }
            }
            .controlSize(.small)
            .accessibilityLabel("Reading speed")
            .accessibilityValue(RateMapper.spokenWPM(wpmBinding.wrappedValue))

            Image(systemName: "hare.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            speedLabel
        }
    }

    /// The target rate, and under it how long the *whole document* takes at
    /// that rate (v1.4 §2) — the number that actually answers "how fast should
    /// I read this?".
    ///
    /// The figure is the duration model's (v1.5 §F): a cushioned estimate the
    /// instant the book opens, replaced by exact rendered seconds as the
    /// background pass lands, and never re-guessed in between. It still tracks
    /// the slider thumb during a drag — `speedMultiplier` is written live by
    /// `wpmBinding` while `engine.speedMultiplier` still holds the applied rate,
    /// and `WholeBookEstimate` scales between the two — so the total moves
    /// before `setSpeed` lands on release.
    private var speedLabel: some View {
        let total = WholeBookEstimate.label(totalSeconds: engine.wholeBookSeconds,
                                            appliedMultiplier: engine.speedMultiplier,
                                            targetMultiplier: speedMultiplier,
                                            isExact: engine.isWholeBookDurationExact)
        let spoken = WholeBookEstimate.accessibilityLabel(totalSeconds: engine.wholeBookSeconds,
                                                          appliedMultiplier: engine.speedMultiplier,
                                                          targetMultiplier: speedMultiplier,
                                                          isExact: engine.isWholeBookDurationExact)

        return VStack(alignment: .trailing, spacing: 0) {
            Text(RateMapper.formatWPM(wpmBinding.wrappedValue))
                .font(.caption.weight(.medium))
            // Always laid out, only drawn once there is a document to price:
            // the controls bar must not change height when a book opens.
            Text(total.isEmpty ? "≈ 00h 00m total" : total)
                .font(.caption2)
                .hidden(total.isEmpty)
        }
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .frame(minWidth: 104, alignment: .trailing)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Reading speed")
        .accessibilityValue(spoken.isEmpty
                            ? RateMapper.spokenWPM(wpmBinding.wrappedValue)
                            : "\(RateMapper.spokenWPM(wpmBinding.wrappedValue)), \(spoken)")
    }

    // MARK: - Progress

    private var progressRow: some View {
        VStack(spacing: 4) {
            Slider(value: sliderBinding, in: 0...1) { editing in
                if editing {
                    isScrubbing = true
                    scrubValue = engine.progress
                } else {
                    isScrubbing = false
                    engine.seek(fraction: scrubValue)
                    onNavigate()
                }
            }
            .controlSize(.small)
            .accessibilityLabel("Reading progress")
            .accessibilityValue(ReadingLabels.progressValue(progress: displayedProgress,
                                                            secondsRemaining: engine.secondsRemaining))

            HStack {
                // Both readouts are the slider's value, spelled properly, so
                // VoiceOver hears them once — and not as "tilde one h ten m".
                Text("\(Int((displayedProgress * 100).rounded()))%")
                    .monospacedDigit()
                    .accessibilityHidden(true)
                Spacer()
                chapterMenu
                Spacer()
                Text(DurationFormatter.timeLeft(engine.secondsRemaining))
                    .monospacedDigit()
                    .accessibilityHidden(true)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    /// One tap on the current chapter title opens the browser (v1.3 §3). The
    /// trigger is unchanged from the old menu; only what it opens is new.
    @ViewBuilder
    private var chapterMenu: some View {
        if hasChapters {
            chapterButton
                .fixedSize()
                .help("Browse chapters")
        } else if let chapter = engine.currentChapterTitle {
            Text(chapter)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private var chapterButton: some View {
        let button = Button {
            showChapters = true
        } label: {
            HStack(spacing: 3) {
                Text(engine.currentChapterTitle ?? "Chapters")
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)

        #if os(macOS)
        return button.popover(isPresented: $showChapters) {
            ChapterBrowser(engine: engine, pdfDocument: pdfDocument, onNavigate: onNavigate)
        }
        #else
        return button.sheet(isPresented: $showChapters) {
            ChapterBrowser(engine: engine, pdfDocument: pdfDocument, onNavigate: onNavigate)
                .presentationDetents([.medium, .large])
        }
        #endif
    }

    private var displayedProgress: Double {
        isScrubbing ? scrubValue : engine.progress
    }

    private var sliderBinding: Binding<Double> {
        Binding(get: { displayedProgress },
                set: { scrubValue = $0 })
    }
}

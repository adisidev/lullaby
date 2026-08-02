import SwiftUI

/// Transport + speed + voice + RSVP + a seekable progress row.
struct ControlsBar: View {
    let engine: SpeechEngine
    @Binding var rsvpEnabled: Bool
    @Binding var voiceIdentifier: String?
    @Binding var speedMultiplier: Double

    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0
    @State private var showSpeedPopover = false
    @State private var showVoicePicker = false

    var body: some View {
        VStack(spacing: 10) {
            transportRow
            progressRow
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .background(.bar)
        .sheet(isPresented: $showVoicePicker) {
            VoicePicker(selection: $voiceIdentifier) { identifier in
                engine.setVoice(identifier)
            }
        }
    }

    // MARK: - Transport

    private var transportRow: some View {
        HStack(spacing: 18) {
            Button {
                engine.skipSentence(-1)
            } label: {
                Image(systemName: "backward.end.fill")
            }
            .help("Previous sentence")

            Button {
                engine.togglePlayPause()
            } label: {
                Image(systemName: engine.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 38))
                    .symbolRenderingMode(.hierarchical)
            }
            .keyboardShortcut(.space, modifiers: [])
            .help(engine.isPlaying ? "Pause" : "Play")

            Button {
                engine.skipSentence(1)
            } label: {
                Image(systemName: "forward.end.fill")
            }
            .help("Next sentence")

            Spacer(minLength: 8)

            speedControl

            Button {
                showVoicePicker = true
            } label: {
                Image(systemName: "waveform")
            }
            .help("Choose voice")

            Button {
                rsvpEnabled.toggle()
            } label: {
                Image(systemName: rsvpEnabled ? "text.viewfinder" : "text.alignleft")
                    .foregroundStyle(rsvpEnabled ? Color.accentColor : Color.primary)
            }
            .help(rsvpEnabled ? "Show the page" : "Rapid reading (RSVP)")
        }
        .font(.system(size: 17))
        .buttonStyle(.plain)
    }

    private var speedControl: some View {
        Button {
            let next = RateMapper.nextPreset(after: speedMultiplier)
            speedMultiplier = next
            engine.setSpeed(next)
        } label: {
            Text(RateMapper.format(speedMultiplier))
                .font(.callout.weight(.medium))
                .monospacedDigit()
                .frame(minWidth: 46)
                .padding(.vertical, 5)
                .background(Color.primary.opacity(0.08), in: Capsule())
        }
        .buttonStyle(.plain)
        .help("Tap to cycle speed, long-press for fine control")
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.4).onEnded { _ in showSpeedPopover = true }
        )
        .popover(isPresented: $showSpeedPopover) {
            speedPopover
        }
    }

    private var speedPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Speed")
                    .font(.headline)
                Spacer()
                Text(RateMapper.format(speedMultiplier))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { speedMultiplier },
                                  set: { newValue in
                                      let snapped = (newValue * 10).rounded() / 10
                                      speedMultiplier = snapped
                                  }),
                   in: RateMapper.minMultiplier...RateMapper.maxMultiplier,
                   step: 0.1) { editing in
                if !editing { engine.setSpeed(speedMultiplier) }
            }
            HStack {
                Text("0.5×")
                Spacer()
                Text("3.0×")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(width: 260)
        .presentationCompactAdaptation(.popover)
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
                }
            }
            .controlSize(.small)

            HStack {
                Text("\(Int((displayedProgress * 100).rounded()))%")
                    .monospacedDigit()
                Spacer()
                if let chapter = engine.currentChapterTitle {
                    Text(chapter)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                }
                Text(DurationFormatter.timeLeft(engine.secondsRemaining))
                    .monospacedDigit()
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private var displayedProgress: Double {
        isScrubbing ? scrubValue : engine.progress
    }

    private var sliderBinding: Binding<Double> {
        Binding(get: { displayedProgress },
                set: { scrubValue = $0 })
    }
}

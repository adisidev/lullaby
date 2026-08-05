import SwiftUI

/// Rapid Serial Visual Presentation.
///
/// Driven by exactly the same `willSpeakRangeOfSpeechString` events as the
/// scrolling reader, so the word on screen is always the word in your ears.
struct RSVPView: View {
    let engine: SpeechEngine

    /// The measured width of the rendered word, so the ORP can be put on the
    /// marker at whatever size `minimumScaleFactor` settled on.
    @State private var wordWidth: Double = 0

    /// Optimal Recognition Point: the letter the eye should fixate on.
    static func orpIndex(forLength length: Int) -> Int {
        switch length {
        case ..<2: return 0
        case ..<6: return 1
        case ..<10: return 2
        default: return 3
        }
    }

    /// How far to slide the whole word so its ORP letter lands on the centre
    /// marker.
    ///
    /// The word is one `Text`, so it is centred as a unit and its ORP sits
    /// wherever the letters put it. Shifting by half the difference between
    /// what follows and what precedes moves that letter onto the middle: with
    /// `p` glyphs before and `s` after, the ORP's own centre is
    /// `(p − s)/2` glyphs left of the word's centre, so `(s − p)/2` glyphs of
    /// travel puts it back. Exact because the font is monospaced.
    static func orpOffset(prefixCount: Int, suffixCount: Int, glyphWidth: Double) -> Double {
        Double(suffixCount - prefixCount) / 2 * glyphWidth
    }

    private var word: String {
        let raw = engine.currentWordText
        return raw.isEmpty ? "—" : raw
    }

    private var parts: (prefix: String, orp: String, suffix: String) {
        let characters = Array(word)
        guard !characters.isEmpty else { return ("", "—", "") }
        let index = min(Self.orpIndex(forLength: characters.count), characters.count - 1)
        return (String(characters[0..<index]),
                String(characters[index]),
                String(characters[(index + 1)...]))
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)

            ghost(offset: -2)
            ghost(offset: -1)

            ZStack {
                marker
                mainWord
            }
            .padding(.vertical, 10)

            ghost(offset: 1)
            ghost(offset: 2)

            Spacer(minLength: 0)

            VStack(spacing: 4) {
                Text("word \(engine.currentWordIndex + 1) of \(max(engine.totalWords, 1))")
                    .monospacedDigit()
                if let chapter = engine.currentChapterTitle {
                    Text(chapter).lineLimit(1)
                }
            }
            .font(.caption)
            .foregroundStyle(.tertiary)
            .padding(.bottom, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.primary.opacity(0.03))
        .accessibilityElement()
        .accessibilityLabel("Rapid reading. Current word: \(word)")
        // Several words a second. Without `updatesFrequently` VoiceOver
        // interrupts itself to re-read the element on every one of them, which
        // is unusable — and the words are already being spoken aloud (v1.5 §G5).
        .accessibilityAddTraits(.updatesFrequently)
    }

    /// One `Text`, not three.
    ///
    /// Three side-by-side `Text`s each got their own `minimumScaleFactor`
    /// decision, so on a long word the prefix and the suffix ended up at
    /// different point sizes — visibly mismatched glyphs inside one word.
    /// Concatenated, the whole word is a single run and scales as a unit; the
    /// ORP is then slid onto the marker arithmetically.
    private var mainWord: some View {
        let split = parts
        let glyphs = max(1, split.prefix.count + 1 + split.suffix.count)
        let shift = Self.orpOffset(prefixCount: split.prefix.count,
                                   suffixCount: split.suffix.count,
                                   glyphWidth: wordWidth / Double(glyphs))

        return (Text(split.prefix)
                + Text(split.orp).foregroundStyle(Color.red)
                + Text(split.suffix))
            .font(.system(size: 46, weight: .medium, design: .monospaced))
            .lineLimit(1)
            .minimumScaleFactor(0.4)
            .onGeometryChange(for: Double.self) { proxy in
                proxy.size.width
            } action: { width in
                wordWidth = width
            }
            .offset(x: shift)
            .padding(.horizontal, 24)
    }

    /// Thin alignment marker through the ORP letter.
    private var marker: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(Color.secondary.opacity(0.35))
                .frame(width: 1, height: 14)
            Spacer(minLength: 34)
            Rectangle()
                .fill(Color.secondary.opacity(0.35))
                .frame(width: 1, height: 14)
        }
        .frame(maxWidth: .infinity)
    }

    private func ghost(offset: Int) -> some View {
        let index = engine.currentWordIndex + offset
        let text = (index >= 0 && index < engine.totalWords) ? engine.word(at: index) : " "
        let distance = Double(abs(offset))
        return Text(text.isEmpty ? " " : text)
            .font(.system(size: 17, design: .monospaced))
            .foregroundStyle(.secondary)
            .opacity(0.45 / distance)
            .lineLimit(1)
            .frame(height: 22)
    }
}

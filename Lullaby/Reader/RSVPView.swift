import SwiftUI

/// Rapid Serial Visual Presentation.
///
/// Driven by exactly the same `willSpeakRangeOfSpeechString` events as the
/// scrolling reader, so the word on screen is always the word in your ears.
struct RSVPView: View {
    let engine: SpeechEngine

    /// Optimal Recognition Point: the letter the eye should fixate on.
    static func orpIndex(forLength length: Int) -> Int {
        switch length {
        case ..<2: return 0
        case ..<6: return 1
        case ..<10: return 2
        default: return 3
        }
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
    }

    private var mainWord: some View {
        let split = parts
        return HStack(spacing: 0) {
            Text(split.prefix)
                .frame(maxWidth: .infinity, alignment: .trailing)
            Text(split.orp)
                .foregroundStyle(Color.red)
            Text(split.suffix)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 46, weight: .medium, design: .monospaced))
        .lineLimit(1)
        .minimumScaleFactor(0.4)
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

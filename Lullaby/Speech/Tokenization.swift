import Foundation
import NaturalLanguage

/// `NLTokenizer` wrappers that hand back UTF-16 `NSRange`s into the original
/// string, matching the app-wide coordinate system.
enum Tokenization {
    static func words(in text: String) -> [NSRange] {
        ranges(in: text, unit: .word)
    }

    static func sentences(in text: String) -> [NSRange] {
        let sentences = ranges(in: text, unit: .sentence)
        // NLTokenizer occasionally returns nothing for pathological input
        // (e.g. a wall of punctuation). Treat the whole string as one
        // sentence so playback never silently stalls.
        if sentences.isEmpty, !text.isEmpty {
            return [NSRange(location: 0, length: (text as NSString).length)]
        }
        return sentences
    }

    private static func ranges(in text: String, unit: NLTokenUnit) -> [NSRange] {
        guard !text.isEmpty else { return [] }
        let tokenizer = NLTokenizer(unit: unit)
        tokenizer.string = text
        var result: [NSRange] = []
        result.reserveCapacity(text.count / (unit == .word ? 5 : 80) + 8)
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            result.append(NSRange(range, in: text))
            return true
        }
        return result
    }

    /// Groups sentences into utterance-sized chunks (~2–4 sentences, capped
    /// by character count so a single enormous "sentence" doesn't stall
    /// re-seeking). Returns contiguous ranges covering the sentences.
    static func groupSentences(_ sentences: [NSRange],
                               maxSentences: Int = 3,
                               maxLength: Int = 420) -> [NSRange] {
        guard !sentences.isEmpty else { return [] }
        var chunks: [NSRange] = []
        var start = sentences[0].location
        var end = start
        var count = 0
        for sentence in sentences {
            if count == 0 { start = sentence.location }
            end = sentence.upperBoundExclusive
            count += 1
            if count >= maxSentences || (end - start) >= maxLength {
                chunks.append(NSRange(location: start, length: end - start))
                count = 0
            }
        }
        if count > 0 {
            chunks.append(NSRange(location: start, length: end - start))
        }
        return chunks
    }
}

/// Precomputed word ranges with binary-search lookup in both directions.
/// Used by the ETA, tap-to-jump, RSVP and the reader highlight.
struct WordIndex {
    let words: [NSRange]

    init(words: [NSRange] = []) {
        self.words = words
    }

    init(text: String) {
        self.words = Tokenization.words(in: text)
    }

    var count: Int { words.count }
    var isEmpty: Bool { words.isEmpty }

    func range(at index: Int) -> NSRange? {
        words.indices.contains(index) ? words[index] : nil
    }

    /// Index of the last word starting at or before `offset`.
    /// Clamps: offsets before the first word map to 0, offsets past the last
    /// word map to `count - 1`. Empty text maps to 0.
    func index(forOffset offset: Int) -> Int {
        guard !words.isEmpty else { return 0 }
        if offset <= words[0].location { return 0 }
        if offset >= words[words.count - 1].location { return words.count - 1 }
        var low = 0
        var high = words.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if words[mid].location <= offset { low = mid } else { high = mid - 1 }
        }
        return low
    }

    /// Snaps an arbitrary offset back to the start of the word containing it.
    func wordStart(atOrBefore offset: Int) -> Int {
        guard !words.isEmpty else { return max(0, offset) }
        return words[index(forOffset: offset)].location
    }

    /// Snaps an arbitrary offset forward to the nearest word start.
    func nearestWordStart(to offset: Int) -> Int {
        guard !words.isEmpty else { return max(0, offset) }
        let index = index(forOffset: offset)
        let candidate = words[index]
        guard index + 1 < words.count else { return candidate.location }
        let next = words[index + 1]
        return abs(offset - candidate.location) <= abs(next.location - offset) ? candidate.location : next.location
    }

    func text(_ source: NSString, at index: Int) -> String {
        guard let range = range(at: index),
              range.location >= 0,
              range.upperBoundExclusive <= source.length else { return "" }
        return source.substring(with: range)
    }
}

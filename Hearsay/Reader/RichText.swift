import Foundation

/// Turns a paragraph's plain text, its `StyleRun`s and the spoken-word
/// highlight into the smallest possible list of runs that differ from one
/// another — the thing `ParagraphText` builds its `AttributedString` from.
///
/// Pure and platform-free so the arithmetic can be tested without a view:
/// getting it wrong shows up as a highlight that drifts off the word, which
/// is the one thing in this app that must never happen.
enum RichText {
    struct Run: Equatable {
        var range: NSRange
        var style: TextStyle
        var isHighlighted: Bool
    }

    /// `styles` are paragraph-local, may overlap, and may be out of order or
    /// out of bounds — all three happen with real books. `highlight` is also
    /// paragraph-local, and nil when the word being spoken is elsewhere.
    static func runs(length: Int, styles: [StyleRun], highlight: NSRange?) -> [Run] {
        guard length > 0 else { return [] }

        func clamp(_ range: NSRange) -> NSRange? {
            let start = min(max(0, range.location), length)
            let end = min(max(start, range.location + max(0, range.length)), length)
            return end > start ? NSRange(location: start, length: end - start) : nil
        }

        let spans = styles.compactMap { run -> (NSRange, TextStyle)? in
            guard !run.style.isEmpty, let range = clamp(run.range) else { return nil }
            return (range, run.style)
        }
        let lit = highlight.flatMap(clamp)
        guard !spans.isEmpty || lit != nil else {
            return [Run(range: NSRange(location: 0, length: length), style: [], isHighlighted: false)]
        }

        // Every boundary any span introduces, so no run straddles a change.
        var cuts: Set<Int> = [0, length]
        for (range, _) in spans {
            cuts.insert(range.location)
            cuts.insert(range.location + range.length)
        }
        if let lit {
            cuts.insert(lit.location)
            cuts.insert(lit.location + lit.length)
        }

        var runs: [Run] = []
        let ordered = cuts.sorted()
        for (start, end) in zip(ordered, ordered.dropFirst()) {
            let range = NSRange(location: start, length: end - start)
            var style: TextStyle = []
            for (span, spanStyle) in spans where span.location <= start && span.location + span.length >= end {
                style.formUnion(spanStyle)
            }
            let isHighlighted = lit.map { $0.location <= start && $0.location + $0.length >= end } ?? false
            // Merge with the previous run when nothing actually changed.
            if var last = runs.last, last.style == style, last.isHighlighted == isHighlighted {
                last.range.length += range.length
                runs[runs.count - 1] = last
            } else {
                runs.append(Run(range: range, style: style, isHighlighted: isHighlighted))
            }
        }
        return runs
    }
}

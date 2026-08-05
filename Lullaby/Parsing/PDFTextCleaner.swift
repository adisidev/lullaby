import CoreGraphics
import Foundation

/// One line of a PDF page's raw text.
struct PDFRawLine: Hashable {
    /// Whitespace-trimmed UTF-16 range into the page's `PDFPage.string`.
    var range: NSRange
    /// The text at `range` (already trimmed).
    var text: String

    var isBlank: Bool { text.isEmpty }
}

/// Cleaned text together with the provenance of every character that survived
/// cleaning. `Segment.cleanStart` is relative to `text`; `Segment.rawStart` is
/// a UTF-16 offset into the page's `PDFPage.string`.
struct CleanedRun {
    var text: String
    var segments: [PDFPositionMap.Segment]

    var isEmpty: Bool { text.isEmpty }
    var utf16Length: Int { (text as NSString).length }

    static let empty = CleanedRun(text: "", segments: [])
}

/// The PDF cleaning pipeline, rewritten for v1.1 as a segment-emitting
/// char-run copier so that provenance is never lost: every cleaned character
/// either sits on a known raw character or is explicitly unmapped (a collapsed
/// whitespace run). No regex ever rewrites the text.
enum PDFTextCleaner {

    // MARK: - Character classification

    @inline(__always)
    static func isWhitespace(_ unit: unichar) -> Bool {
        switch unit {
        case 0x20, 0x09, 0x0A, 0x0D, 0x0B, 0x0C: return true
        default:
            guard unit > 0x7F, let scalar = UnicodeScalar(unit) else { return false }
            return CharacterSet.whitespacesAndNewlines.contains(scalar)
        }
    }

    @inline(__always)
    static func isLetter(_ unit: unichar) -> Bool {
        guard let scalar = UnicodeScalar(unit) else { return false }
        return CharacterSet.letters.contains(scalar)
    }

    /// Every character Unicode calls a line break, not just the two ASCII ones.
    /// A PDF that separates its lines with U+2028 (some InDesign exports do)
    /// would otherwise arrive as a single enormous line: the candidate zones
    /// degenerate to "the whole page" and de-hyphenation never fires. All four
    /// are single UTF-16 units, so the position map is unaffected.
    @inline(__always)
    static func isNewline(_ unit: unichar) -> Bool {
        switch unit {
        case 0x0A, 0x0D, 0x85, 0x2028, 0x2029: return true
        default: return false
        }
    }

    @inline(__always)
    private static func isSpaceOrTab(_ unit: unichar) -> Bool {
        unit == 0x20 || unit == 0x09
    }

    /// U+00AD SOFT HYPHEN. A hint to a typesetter about where a word *may* be
    /// broken; it is never meant to be seen and must never be spoken.
    static let softHyphen: unichar = 0x00AD

    /// True for the three characters that can break a word across a line:
    /// HYPHEN-MINUS, the typographic HYPHEN, and the soft hyphen.
    @inline(__always)
    static func isBreakingHyphen(_ unit: unichar) -> Bool {
        unit == 0x2D || unit == 0x2010 || unit == softHyphen
    }

    /// How many dots a character is worth when deciding whether a run of them
    /// is a *leader* — the row of dots joining a contents entry to its page
    /// number. Zero means "not a leader character".
    @inline(__always)
    static func leaderWeight(_ unit: unichar) -> Int {
        switch unit {
        case 0x2E, 0x00B7, 0x2022: return 1   // .  ·  •
        case 0x2025: return 2                 // ‥
        case 0x2026: return 3                 // …
        default: return 0
        }
    }

    /// Minimum dot weight before a *contiguous* run counts as a leader rather
    /// than as punctuation. Three keeps a normal ellipsis ("...") intact.
    static let minimumLeaderWeight = 4
    /// The same for a run with spaces in it. Chicago sets an elided sentence as
    /// ". . . ." — four dots — so five is the first weight a spaced run can
    /// carry without being someone's quotation.
    static let minimumSpacedLeaderWeight = 5
    /// Weight past which a contiguous run is a leader whatever follows it.
    /// Nobody writes six dots in prose; a contents entry writes sixty.
    static let contextFreeLeaderWeight = 6
    /// The widest gap allowed between two dots of one spaced leader.
    static let maximumLeaderGap = 2

    /// What may follow a short leader run and still leave it a leader: its
    /// page number, in arabic or in either case of roman, and nothing else.
    private static let leaderTargetPattern =
        try? NSRegularExpression(pattern: "^[ \\t]*([0-9][0-9,]*|[ivxlcdm]{1,7}|[IVXLCDM]{1,7})[ \\t]*$")

    /// End index of the leader run starting at `index` — the offset just past
    /// its last dot, never past the whitespace of a gap — or nil when what
    /// starts there is ordinary punctuation.
    ///
    /// Three ways a run of dots can be a leader, and the rule has to get all
    /// three right at once because the corpus contains all three:
    ///
    /// 1. **Spaced.** `Total. . . . . 37,606` — the Statistical Abstract sets
    ///    its 719,228 leaders as single dots a space apart. A run may therefore
    ///    step over gaps of one or two spaces, and five weight is the bar,
    ///    which leaves Chicago's four-dot `. . . .` alone.
    /// 2. **Long.** Six or more contiguous dots is typography by length.
    /// 3. **Short but pointed at a page number.** `Introduction .... 9` is a
    ///    contents entry; `He was gone.... The rest is silence.` is a sentence
    ///    that has to keep its full stop, and the only thing telling them apart
    ///    is what comes after the dots.
    static func leaderRunEnd(from index: Int, limit: Int, in raw: NSString) -> Int? {
        var weight = 0
        var hasGaps = false
        var end = index                    // just past the last weighted character
        var j = index

        while j < limit {
            let unit = raw.character(at: j)
            let dots = leaderWeight(unit)
            if dots > 0 {
                weight += dots
                j += 1
                end = j
                continue
            }
            guard isSpaceOrTab(unit) else { break }
            var gap = j
            while gap < limit, gap - j < maximumLeaderGap, isSpaceOrTab(raw.character(at: gap)) { gap += 1 }
            // The gap only counts when another dot closes it: trailing spaces
            // belong to whatever comes next, never to the run.
            guard gap < limit, leaderWeight(raw.character(at: gap)) > 0 else { break }
            hasGaps = true
            j = gap
        }

        guard weight >= (hasGaps ? minimumSpacedLeaderWeight : minimumLeaderWeight) else { return nil }
        if hasGaps || weight >= contextFreeLeaderWeight { return end }
        return isLeaderTarget(after: end, limit: limit, in: raw) ? end : nil
    }

    /// True when the rest of the line after `index` is nothing but a page
    /// number — which is what makes the dots before it a leader rather than an
    /// author's ellipsis.
    static func isLeaderTarget(after index: Int, limit: Int, in raw: NSString) -> Bool {
        var end = index
        while end < limit, !isNewline(raw.character(at: end)) { end += 1 }
        guard end > index, let pattern = leaderTargetPattern else { return false }
        let tail = raw.substring(with: NSRange(location: index, length: end - index))
        return pattern.firstMatch(in: tail,
                                  range: NSRange(location: 0, length: (tail as NSString).length)) != nil
    }

    // MARK: - Lines

    /// Splits a page's raw text into lines, keeping each line's trimmed UTF-16
    /// range so everything downstream can point back at the page.
    static func lines(in raw: NSString) -> [PDFRawLine] {
        var result: [PDFRawLine] = []
        let length = raw.length
        var lineStart = 0
        var i = 0

        func appendLine(from start: Int, to end: Int) {
            let trimmed = trimmedRange(NSRange(location: start, length: end - start), in: raw)
            result.append(PDFRawLine(range: trimmed, text: raw.substring(with: trimmed)))
        }

        while i < length {
            let unit = raw.character(at: i)
            if isNewline(unit) {
                appendLine(from: lineStart, to: i)
                if unit == 0x0D, i + 1 < length, raw.character(at: i + 1) == 0x0A { i += 1 }
                i += 1
                lineStart = i
            } else {
                i += 1
            }
        }
        if lineStart < length {
            appendLine(from: lineStart, to: length)
        }
        return result
    }

    static func trimmedRange(_ range: NSRange, in raw: NSString) -> NSRange {
        var start = max(0, range.location)
        var end = min(raw.length, range.upperBoundExclusive)
        while start < end, isWhitespace(raw.character(at: start)) { start += 1 }
        while end > start, isWhitespace(raw.character(at: end - 1)) { end -= 1 }
        return NSRange(location: start, length: end - start)
    }

    // MARK: - Header / footer / page-number stripping

    /// The candidate header/footer zone: the first two and last two non-blank
    /// lines of a page.
    static func candidateIndices(in lines: [PDFRawLine]) -> Set<Int> {
        let nonBlank = lines.indices.filter { !lines[$0].isBlank }
        var indices = Set<Int>()
        indices.formUnion(nonBlank.prefix(2))
        indices.formUnion(nonBlank.suffix(2))
        return indices
    }

    /// Normalised form used to spot a *recurring* header or footer: lowercased
    /// with digits and whitespace removed, so "Chapter 3 · 47" and
    /// "Chapter 3 · 48" collapse onto the same key.
    static func furnitureKey(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.lowercased().unicodeScalars {
            if CharacterSet.decimalDigits.contains(scalar) { continue }
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { continue }
            out.append(scalar)
        }
        return String(out)
    }

    private static let pageNumberPatterns: [NSRegularExpression] = {
        var patterns = ["^\\d{1,4}$",
                        "^(page\\s+)?\\d+(\\s+of\\s+\\d+)?$"]
            .compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
        // Lower-case roman folios ("xiv") are the common real case, and
        // title-case forms ("Civil", "Mix", "Did") are words, so the match is
        // deliberately case-consistent rather than case-insensitive.
        //
        // The all-caps form is deliberately *not* here. It is ambiguous in a
        // way the lower-case one is not: a book that numbers its poems, its
        // sections or its acts numbers them "XIV", and Crane's *Black Riders*
        // loses fifteen poem headings to a per-line rule. Whether a document's
        // all-caps romans are pagination is a question about the whole
        // document, and `isRomanPagination` asks it there.
        patterns += ["^[ivxlcdm]{1,7}$"]
            .compactMap { try? NSRegularExpression(pattern: $0) }
        return patterns
    }()

    /// Characters commonly used to decorate a page number: `- 12 -`, `— 12 —`,
    /// `[12]`, `· 12 ·`.
    static let decorationCharacters = CharacterSet(charactersIn: "-–—―‒_[](){}<>|/\\*·•.,:;~ \t\u{00A0}")

    /// The forms of a line a page-number rule may match against: the trimmed
    /// text, and — when it is decorated — the same again with the decoration
    /// taken off, so `— XIV —` is judged as `XIV`. Empty for a line too long
    /// to be a page number at all.
    static func pageNumberCandidates(_ text: String) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 24 else { return [] }
        let undecorated = trimmed.trimmingCharacters(in: decorationCharacters)
        if !undecorated.isEmpty, undecorated != trimmed { return [trimmed, undecorated] }
        return [trimmed]
    }

    /// True for lines that are nothing but a page number, in any of the common
    /// decorations. Only ever consulted for lines in the candidate zone, so a
    /// body line that merely contains a number is never at risk.
    static func isPageNumberLine(_ text: String) -> Bool {
        pageNumberCandidates(text).contains(where: matchesPageNumber)
    }

    private static func matchesPageNumber(_ candidate: String) -> Bool {
        let range = NSRange(location: 0, length: (candidate as NSString).length)
        return pageNumberPatterns.contains { $0.firstMatch(in: candidate, range: range) != nil }
    }

    // MARK: - All-caps roman numerals

    /// The value of a line that is nothing but an all-caps roman numeral
    /// (decoration allowed), or nil when it is anything else.
    static func uppercaseRomanValue(ofLine text: String) -> Int? {
        for candidate in pageNumberCandidates(text) {
            guard candidate.allSatisfy({ "IVXLCDM".contains($0) }) else { continue }
            if let value = romanValue(candidate) { return value }
        }
        return nil
    }

    /// Parses a roman numeral. Additive and subtractive notation both, and
    /// `IIII` on purpose: old books and clock faces write it, and rejecting it
    /// would only make the parser wrong about a real page number.
    static func romanValue(_ text: String) -> Int? {
        guard !text.isEmpty, text.count <= 15 else { return nil }
        var total = 0
        var largest = 0
        for character in text.uppercased().reversed() {
            let value: Int
            switch character {
            case "I": value = 1
            case "V": value = 5
            case "X": value = 10
            case "L": value = 50
            case "C": value = 100
            case "D": value = 500
            case "M": value = 1000
            default: return nil
            }
            if value < largest {
                total -= value
            } else {
                total += value
                largest = value
            }
        }
        return total > 0 ? total : nil
    }

    /// How many pages must carry an all-caps roman candidate before the
    /// question "is this pagination?" can be asked at all.
    static let romanPaginationMinimumSamples = 3
    /// What share of adjacent pairs must step by exactly as many as their
    /// pages do.
    static let romanPaginationAgreement = 0.8

    /// True when a document's all-caps roman candidates behave like
    /// *pagination* rather than like content.
    ///
    /// The evidence is the sequence, which is the only thing that can tell
    /// them apart: a folio advances by one every time the page does, whereas
    /// Crane's poem numbers advance whenever a poem ends, which is not the
    /// same thing and mostly not on the same page. Fewer than three samples is
    /// no sequence at all and the numerals stay.
    static func isRomanPagination(_ samples: [(page: Int, value: Int)]) -> Bool {
        var byPage: [Int: Int] = [:]
        for sample in samples where byPage[sample.page] == nil { byPage[sample.page] = sample.value }
        guard byPage.count >= romanPaginationMinimumSamples else { return false }

        let ordered = byPage.sorted { $0.key < $1.key }
        var agreeing = 0
        for i in 1..<ordered.count
        where ordered[i].value - ordered[i - 1].value == ordered[i].key - ordered[i - 1].key {
            agreeing += 1
        }
        return Double(agreeing) >= Double(ordered.count - 1) * romanPaginationAgreement
    }

    /// Decides, for every page, which line indices are furniture and must
    /// never reach `fullText`. A normalised candidate seen on at least
    /// `max(3, 30% of pages)` pages is a running header/footer.
    static func droppedIndices(pages: [[PDFRawLine]]) -> [Set<Int>] {
        droppedIndices(pages: pages, layouts: [PDFPageLayout?](repeating: nil, count: pages.count))
    }

    /// The geometry-aware classifier (v1.3 §1).
    ///
    /// String order alone cannot find the furniture in a real book: Plato's
    /// Stephanus letters arrive as runs of standalone lines *anywhere* in
    /// `page.string` — before the running head, after the last body line, in
    /// the middle — which pushes the head out of any first/last-N candidate
    /// zone. Page geometry has no such problem: a margin letter is in the
    /// margin, a running head is above the body, wherever the extractor
    /// happened to emit them.
    ///
    /// Three rules use the geometry, and each keeps the text when unsure:
    ///
    /// 1. **Marginalia** — a short line lying (all but) outside the body's
    ///    horizontal span. Never a shape rule: a lone `d` in the body column
    ///    is a list label and survives, a lone `d` in the margin is Stephanus.
    /// 2. **Head / footer band** — lines in the top or bottom band of the
    ///    printed area become the candidate zone for the *existing* recurrence
    ///    and page-number rules, in addition to (not instead of) the
    ///    first/last-2 zone, so nothing that was stripped before stops being.
    /// 3. **Footnotes** — a run of smaller-set lines closing the page whose
    ///    first line opens with a footnote marker.
    ///
    /// A page whose geometry is missing or untrustworthy silently falls back
    /// to rule 2's string-order half, which is exactly v1.2's behaviour.
    static func droppedIndices(pages: [[PDFRawLine]], layouts: [PDFPageLayout?]) -> [Set<Int>] {
        let usable = pages.indices.map { index -> Bool in
            guard index < layouts.count, let layout = layouts[index] else { return false }
            return layout.isUsable(for: pages[index])
        }
        let model = PDFLayoutModel.build(pages: pages, layouts: layouts, usable: usable)

        // Pass 1: marginalia, plus the two candidate zones — the string-order
        // one v1.2 used, and the geometric one above/below the body.
        var marginalia = [Set<Int>](repeating: [], count: pages.count)
        var stringZones: [Set<Int>] = []
        var geometricZones = [Set<Int>](repeating: [], count: pages.count)
        stringZones.reserveCapacity(pages.count)

        for pageIndex in pages.indices {
            stringZones.append(candidateIndices(in: pages[pageIndex]))
            guard usable[pageIndex], let layout = layouts[pageIndex] else { continue }
            // A minority-orientation page gets no span, and so no marginalia
            // rule — but it keeps every other geometric rule, now that its
            // rects have been turned the way the reader sees them.
            var margins = Set<Int>()
            if let span = model?.span(forPage: pageIndex, layout: layout) {
                for index in pages[pageIndex].indices where !pages[pageIndex][index].isBlank {
                    guard let rect = layout.rect(at: index) else { continue }
                    if isMarginalia(rect: rect, text: pages[pageIndex][index].text, span: span) {
                        margins.insert(index)
                    }
                }
            }
            marginalia[pageIndex] = margins
            geometricZones[pageIndex] = PDFLayoutModel
                .verticalZone(lines: pages[pageIndex], layout: layout)
                .subtracting(margins)
            stringZones[pageIndex].subtract(margins)
        }

        // Pass 2: which normalised candidates recur often enough to be a
        // running header or footer rather than a sentence.
        //
        // Two thresholds, because the two zones are not equally trustworthy.
        // "First two non-blank lines" catches plenty of ordinary prose, so it
        // keeps v1.2's demanding 30%-of-pages bar. A line the *geometry* puts
        // alone above the body, across a white gap, is furniture on much
        // weaker evidence — and it has to be, or an anthology is unservable:
        // "Sophist" heads sixty pages of a 1,840-page Plato, which is 3%.
        var stringPages: [String: Set<Int>] = [:]
        var geometricPages: [String: Set<Int>] = [:]
        // …and which of them also turn up *in the body*, which no running head
        // ever does. This is the veto that keeps a verse play readable: a
        // speaker's name opens a page above the same white gap a running head
        // would, on far more than four pages, and is then also set alone in
        // the middle of thirty others. "Sophist" heading sixty pages of Plato
        // is never a standalone body line anywhere.
        var bodyPages: [String: Set<Int>] = [:]
        var romanSamples: [(page: Int, value: Int)] = []
        for (pageIndex, lines) in pages.enumerated() {
            let zones = stringZones[pageIndex].union(geometricZones[pageIndex])
            for lineIndex in stringZones[pageIndex] {
                let key = furnitureKey(lines[lineIndex].text)
                guard !key.isEmpty else { continue }
                stringPages[key, default: []].insert(pageIndex)
            }
            for lineIndex in geometricZones[pageIndex] {
                let key = furnitureKey(lines[lineIndex].text)
                guard !key.isEmpty else { continue }
                geometricPages[key, default: []].insert(pageIndex)
            }
            for lineIndex in lines.indices
            where !lines[lineIndex].isBlank && !zones.contains(lineIndex)
                && !marginalia[pageIndex].contains(lineIndex) {
                let key = furnitureKey(lines[lineIndex].text)
                guard !key.isEmpty else { continue }
                bodyPages[key, default: []].insert(pageIndex)
            }
            for lineIndex in zones {
                if let value = uppercaseRomanValue(ofLine: lines[lineIndex].text) {
                    romanSamples.append((pageIndex, value))
                }
            }
        }
        let stringThreshold = max(3, Int((0.3 * Double(pages.count)).rounded(.up)))
        var recurring = Set(stringPages.filter { $0.value.count >= stringThreshold }.keys)
        // The veto applies to the geometric set only. The string-order 30% rule
        // demands far stronger evidence, and existing corpus rows depend on it.
        recurring.formUnion(geometricPages
            .filter { $0.value.count >= geometricRecurrence }
            .filter { (bodyPages[$0.key]?.count ?? 0) < geometricBodyVeto }
            .keys)
        let romanIsPagination = isRomanPagination(romanSamples)

        // Pass 3: apply, then look for a footnote block in what is left.
        return pages.indices.map { pageIndex in
            var dropped = marginalia[pageIndex]
            for lineIndex in stringZones[pageIndex].union(geometricZones[pageIndex]) {
                let text = pages[pageIndex][lineIndex].text
                if isPageNumberLine(text) {
                    dropped.insert(lineIndex)
                    continue
                }
                if romanIsPagination, uppercaseRomanValue(ofLine: text) != nil {
                    dropped.insert(lineIndex)
                    continue
                }
                let key = furnitureKey(text)
                if !key.isEmpty, recurring.contains(key) { dropped.insert(lineIndex) }
            }
            if usable[pageIndex], let layout = layouts[pageIndex] {
                dropped.formUnion(footnoteIndices(in: pages[pageIndex], layout: layout, dropped: dropped))
            }
            return dropped
        }
    }

    /// How many pages a running head must appear on, when geometry is the one
    /// saying it is a running head.
    static let geometricRecurrence = 4
    /// …and how many pages it may appear on *outside* both candidate zones
    /// before geometry is overruled. Three is enough: a running head's whole
    /// nature is that it lives at the edge of the page and nowhere else.
    static let geometricBodyVeto = 3

    // MARK: - Marginalia

    /// A line is marginalia when it sits (almost) wholly outside the body's
    /// horizontal span *and* is small enough to be a margin note rather than a
    /// stray body line.
    ///
    /// "Outside the span", not "outside a column": a display equation centred
    /// over the gutter of a two-column paper is outside both columns and is
    /// emphatically not marginalia.
    static let marginaliaMaximumInsideFraction: CGFloat = 0.25
    static let marginaliaMaximumCharacters = 8
    static let marginaliaMaximumWidthFraction: CGFloat = 0.2

    static func isMarginalia(rect: CGRect, text: String, span: ClosedRange<CGFloat>) -> Bool {
        guard rect.width > 0, !text.isEmpty else { return false }
        let inside = max(0, min(rect.maxX, span.upperBound) - max(rect.minX, span.lowerBound))
        guard inside / rect.width < marginaliaMaximumInsideFraction else { return false }
        let spanWidth = span.upperBound - span.lowerBound
        return text.count <= marginaliaMaximumCharacters
            || rect.width <= spanWidth * marginaliaMaximumWidthFraction
    }

    // MARK: - Footnotes

    /// A footnote block is set smaller than the body by at least this much.
    ///
    /// The spec says 0.85; measurement says 0.90. Plato's notes are set two
    /// points down from a ten-point body — 0.84 on a good line, 0.86 on one
    /// whose superscript reference pushes the line box up — so a hard 0.85
    /// cuts a note block in half, which is worse than either keeping or
    /// dropping it whole. 0.90 still leaves ten points of clearance over the
    /// ±5% that ascenders and descenders move a line box within one page.
    static let footnoteHeightRatio: CGFloat = 0.90
    /// It may not swallow the page: past this share of the page's lines the
    /// "smaller than the body" reading is simply wrong.
    static let footnoteMaximumShare = 0.7

    private static let footnoteLeadPatterns: [NSRegularExpression] = {
        ["^\\d{1,4}[.)]?\\s+\\S",       // "18. Accepting…", "1227 73 U.S. …"
         "^[*†‡§¶]{1,3}\\s*\\S"]        // "* But see…"
            .compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    /// True for the opening line of a footnote block.
    static func isFootnoteLead(_ text: String) -> Bool {
        let range = NSRange(location: 0, length: (text as NSString).length)
        return footnoteLeadPatterns.contains { $0.firstMatch(in: text, range: range) != nil }
    }

    /// The trailing run of smaller-set lines that closes `lines`, when it opens
    /// with a footnote marker. Deliberately all-or-nothing: half a footnote in
    /// `fullText` reads worse than the whole of one.
    static func footnoteIndices(in lines: [PDFRawLine],
                                layout: PDFPageLayout,
                                dropped: Set<Int>) -> Set<Int> {
        let live = lines.indices.filter { !lines[$0].isBlank && !dropped.contains($0) }
        guard live.count >= 3 else { return [] }
        let heights = live.compactMap { layout.rect(at: $0)?.height }
        guard heights.count == live.count else { return [] }

        // The 75th percentile, not the median: on a footnote-heavy page the
        // notes outnumber the body and would otherwise *become* the yardstick.
        let bodyHeight = PDFLayoutModel.percentile(heights, 0.75)
        guard bodyHeight > 0 else { return [] }
        let limit = bodyHeight * footnoteHeightRatio

        var run: [Int] = []
        for (offset, index) in live.enumerated().reversed() {
            guard heights[offset] < limit else { break }
            run.append(index)
        }
        guard !run.isEmpty, run.count <= Int(Double(live.count) * footnoteMaximumShare) else { return [] }
        guard let first = run.last, isFootnoteLead(lines[first].text) else { return [] }
        return Set(run)
    }

    // MARK: - Blocks

    /// Maximal runs of consecutive lines that survive stripping and aren't
    /// blank. Because the run is consecutive, it is one contiguous raw range,
    /// which is what makes the char-run copier below possible.
    static func blockRanges(lines: [PDFRawLine], dropped: Set<Int>) -> [NSRange] {
        var result: [NSRange] = []
        var start: Int?
        var end = 0
        for (index, line) in lines.enumerated() {
            if line.isBlank || dropped.contains(index) {
                if let open = start, end > open {
                    result.append(NSRange(location: open, length: end - open))
                }
                start = nil
                continue
            }
            if start == nil { start = line.range.location }
            end = line.range.upperBoundExclusive
        }
        if let open = start, end > open {
            result.append(NSRange(location: open, length: end - open))
        }
        return result
    }

    // MARK: - The char-run copier

    /// Copies `range` out of `raw`, collapsing whitespace runs and re-joining
    /// line-break hyphens, emitting a segment for every maximal run of
    /// characters that kept a 1:1 positional correspondence with the raw text.
    static func clean(range: NSRange, in raw: NSString) -> CleanedRun {
        let end = min(raw.length, range.upperBoundExclusive)
        guard range.location < end else { return .empty }

        var units: [unichar] = []
        units.reserveCapacity(range.length)
        var segments: [PDFPositionMap.Segment] = []
        var segmentCleanStart = 0
        var segmentRawStart = 0
        var segmentLength = 0

        func endSegment() {
            if segmentLength > 0 {
                segments.append(PDFPositionMap.Segment(cleanStart: segmentCleanStart,
                                                       rawStart: segmentRawStart,
                                                       length: segmentLength))
            }
            segmentLength = 0
        }

        func emit(_ unit: unichar, rawIndex: Int) {
            if segmentLength == 0 {
                segmentCleanStart = units.count
                segmentRawStart = rawIndex
            }
            units.append(unit)
            segmentLength += 1
        }

        /// Removes a space that has turned out to be trailing, shrinking
        /// whichever segment owns it (the open one, or the last closed one)
        /// so no segment can ever point past the end of `units`.
        func dropTrailingSpace() {
            guard units.last == 0x20 else { return }
            units.removeLast()
            if segmentLength > 0 {
                segmentLength -= 1
                return
            }
            guard var last = segments.last, last.cleanEnd == units.count + 1 else { return }
            last.length -= 1
            if last.length == 0 {
                segments.removeLast()
            } else {
                segments[segments.count - 1] = last
            }
        }

        var i = range.location
        while i < end {
            let unit = raw.character(at: i)

            if isWhitespace(unit) {
                var j = i
                while j < end, isWhitespace(raw.character(at: j)) { j += 1 }
                if units.isEmpty { i = j; continue }        // leading whitespace
                if j >= end { break }                       // trailing whitespace
                if j - i == 1 {
                    // A single whitespace character becomes a single space and
                    // keeps its 1:1 position, so the segment continues.
                    emit(0x20, rawIndex: i)
                } else {
                    endSegment()
                    units.append(0x20)                      // unmapped filler
                }
                i = j
                continue
            }

            if let leaderEnd = leaderRunEnd(from: i, limit: end, in: raw) {
                // A dot leader ("Introduction .......... ix") is typography,
                // not text: it is never spoken, and left in place it inflates
                // the character count the progress bar and the ETA divide by.
                // Treated exactly like a collapsed whitespace run — the run
                // ends here, and one unmapped space separates the entry from
                // its page number.
                var j = leaderEnd
                while j < end, isWhitespace(raw.character(at: j)) { j += 1 }
                if j >= end {
                    // A leader that ends the block takes the space that led
                    // into it with it, so nothing trails.
                    dropTrailingSpace()
                    endSegment()
                    break
                }
                endSegment()
                if !units.isEmpty, units.last != 0x20 {
                    units.append(0x20)                      // unmapped filler
                }
                i = j
                continue
            }

            if isBreakingHyphen(unit) {
                if let last = units.last, isLetter(last),
                   let resume = dehyphenationResume(from: i, limit: end, in: raw) {
                    // `exam-\nple` -> `example`: the hyphen and the line break
                    // are dropped, so the run ends here and a new one starts at
                    // `ple`.
                    endSegment()
                    i = resume
                    continue
                }
                if unit == softHyphen {
                    // Anywhere else it is an invisible typesetting hint. It is
                    // dropped rather than emitted, which ends the run.
                    endSegment()
                    i += 1
                    continue
                }
            }

            emit(unit, rawIndex: i)
            i += 1
        }
        endSegment()

        return CleanedRun(text: String(utf16CodeUnits: units, count: units.count), segments: segments)
    }

    /// If the hyphen at `index` is a line-break hyphen, the index of the letter
    /// that resumes the word. Ranges like `1990-\n1995` return nil (the caller
    /// also requires a letter before the hyphen). `unit == 0x0D` is the only
    /// pairing case: of the five line breaks only CR can be half of one.
    static func dehyphenationResume(from index: Int, limit: Int, in raw: NSString) -> Int? {
        var j = index + 1
        while j < limit, isSpaceOrTab(raw.character(at: j)) { j += 1 }
        guard j < limit else { return nil }
        let unit = raw.character(at: j)
        guard isNewline(unit) else { return nil }
        if unit == 0x0D, j + 1 < limit, raw.character(at: j + 1) == 0x0A { j += 1 }
        j += 1
        while j < limit, isSpaceOrTab(raw.character(at: j)) { j += 1 }
        guard j < limit, isLetter(raw.character(at: j)) else { return nil }
        return j
    }

    // MARK: - Slicing

    /// A sub-range of a cleaned run, with its segments clipped and rebased.
    /// Whitespace at the edges of `range` is trimmed away.
    static func subrun(_ run: CleanedRun, range: NSRange) -> CleanedRun {
        let ns = run.text as NSString
        var lower = max(0, range.location)
        var upper = min(ns.length, range.upperBoundExclusive)
        while lower < upper, isWhitespace(ns.character(at: lower)) { lower += 1 }
        while upper > lower, isWhitespace(ns.character(at: upper - 1)) { upper -= 1 }
        guard upper > lower else { return .empty }

        var segments: [PDFPositionMap.Segment] = []
        for segment in run.segments {
            if segment.cleanEnd <= lower { continue }
            if segment.cleanStart >= upper { break }
            let start = max(lower, segment.cleanStart)
            let stop = min(upper, segment.cleanEnd)
            guard stop > start else { continue }
            segments.append(PDFPositionMap.Segment(cleanStart: start - lower,
                                                   rawStart: segment.rawStart + (start - segment.cleanStart),
                                                   length: stop - start))
        }
        return CleanedRun(text: ns.substring(with: NSRange(location: lower, length: upper - lower)),
                          segments: segments)
    }

    /// Convenience used by the tests: the fully cleaned paragraphs of a single
    /// page of raw text, with the page's own header/footer zone left intact
    /// (recurring-furniture detection needs the whole document).
    static func cleanedBlocks(inPageText raw: String) -> [CleanedRun] {
        let ns = raw as NSString
        let pageLines = lines(in: ns)
        return blockRanges(lines: pageLines, dropped: []).map { clean(range: $0, in: ns) }
    }
}

import CoreGraphics
import Foundation
import PDFKit

/// Page-space geometry for one PDF page's raw lines.
///
/// `lineRects[i]` is the rect of `lines[i]` in **display space** — the space a
/// viewer shows the page in, origin bottom-left, y growing upwards, with the
/// page's `/Rotate` already applied — or `nil` when the line could not be
/// placed: blank lines always, plus anything PDFKit declines to locate.
///
/// Display space rather than raw page space because every rule downstream is
/// about reading orientation: "above the body", "outside the body's horizontal
/// span", "the bottom of the page". `PDFSelection.bounds(for:)` and
/// `PDFPage.bounds(for: .cropBox)` both answer in *unrotated* page space, so on
/// a `/Rotate 270` page the two disagree with the reader by 90° — which is how
/// 30 pages of USGS landscape tables came to be classified as marginalia. The
/// mapping happens once, in `extract`, so nothing below this line has to think
/// about rotation again.
///
/// The rects come from `PDFPage.selection(for:)` + `PDFSelection.bounds(for:)`,
/// which is the *only* PDFKit primitive that agrees with `PDFPage.string`'s
/// UTF-16 indices. `PDFPage.characterBounds(at:)` looks like the obvious
/// choice and is not: its index space silently drifts away from `page.string`
/// (newlines and ligatures do not line up), so on a 50-line page the last
/// lines' rects belong to entirely different glyphs. That drift is invisible
/// on the short single-page fixtures a test suite writes for itself, and
/// catastrophic on a real book — it was worth the detour to find out.
struct PDFPageLayout {
    /// The page's crop box, in the same (display) space as `lineRects`.
    var cropBox: CGRect
    /// One entry per line of the page, aligned with `PDFTextCleaner.lines(in:)`.
    var lineRects: [CGRect?]

    /// Whether the page reads wider than it is tall. Fitting one body span
    /// across both orientations is meaningless, so the layout model fits only
    /// the majority orientation and declines to judge the rest.
    var isLandscape: Bool { cropBox.width > cropBox.height }

    /// Geometry is only trusted for a page when it placed nearly every line;
    /// below this, the page falls back to the string-order classifier.
    static let minimumPlacedFraction = 0.8

    init(cropBox: CGRect, lineRects: [CGRect?]) {
        self.cropBox = cropBox
        self.lineRects = lineRects
    }

    /// The rect of line `index`, or nil when it has none worth trusting.
    func rect(at index: Int) -> CGRect? {
        guard index >= 0, index < lineRects.count, let rect = lineRects[index],
              rect.width > 0, rect.height > 0, rect.minX.isFinite, rect.minY.isFinite else { return nil }
        return rect
    }

    /// True when at least `minimumPlacedFraction` of the page's non-blank lines
    /// were placed.
    func isUsable(for lines: [PDFRawLine]) -> Bool {
        var total = 0
        var placed = 0
        for (index, line) in lines.enumerated() where !line.isBlank {
            total += 1
            if rect(at: index) != nil { placed += 1 }
        }
        guard total > 0 else { return false }
        return Double(placed) / Double(total) >= Self.minimumPlacedFraction
    }
}

// MARK: - Rotation

extension PDFPageLayout {

    /// The crop box as the reader sees it: unchanged when the page is upright,
    /// and turned (so a 639×392 page carrying `/Rotate 270` is a 392×639 one)
    /// otherwise. A rotated box is rebased to the origin, because the only
    /// thing anything downstream asks of it is its shape and its extent.
    static func displayBox(_ cropBox: CGRect, rotation: Int) -> CGRect {
        switch OCRExtractor.normalizedRotation(rotation) {
        case 90, 270: return CGRect(x: 0, y: 0, width: cropBox.height, height: cropBox.width)
        case 180: return CGRect(origin: .zero, size: cropBox.size)
        default: return cropBox
        }
    }

    /// A rect in unrotated PDF page space, mapped into the space `displayBox`
    /// describes.
    ///
    /// `/Rotate` turns the page **clockwise** for display, and both spaces have
    /// their origin at the bottom left with y growing upwards, so with
    /// `u = rect.minX - cropBox.minX`, `v = rect.minY - cropBox.minY`,
    /// `w = cropBox.width`, `h = cropBox.height`, a point maps as
    ///
    ///      90°:  (u, v) → (v,     w - u)
    ///     180°:  (u, v) → (w - u, h - v)
    ///     270°:  (u, v) → (h - v, u)
    ///
    /// and a rect takes the corner that ends up lowest-left. 90° and 270° swap
    /// width and height. Derived by hand rather than taken from
    /// `PDFPage.transform(for:)` so it can be tested without a `PDFPage`; it is
    /// the exact inverse of `OCRExtractor.pageRect(normalized:crop:rotation:)`,
    /// which travels the same road the other way.
    static func displayRect(_ rect: CGRect, cropBox: CGRect, rotation: Int) -> CGRect {
        let u = rect.minX - cropBox.minX
        let v = rect.minY - cropBox.minY
        let w = cropBox.width
        let h = cropBox.height
        switch OCRExtractor.normalizedRotation(rotation) {
        case 90:
            return CGRect(x: v, y: w - u - rect.width, width: rect.height, height: rect.width)
        case 180:
            return CGRect(x: w - u - rect.width, y: h - v - rect.height,
                          width: rect.width, height: rect.height)
        case 270:
            return CGRect(x: h - v - rect.height, y: u, width: rect.height, height: rect.width)
        default:
            return rect
        }
    }
}

// MARK: - Extraction

extension PDFPageLayout {

    /// Measures every line of every page. One `selection(for:)` per non-blank
    /// line; blank lines cost nothing.
    static func extract(document: PDFDocument, lines: [[PDFRawLine]]) -> [PDFPageLayout?] {
        (0..<lines.count).map { pageIndex in
            guard let page = document.page(at: pageIndex) else { return nil }
            return extract(page: page, lines: lines[pageIndex])
        }
    }

    static func extract(page: PDFPage, lines: [PDFRawLine]) -> PDFPageLayout {
        let cropBox = page.bounds(for: .cropBox)
        let rotation = OCRExtractor.normalizedRotation(page.rotation)
        let rects: [CGRect?] = lines.map { line in
            guard !line.isBlank, line.range.length > 0,
                  let selection = page.selection(for: line.range) else { return nil }
            let bounds = selection.bounds(for: page)
            guard bounds.width > 0, bounds.height > 0, bounds.isValid else { return nil }
            return rotation == 0 ? bounds : displayRect(bounds, cropBox: cropBox, rotation: rotation)
        }
        return PDFPageLayout(cropBox: displayBox(cropBox, rotation: rotation), lineRects: rects)
    }

    /// The same thing for an OCR'd page, where the "lines" are the recognised
    /// lines of the synthetic page text and the rects are the union of their
    /// words' Vision boxes. `PDFPage.selection(for:)` cannot help here — there
    /// is no text layer to select — but the classifier does not care where the
    /// rects came from.
    ///
    /// `PDFOCRGeometry` stores its word rects in unrotated page space (that is
    /// what `PDFAnnotation` wants), so they take the same trip into display
    /// space as a text layer's do.
    static func extract(ocr page: PDFOCRGeometry.Page,
                        cropBox: CGRect,
                        rotation: Int = 0,
                        lines: [PDFRawLine]) -> PDFPageLayout {
        let turn = OCRExtractor.normalizedRotation(rotation)
        var byLine: [Int: CGRect] = [:]
        for word in page.words {
            let rect = word.rect
            guard rect.width > 0, rect.height > 0 else { continue }
            let placed = turn == 0 ? rect : displayRect(rect, cropBox: cropBox, rotation: turn)
            byLine[word.line] = byLine[word.line].map { $0.union(placed) } ?? placed
        }
        // The synthetic text joins the recognised lines with newlines in order,
        // so the nth non-blank raw line is the nth recognised line.
        var lineOrdinal = 0
        let rects: [CGRect?] = lines.map { line in
            guard !line.isBlank else { return nil }
            defer { lineOrdinal += 1 }
            return byLine[lineOrdinal]
        }
        return PDFPageLayout(cropBox: displayBox(cropBox, rotation: turn), lineRects: rects)
    }
}

private extension CGRect {
    var isValid: Bool {
        minX.isFinite && minY.isFinite && maxX.isFinite && maxY.isFinite
    }
}

/// The document-wide layout model: where the body text lives horizontally, and
/// which y bands hold running heads and footers.
///
/// Built once per parse from a sample of pages, because per-page detection is
/// too noisy (a page may be half empty, or all table) and per-document
/// detection is exactly as much as the classifier needs.
struct PDFLayoutModel {

    /// How many pages to sample when fitting the model.
    static let sampleLimit = 40
    /// Histogram bucket width, in points.
    static let bucketWidth: CGFloat = 2
    /// A bucket counts as body only if this many lines cross it, relative to
    /// the busiest bucket. Marginalia (a handful of lines per page against a
    /// body of forty) fall well below it; a second text column does not.
    static let columnDensityFraction = 0.25
    /// The horizontal span the body text occupies on even-indexed pages, and
    /// on odd-indexed ones. They differ whenever margins are mirrored, which
    /// is exactly the case (Stephanus marginalia in Plato) that needs the
    /// tighter bound: a single union span would put the inner margin *inside*
    /// the body and let the marginalia through.
    var evenSpan: ClosedRange<CGFloat>?
    var oddSpan: ClosedRange<CGFloat>?
    /// The display-space orientation the spans were fitted to. A page of the
    /// other orientation gets no span at all: a book is not obliged to have
    /// only one shape of page, but a span fitted across two shapes describes
    /// neither, and the marginalia rule would then delete the wider one's body.
    var majorityIsLandscape = false

    /// The body span to judge `layout` against, or nil when there is none to
    /// be had — the page is unplaced, or it is one of the minority-orientation
    /// pages the model deliberately declines to speak for. A nil span skips
    /// the marginalia rule only; the vertical-zone, footnote and string-order
    /// rules go on working, in display space, on every page.
    func span(forPage index: Int, layout: PDFPageLayout?) -> ClosedRange<CGFloat>? {
        guard let layout, layout.isLandscape == majorityIsLandscape else { return nil }
        return (index % 2 == 0 ? evenSpan : oddSpan) ?? evenSpan ?? oddSpan
    }

    // MARK: - Fitting

    /// Fits the model to `layouts`, considering only pages flagged usable.
    /// Returns nil when no page has trustworthy geometry.
    static func build(pages: [[PDFRawLine]],
                      layouts: [PDFPageLayout?],
                      usable: [Bool]) -> PDFLayoutModel? {
        // Which way round most of the book reads. Whichever loses is left out
        // of the fit entirely: thirty pages of turned statistical tables are
        // exactly the data you least want a body span fitted to.
        var landscape = 0
        var portrait = 0
        for pageIndex in pages.indices where usable.indices.contains(pageIndex) && usable[pageIndex] {
            guard let layout = layouts[pageIndex] else { continue }
            if layout.isLandscape { landscape += 1 } else { portrait += 1 }
        }
        guard landscape + portrait > 0 else { return nil }
        let majorityIsLandscape = landscape > portrait
        let eligible = pages.indices.map { pageIndex in
            usable.indices.contains(pageIndex) && usable[pageIndex]
                && layouts[pageIndex]?.isLandscape == majorityIsLandscape
        }

        let sampled = sampleIndices(count: pages.count, usable: eligible)
        guard !sampled.isEmpty else { return nil }

        var evenRects: [CGRect] = []
        var oddRects: [CGRect] = []
        for pageIndex in sampled {
            guard let layout = layouts[pageIndex] else { continue }
            for index in pages[pageIndex].indices where !pages[pageIndex][index].isBlank {
                guard let rect = layout.rect(at: index) else { continue }
                if pageIndex % 2 == 0 { evenRects.append(rect) } else { oddRects.append(rect) }
            }
        }
        let all = evenRects + oddRects
        guard !all.isEmpty else { return nil }

        let combined = bodySpan(of: all)
        let even = evenRects.count >= 40 ? bodySpan(of: evenRects) : nil
        let odd = oddRects.count >= 40 ? bodySpan(of: oddRects) : nil

        return PDFLayoutModel(evenSpan: even ?? combined,
                              oddSpan: odd ?? combined,
                              majorityIsLandscape: majorityIsLandscape)
    }

    /// Evenly spaced usable pages, alternating parity so mirrored margins are
    /// both represented (a plain stride of 2 would only ever see one side).
    static func sampleIndices(count: Int, usable: [Bool]) -> [Int] {
        guard count > 0 else { return [] }
        let candidates = (0..<count).filter { usable.indices.contains($0) && usable[$0] }
        guard candidates.count > sampleLimit else { return candidates }
        let step = Double(candidates.count - 1) / Double(sampleLimit - 1)
        var picked: [Int] = []
        var seen = Set<Int>()
        for i in 0..<sampleLimit {
            // The `i % 2` nudge breaks an even stride, so both page parities
            // land in the sample.
            var slot = Int((Double(i) * step).rounded()) + (i % 2)
            slot = min(slot, candidates.count - 1)
            let page = candidates[slot]
            if seen.insert(page).inserted { picked.append(page) }
        }
        return picked.sorted()
    }

    /// The x range covered by lines dense enough to be body text. Runs of
    /// sparse buckets at either edge — the margin where section numbers and
    /// Stephanus letters live — are left outside.
    static func bodySpan(of rects: [CGRect]) -> ClosedRange<CGFloat>? {
        guard !rects.isEmpty else { return nil }
        let lowest = rects.map(\.minX).min() ?? 0
        let highest = rects.map(\.maxX).max() ?? 0
        guard highest > lowest else { return nil }
        let bucketCount = max(1, Int(((highest - lowest) / bucketWidth).rounded(.up)) + 1)
        guard bucketCount < 100_000 else { return lowest...highest }

        var counts = [Int](repeating: 0, count: bucketCount)
        for rect in rects {
            let low = max(0, Int((rect.minX - lowest) / bucketWidth))
            let high = min(bucketCount - 1, Int((rect.maxX - lowest) / bucketWidth))
            guard low <= high else { continue }
            for bucket in low...high { counts[bucket] += 1 }
        }
        guard let peak = counts.max(), peak > 0 else { return lowest...highest }
        let threshold = max(1, Int((Double(peak) * columnDensityFraction).rounded()))
        guard let first = counts.firstIndex(where: { $0 >= threshold }),
              let last = counts.lastIndex(where: { $0 >= threshold }) else { return lowest...highest }
        return (lowest + CGFloat(first) * bucketWidth)...(lowest + CGFloat(last + 1) * bucketWidth)
    }

    // MARK: - Running heads and footers

    /// A vertical gap counts as the white space under a running head only when
    /// it is this much wider than the page's ordinary line pitch.
    static let zoneGapRatio: CGFloat = 1.4
    static let zoneGapSlack: CGFloat = 3
    /// How many lines a running head or footer may be. Three covers the
    /// deepest real case in the corpus (head, page number and running
    /// sub-head, all above the same gap). Letting it reach further is how a
    /// three-column tax publication loses the last line of its first column:
    /// with the columns interleaved by y, *some* paragraph gap always
    /// qualifies eventually.
    static let zoneMaximumLines = 3

    /// The line indices of `lines` that sit above the running-head gap or
    /// below the footer gap.
    ///
    /// A fixed band ("the top 8% of the crop box") is tempting and wrong twice
    /// over: a generous band reaches into the first lines of the body, and a
    /// tight one misses a head set close to the text. What actually marks a
    /// running head is the *white space* under it — a gap noticeably wider
    /// than the page's own line pitch — and that is scale-free, so it works
    /// on a 432 pt Loeb page and a 792 pt government report alike.
    static func verticalZone(lines: [PDFRawLine], layout: PDFPageLayout) -> Set<Int> {
        var placed: [(index: Int, midY: CGFloat)] = []
        for index in lines.indices where !lines[index].isBlank {
            guard let rect = layout.rect(at: index) else { continue }
            placed.append((index, rect.midY))
        }
        guard placed.count >= 4 else { return [] }
        placed.sort { $0.midY > $1.midY }

        var gaps: [CGFloat] = []
        gaps.reserveCapacity(placed.count - 1)
        for i in 1..<placed.count { gaps.append(placed[i - 1].midY - placed[i].midY) }
        let pitch = percentile(gaps, 0.5)
        guard pitch > 0 else { return [] }
        let minimumGap = max(pitch * zoneGapRatio, pitch + zoneGapSlack)
        let reach = min(zoneMaximumLines, max(1, placed.count / 4))

        var zone = Set<Int>()
        // Head: the deepest qualifying gap inside the page's first `reach`
        // lines, so a head *and* a running sub-head both land in the zone.
        var headCut = 0
        for i in 1...min(reach, gaps.count) where gaps[i - 1] >= minimumGap { headCut = i }
        for i in 0..<headCut { zone.insert(placed[i].index) }

        var footCut = 0
        for i in 1...min(reach, gaps.count) where gaps[gaps.count - i] >= minimumGap { footCut = i }
        for i in 0..<footCut { zone.insert(placed[placed.count - 1 - i].index) }
        return zone
    }

    // MARK: - Statistics

    /// The value at `fraction` through a sorted copy of `values`.
    static func percentile(_ values: [CGFloat], _ fraction: Double) -> CGFloat {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let index = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * fraction).rounded())))
        return sorted[index]
    }
}

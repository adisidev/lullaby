import Foundation

/// Translation table between the app's one coordinate system (UTF-16 offsets
/// into `BookContent.fullText`, "clean" offsets) and the raw per-page text
/// PDFKit hands back from `PDFPage.string` ("raw" offsets).
///
/// The global coordinate system never changes: everything from the speech
/// engine to the ETA keeps working in clean offsets. This map only lives at
/// the two edges where the PDF *page* is involved — drawing the spoken-word
/// highlight on the page, and turning a click on the page back into a clean
/// offset.
///
/// A `Segment` is a maximal run in which cleaned characters sit 1:1 (by
/// position) on raw page characters. Collapsing a whitespace run of two or
/// more characters ends a segment; re-joining a line-break hyphen ends a
/// segment; a stripped header/footer/page-number line simply produces no
/// segments at all.
struct PDFPositionMap: Codable, Hashable {

    struct Segment: Codable, Hashable {
        var cleanStart: Int
        var rawStart: Int
        var length: Int

        var cleanEnd: Int { cleanStart + length }
        var rawEnd: Int { rawStart + length }
    }

    /// One entry per page of the document, in page order, including pages
    /// that contributed no text (those have `cleanLength == 0` and no
    /// segments) so `pages[i].pageIndex == i`.
    struct Page: Codable, Hashable {
        var pageIndex: Int
        var cleanStart: Int
        var cleanLength: Int
        /// `rawStart` is a UTF-16 offset into this page's `PDFPage.string`.
        var segments: [Segment]

        var cleanEnd: Int { cleanStart + cleanLength }
        var isEmpty: Bool { segments.isEmpty }
    }

    var pages: [Page]

    init(pages: [Page] = []) {
        self.pages = pages
    }

    var isEmpty: Bool { pages.allSatisfy(\.isEmpty) }

    // MARK: - Page lookup

    /// The recorded page whose `pageIndex` is `index`, if any.
    func page(at index: Int) -> Page? {
        if pages.indices.contains(index), pages[index].pageIndex == index {
            return pages[index]
        }
        return pages.first { $0.pageIndex == index }
    }

    /// Index **into `pages`** of the page owning `offset`: the last page whose
    /// `cleanStart` is `<= offset`, backing up over pages that contributed no
    /// text. Returns nil when the map has no text at all.
    func pageSlot(forCleanOffset offset: Int) -> Int? {
        guard !pages.isEmpty else { return nil }
        var slot: Int
        if offset <= pages[0].cleanStart {
            slot = 0
        } else {
            var low = 0
            var high = pages.count - 1
            while low < high {
                let mid = (low + high + 1) / 2
                if pages[mid].cleanStart <= offset { low = mid } else { high = mid - 1 }
            }
            slot = low
        }
        // Empty pages share a `cleanStart` with their neighbours; step off them.
        while slot >= 0 && pages[slot].isEmpty { slot -= 1 }
        if slot < 0 {
            slot = pages.firstIndex { !$0.isEmpty } ?? -1
        }
        return slot >= 0 ? slot : nil
    }

    func pageIndex(forCleanOffset offset: Int) -> Int? {
        pageSlot(forCleanOffset: offset).map { pages[$0].pageIndex }
    }

    // MARK: - clean -> raw

    /// Maps a clean offset to the page that holds it and the raw offset of the
    /// character there, snapping into the nearest segment when the offset
    /// lands on a collapsed-whitespace or de-hyphenation gap.
    func rawLocation(forCleanOffset offset: Int) -> (pageIndex: Int, rawOffset: Int)? {
        guard let slot = pageSlot(forCleanOffset: offset) else { return nil }
        let page = pages[slot]
        guard let raw = Self.rawOffset(in: page, forCleanOffset: offset) else { return nil }
        return (page.pageIndex, raw)
    }

    /// Maps a clean range to the raw range on the page containing its start,
    /// spanning from the first to the last mapped character. A de-hyphenated
    /// word therefore maps to a raw range that still includes the hyphen and
    /// the line break, which is what you want visually. Ranges that cross a
    /// page boundary are clamped to the start page's portion.
    func rawRange(forCleanRange range: NSRange) -> (pageIndex: Int, range: NSRange)? {
        guard range.length >= 0 else { return nil }
        guard let slot = pageSlot(forCleanOffset: range.location) else { return nil }
        let page = pages[slot]
        let lower = range.location
        let upper = max(range.location + 1, range.upperBoundExclusive)

        var firstRaw: Int?
        var lastRaw: Int?
        var i = Self.firstSegmentIndex(in: page, endingAfter: lower)
        while i < page.segments.count {
            let segment = page.segments[i]
            if segment.cleanStart >= upper { break }
            let start = max(lower, segment.cleanStart)
            let end = min(upper, segment.cleanEnd)
            if end > start {
                if firstRaw == nil { firstRaw = segment.rawStart + (start - segment.cleanStart) }
                lastRaw = segment.rawStart + (end - segment.cleanStart)
            }
            i += 1
        }

        guard let first = firstRaw, let last = lastRaw, last > first else { return nil }
        return (page.pageIndex, NSRange(location: first, length: last - first))
    }

    // MARK: - raw -> clean

    /// Reverse map for tap-to-jump. Snaps to the nearest segment when the tap
    /// lands on stripped text (a running header, a page number) or inside a
    /// collapsed gap. Returns nil when the page contributed no text at all.
    func cleanOffset(pageIndex: Int, rawOffset: Int) -> Int? {
        guard let page = page(at: pageIndex), !page.isEmpty else { return nil }
        let segments = page.segments

        if rawOffset < segments[0].rawStart { return segments[0].cleanStart }

        var low = 0
        var high = segments.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if segments[mid].rawStart <= rawOffset { low = mid } else { high = mid - 1 }
        }
        let segment = segments[low]
        if rawOffset < segment.rawEnd {
            return segment.cleanStart + (rawOffset - segment.rawStart)
        }
        // In a gap after `segment`: snap to whichever side is closer.
        let beforeDistance = rawOffset - (segment.rawEnd - 1)
        guard low + 1 < segments.count else { return segment.cleanEnd - 1 }
        let next = segments[low + 1]
        let afterDistance = next.rawStart - rawOffset
        return afterDistance < beforeDistance ? next.cleanStart : segment.cleanEnd - 1
    }

    /// First clean offset on `pageIndex` at or after `rawOffset`. Used to turn
    /// a PDF outline destination into a chapter start; falls back to the
    /// page's own `cleanStart`.
    func cleanOffset(onPage pageIndex: Int, atOrAfterRawOffset rawOffset: Int) -> Int? {
        guard let page = page(at: pageIndex), !page.isEmpty else { return nil }
        for segment in page.segments where segment.rawEnd > rawOffset {
            return segment.cleanStart + max(0, rawOffset - segment.rawStart)
        }
        return page.cleanStart
    }

    /// The clean offset a page's text starts at, or nil when it has none.
    func cleanStart(ofPage pageIndex: Int) -> Int? {
        guard let page = page(at: pageIndex), !page.isEmpty else { return nil }
        return page.cleanStart
    }

    // MARK: - Segment search

    private static func rawOffset(in page: Page, forCleanOffset offset: Int) -> Int? {
        guard !page.segments.isEmpty else { return nil }
        let i = firstSegmentIndex(in: page, endingAfter: offset)
        guard i < page.segments.count else {
            let last = page.segments[page.segments.count - 1]
            return max(last.rawStart, last.rawEnd - 1)
        }
        let segment = page.segments[i]
        if offset < segment.cleanStart { return segment.rawStart }   // gap: snap forward
        return segment.rawStart + (offset - segment.cleanStart)
    }

    /// Index of the first segment whose `cleanEnd` is greater than `offset`.
    /// Returns `segments.count` when there is none.
    private static func firstSegmentIndex(in page: Page, endingAfter offset: Int) -> Int {
        let segments = page.segments
        var low = 0
        var high = segments.count
        while low < high {
            let mid = (low + high) / 2
            if segments[mid].cleanEnd > offset { high = mid } else { low = mid + 1 }
        }
        return low
    }
}

/// Accumulates a `PDFPositionMap` while `PDFParser` walks the document.
final class PDFPositionMapBuilder {
    private var pages: [PDFPositionMap.Page] = []
    private var open: PDFPositionMap.Page?

    func beginPage(index: Int, cleanStart: Int) {
        closePage(cleanEnd: cleanStart)
        open = PDFPositionMap.Page(pageIndex: index,
                                   cleanStart: cleanStart,
                                   cleanLength: 0,
                                   segments: [])
    }

    /// `segments` must already be expressed in global clean offsets and raw
    /// offsets into the current page's `PDFPage.string`.
    func append(segments: [PDFPositionMap.Segment]) {
        guard var page = open, !segments.isEmpty else { return }
        if page.segments.isEmpty, let first = segments.first {
            // The page starts where its first mapped character landed, not at
            // the paragraph separator that precedes it.
            page.cleanStart = first.cleanStart
        }
        page.segments.append(contentsOf: segments)
        open = page
    }

    func endPage(cleanEnd: Int) {
        closePage(cleanEnd: cleanEnd)
    }

    private func closePage(cleanEnd: Int) {
        guard var page = open else { return }
        open = nil
        page.cleanLength = max(0, cleanEnd - page.cleanStart)
        pages.append(page)
    }

    func build(cleanEnd: Int) -> PDFPositionMap {
        closePage(cleanEnd: cleanEnd)
        return PDFPositionMap(pages: pages)
    }
}

import PDFKit

#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Owns "the highlight annotations that are on the document right now".
///
/// `PDFView.highlightedSelections` looks like the obvious way to paint the
/// spoken word, but it does not reliably invalidate the *previous* highlight's
/// screen region: scrolling or a fast word rate leaves the old rectangle
/// painted on the page — the user-visible "dual cursor" bug. Adding and
/// removing a real `PDFAnnotation` goes through `PDFPage`'s own change
/// notification, which invalidates correctly on both platforms.
///
/// The layer is deliberately dumb: hand it a list of `(page, rect)` pairs in
/// **page space** and it makes the document show exactly those and nothing
/// else. That is all the OCR highlight path (v1.2 §4) needs too — it produces
/// its rects from recognised-word geometry instead of from a `PDFSelection`,
/// and reuses this class unchanged.
final class PDFHighlightLayer {

    /// Annotations are removed from the page they were *added* to. Keeping the
    /// pair means a highlight can never be orphaned by the document scrolling,
    /// re-laying out, or the next word landing on a different page.
    private var active: [(annotation: PDFAnnotation, page: PDFPage)] = []

    var isEmpty: Bool { active.isEmpty }

    deinit { removeAll() }

    /// Replaces every current highlight with one annotation per rect.
    /// Passing an empty array is the same as `removeAll()`.
    func show(_ rects: [(page: PDFPage, rect: CGRect)]) {
        removeAll()
        for entry in rects {
            let rect = entry.rect
            guard rect.width > 0, rect.height > 0,
                  rect.origin.x.isFinite, rect.origin.y.isFinite,
                  rect.width.isFinite, rect.height.isFinite else { continue }
            // A hair of padding so the highlight doesn't clip the glyphs'
            // ascenders and descenders.
            let bounds = rect.insetBy(dx: -1, dy: -1)
            let annotation = PDFAnnotation(bounds: bounds, forType: .highlight, withProperties: nil)
            annotation.color = .hearsayHighlight
            annotation.shouldPrint = false
            // Never selectable/editable: this is a playback cursor, not user
            // markup, and it must not end up in the document's own edit undo.
            annotation.isReadOnly = true
            entry.page.addAnnotation(annotation)
            active.append((annotation, entry.page))
        }
    }

    func removeAll() {
        for entry in active {
            entry.page.removeAnnotation(entry.annotation)
        }
        active.removeAll(keepingCapacity: true)
    }

    // MARK: - Selections

    /// The page-space rects a `PDFSelection` occupies, one per line. A word
    /// broken across a line-break hyphen legitimately produces two.
    static func rects(for selection: PDFSelection, on page: PDFPage) -> [(page: PDFPage, rect: CGRect)] {
        let lines = selection.selectionsByLine()
        let selections = lines.isEmpty ? [selection] : lines
        var result: [(page: PDFPage, rect: CGRect)] = []
        for line in selections {
            for linePage in line.pages {
                let bounds = line.bounds(for: linePage)
                guard bounds.width > 0.5, bounds.height > 0.5 else { continue }
                result.append((linePage, bounds))
            }
        }
        if result.isEmpty {
            let bounds = selection.bounds(for: page)
            if bounds.width > 0.5, bounds.height > 0.5 { result.append((page, bounds)) }
        }
        return result
    }
}

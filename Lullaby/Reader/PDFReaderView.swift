import PDFKit
import SwiftUI

#if os(macOS)
import AppKit
typealias PlatformGestureRecognizer = NSGestureRecognizer
#else
import UIKit
typealias PlatformGestureRecognizer = UIGestureRecognizer
#endif

/// The reader for PDF books: the real pages, with the spoken word highlighted
/// in place. The extracted-text reader (`ReaderView.readerBody`) stays for
/// EPUBs.
///
/// Everything here still speaks the app's one coordinate system — UTF-16
/// offsets into `BookContent.fullText`. `PDFPositionMap` translates at the two
/// edges only: clean → raw to draw the highlight, raw → clean to turn a click
/// on a page into a seek.
struct PDFReaderView: View {
    let document: PDFDocument
    let map: PDFPositionMap
    /// Present only for image-only PDFs that were OCR'd. When it is, the page
    /// has no text layer, so both the highlight rects and the click hit-testing
    /// come from recognised-word geometry instead of from `PDFSelection`.
    var ocrGeometry: PDFOCRGeometry?
    let engine: SpeechEngine
    @Binding var isFollowing: Bool
    /// Called for every click-to-jump, so `ReaderView` can do the two things
    /// that always go together when the user moves by hand: turn follow-along
    /// back on and forget where `n` / `N` were stepping from.
    var onUserMove: () -> Void = {}
    /// The reader's shared key table (see `ReaderKeyCommands`). Returns true
    /// when the character was consumed. `isRepeat` is the OS auto-repeat flag.
    var keyHandler: (Character, Bool) -> Bool = { _, _ in false }
    /// Bumped by `zz`. Follow-along is usually already on when it is pressed,
    /// so "turn following on" isn't a state change the view can notice — this
    /// counter is what makes the scroll unconditional.
    var recenterToken: Int = 0

    var body: some View {
        PDFPageReader(document: document,
                      map: map,
                      ocrGeometry: ocrGeometry,
                      highlight: engine.currentWordRange,
                      isFollowing: isFollowing,
                      recenterToken: recenterToken,
                      keyHandler: keyHandler,
                      onUserScroll: { if isFollowing { isFollowing = false } },
                      onJump: { offset in
                          engine.seek(toOffset: offset)
                          onUserMove()
                      },
                      onJumpAndPlay: { offset in
                          // Double click/tap: read from here, whatever the
                          // transport was doing.
                          //
                          // The *first* click of that double click already
                          // seeked here, and a seek during playback restarts
                          // the utterance. Playing again from the same word
                          // would restart it a second time — an audible
                          // stutter for no change of position — so when the
                          // engine is already reading this very word, the
                          // second click has nothing left to do.
                          let alreadyHere = engine.isPlaying
                              && engine.currentWordRange.map { NSLocationInRange(offset, $0) } == true
                          if !alreadyHere { engine.play(from: offset) }
                          onUserMove()
                      })
        .overlay(alignment: .bottom) {
            if !isFollowing {
                Button {
                    isFollowing = true
                } label: {
                    Label("Resume following", systemImage: "location.fill")
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(.regularMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(.primary.opacity(0.08)))
                        .shadow(radius: 8, y: 3)
                }
                .buttonStyle(.plain)
                .padding(.bottom, 14)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: isFollowing)
    }
}

// MARK: - The representable

struct PDFPageReader {
    let document: PDFDocument
    let map: PDFPositionMap
    let ocrGeometry: PDFOCRGeometry?
    /// Global UTF-16 range of the spoken word.
    let highlight: NSRange?
    let isFollowing: Bool
    /// See `PDFReaderView.recenterToken`.
    let recenterToken: Int
    let keyHandler: (Character, Bool) -> Bool
    let onUserScroll: () -> Void
    /// Reports a clean offset the user clicked on.
    let onJump: (Int) -> Void
    /// The same, from a double click/tap: seek *and* play.
    let onJumpAndPlay: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    fileprivate func makeView(coordinator: Coordinator) -> ReaderPDFView {
        let view = ReaderPDFView()
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.autoScales = true
        view.document = document
        view.keyHandler = { [weak coordinator] character, isRepeat in
            coordinator?.parent.keyHandler(character, isRepeat) ?? false
        }

        // Single click/tap seeks; double click/tap seeks *and* plays. The two
        // recognisers run simultaneously on purpose — the single one is never
        // made to wait for the double one to fail, because that would put a
        // double-click-interval delay on every ordinary tap-to-jump. So a
        // double click fires the seek on its first click and adds the play on
        // its second.
        #if os(iOS)
        view.usePageViewController(false)
        view.backgroundColor = .secondarySystemBackground
        let tap = UITapGestureRecognizer(target: coordinator,
                                         action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = coordinator
        view.addGestureRecognizer(tap)

        let doubleTap = UITapGestureRecognizer(target: coordinator,
                                               action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.cancelsTouchesInView = false
        doubleTap.delegate = coordinator
        view.addGestureRecognizer(doubleTap)
        #else
        view.backgroundColor = .windowBackgroundColor
        let click = NSClickGestureRecognizer(target: coordinator,
                                             action: #selector(Coordinator.handleTap(_:)))
        // Don't swallow PDFView's own mouse handling (drag-scroll, selection).
        click.delaysPrimaryMouseButtonEvents = false
        click.delegate = coordinator
        view.addGestureRecognizer(click)

        let doubleClick = NSClickGestureRecognizer(target: coordinator,
                                                   action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleClick.numberOfClicksRequired = 2
        doubleClick.delaysPrimaryMouseButtonEvents = false
        doubleClick.delegate = coordinator
        view.addGestureRecognizer(doubleClick)
        #endif

        coordinator.attach(to: view)
        return view
    }

    fileprivate func updateView(_ view: ReaderPDFView, coordinator: Coordinator) {
        coordinator.parent = self
        if view.document !== document {
            coordinator.clearHighlight()
            view.document = document
        }
        coordinator.apply(highlight: highlight,
                          isFollowing: isFollowing,
                          recenterToken: recenterToken)
    }

    fileprivate static func dismantle(_ view: ReaderPDFView, coordinator: Coordinator) {
        view.keyHandler = nil
        coordinator.clearHighlight()
    }

    // MARK: Coordinator

    final class Coordinator: NSObject {
        var parent: PDFPageReader
        private(set) weak var view: ReaderPDFView?

        /// At most one set of highlight annotations exists at a time, and it
        /// always knows which page each one is on. See `PDFHighlightLayer`.
        private let highlightLayer = PDFHighlightLayer()

        private var lastHighlight: NSRange?
        private var lastFollowing = true
        private var lastRecenterToken = 0
        /// Scroll notifications arriving before this instant are treated as
        /// our own doing (initial layout, a programmatic `go(to:)`) rather
        /// than as the user scrolling away.
        private var programmaticUntil = Date.distantPast
        private var observers: [NSObjectProtocol] = []
        private var scrollObservation: NSKeyValueObservation?
        private var scrollViewHooked = false
        private var scrollHookupAttempts = 0

        /// Follow-along is dropped on a genuine *scroll*, which means the
        /// content origin moved. A window resize changes the clip view's
        /// bounds size (and republishes the same notification) without the
        /// user having gone anywhere, so the origin is what gets compared.
        private var lastScrollOrigin: CGPoint?
        private var lastViewSize: CGSize = .zero
        /// Zooming moves the scroll origin without the user having scrolled.
        /// `-1` means "not measured yet", so the first real value re-anchors
        /// rather than counting as a change.
        private var lastScaleFactor: CGFloat = -1

        /// The resume scroll, parked because it was asked for before the view
        /// had a window or a non-zero height. `PDFView.go(to:on:)` is a no-op
        /// then, and nothing ever asked again — which is why a PDF book used to
        /// open at page one instead of where it was left.
        private var pendingScroll: (page: PDFPage, bounds: CGRect, force: Bool)?
        private var pendingScrollAttempts = 0
        private var pendingScrollScheduled = false
        #if os(macOS)
        private weak var clipView: NSClipView?
        #else
        private weak var scrollView: UIScrollView?
        #endif

        init(parent: PDFPageReader) {
            self.parent = parent
        }

        deinit {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            scrollObservation?.invalidate()
        }

        // MARK: Wiring

        func attach(to view: ReaderPDFView) {
            self.view = view
            // The first layout pass scrolls all by itself.
            programmaticUntil = Date().addingTimeInterval(1.5)
            lastViewSize = view.bounds.size
            lastScaleFactor = view.scaleFactor

            observers.append(NotificationCenter.default.addObserver(
                forName: .PDFViewVisiblePagesChanged,
                object: view,
                queue: .main) { [weak self] _ in
                    self?.noteScroll()
                })

            hookUpScrollView()
        }

        /// `PDFView` builds its inner scroll view lazily, so this retries a
        /// few times. Watching the scroll offset catches drags that don't
        /// change which pages are visible.
        private func hookUpScrollView() {
            guard !scrollViewHooked, let view else { return }
            guard let scrollView = Self.findScrollView(in: view) else {
                scrollHookupAttempts += 1
                guard scrollHookupAttempts < 20 else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    self?.hookUpScrollView()
                }
                return
            }
            scrollViewHooked = true
            #if os(macOS)
            let clipView = scrollView.contentView
            self.clipView = clipView
            lastScrollOrigin = clipView.bounds.origin
            clipView.postsBoundsChangedNotifications = true
            observers.append(NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: clipView,
                queue: .main) { [weak self] _ in
                    self?.noteScroll()
                })
            #else
            self.scrollView = scrollView
            lastScrollOrigin = scrollView.contentOffset
            scrollObservation = scrollView.observe(\.contentOffset, options: [.new]) { [weak self] _, _ in
                self?.noteScroll()
            }
            #endif
        }

        #if os(macOS)
        private static func findScrollView(in view: NSView) -> NSScrollView? {
            for subview in view.subviews {
                if let scrollView = subview as? NSScrollView { return scrollView }
                if let found = findScrollView(in: subview) { return found }
            }
            return nil
        }
        #else
        private static func findScrollView(in view: UIView) -> UIScrollView? {
            for subview in view.subviews {
                if let scrollView = subview as? UIScrollView { return scrollView }
                if let found = findScrollView(in: subview) { return found }
            }
            return nil
        }
        #endif

        // MARK: Follow-along

        private var currentScrollOrigin: CGPoint? {
            #if os(macOS)
            return clipView?.bounds.origin
            #else
            return scrollView?.contentOffset
            #endif
        }

        private func noteScroll() {
            guard let view else { return }

            // Layout has happened by the time anything scrolls, so this is the
            // earliest honest chance to run a parked resume scroll.
            if flushPendingScroll() { return }

            // Pinch, ⌘+/⌘-, and PDFKit's own auto-scaling all move the content
            // origin without the user having gone anywhere. Re-anchor, keep
            // following, and pull the spoken word back into the new viewport.
            let scale = view.scaleFactor
            if lastScaleFactor < 0 {
                lastScaleFactor = scale
            } else if abs(scale - lastScaleFactor) > 0.0001 {
                lastScaleFactor = scale
                lastViewSize = view.bounds.size
                lastScrollOrigin = currentScrollOrigin
                if lastFollowing { rescrollToHighlight() }
                return
            }

            #if os(macOS)
            // A live window resize continuously re-lays the document out and
            // moves the origin; none of that is the user scrolling away.
            if view.window?.inLiveResize == true {
                lastScrollOrigin = currentScrollOrigin
                lastViewSize = view.bounds.size
                return
            }
            #endif

            // Any change of the view's own size (window resize finished,
            // rotation, the controls bar appearing) re-anchors instead of
            // counting as a scroll.
            let size = view.bounds.size
            if size != lastViewSize {
                lastViewSize = size
                lastScrollOrigin = currentScrollOrigin
                return
            }

            let origin = currentScrollOrigin
            defer { if let origin { lastScrollOrigin = origin } }

            guard lastFollowing else { return }
            guard Date() >= programmaticUntil else { return }
            // Before the scroll view is hooked up there is no origin to
            // compare; `PDFViewVisiblePagesChanged` on its own is enough then.
            if let origin, let last = lastScrollOrigin {
                guard abs(origin.y - last.y) > 0.5 || abs(origin.x - last.x) > 0.5 else { return }
            }
            parent.onUserScroll()
        }

        // MARK: Highlight

        func clearHighlight() {
            highlightLayer.removeAll()
            lastHighlight = nil
        }

        func apply(highlight: NSRange?, isFollowing: Bool, recenterToken: Int = 0) {
            guard let view else { return }
            let followJustEnabled = isFollowing && !lastFollowing
            let recentring = recenterToken != lastRecenterToken
            let changed = highlight != lastHighlight
            lastFollowing = isFollowing
            lastHighlight = highlight
            lastRecenterToken = recenterToken
            guard changed || followJustEnabled || recentring else { return }

            guard let highlight,
                  let mapped = parent.map.rawRange(forCleanRange: highlight),
                  let page = view.document?.page(at: mapped.pageIndex) else {
                // Nothing to show (unloaded, paused into a gap, unmapped
                // range): whatever was painted before must go, or it becomes
                // the stale second cursor.
                highlightLayer.removeAll()
                return
            }

            // Real annotations rather than `highlightedSelections`: see
            // `PDFHighlightLayer`. `currentSelection` is never used — that is
            // the user's own selection and fights copy/paste.
            let rects = self.rects(forRawRange: mapped.range, pageIndex: mapped.pageIndex, page: page)
            guard !rects.isEmpty else {
                highlightLayer.removeAll()
                return
            }
            highlightLayer.show(rects)

            if isFollowing {
                scrollIfNeeded(view: view, rects: rects, force: recentring)
            }
        }

        /// The page-space rects a raw range occupies. The two paths differ only
        /// in where the geometry comes from: `PDFSelection` when the page has a
        /// text layer, the recognised word boxes when it doesn't. Both end up
        /// as one rect per line, and both feed the same `PDFHighlightLayer`.
        private func rects(forRawRange range: NSRange,
                           pageIndex: Int,
                           page: PDFPage) -> [(page: PDFPage, rect: CGRect)] {
            if let geometry = parent.ocrGeometry {
                return geometry.lineRects(onPage: pageIndex, intersecting: range)
                    .map { (page, $0) }
            }
            guard let selection = page.selection(for: range) else { return [] }
            return PDFHighlightLayer.rects(for: selection, on: page)
        }

        /// `force` is `zz`: scroll even when the word is already on screen,
        /// because "re-centre" is the whole point of the key.
        private func scrollIfNeeded(view: PDFView,
                                    rects: [(page: PDFPage, rect: CGRect)],
                                    force: Bool = false) {
            guard let first = rects.first else { return }
            let page = first.page
            let pageBounds = rects.filter { $0.page === page }
                .reduce(first.rect) { $0.union($1.rect) }
            guard pageBounds.width > 0, pageBounds.height > 0 else { return }

            // Before the first layout pass there is no viewport to be inside of
            // and `go(to:on:)` does nothing. Park the target and retry — this
            // is the resume position of a freshly opened book.
            guard isLaidOut(view) else {
                park(page: page, bounds: pageBounds, force: force)
                return
            }

            let inView = view.convert(pageBounds, from: page)
            let inset = min(70, max(0, view.bounds.height * 0.2))
            let comfortable = view.bounds.insetBy(dx: 0, dy: inset)
            if !force {
                guard !comfortable.contains(CGPoint(x: inView.midX, y: inView.midY)) else { return }
            }

            programmaticUntil = Date().addingTimeInterval(0.6)
            view.go(to: destination(view: view, page: page, bounds: pageBounds, force: force), on: page)
        }

        /// What `go(to:on:)` is actually asked for.
        ///
        /// Ordinarily a padded box around the word: `go(to:)` is
        /// scroll-to-visible, so the padding is what keeps the word off the
        /// very edge. For `zz` that is not enough — a word already just inside
        /// the viewport would not move at all — so the destination becomes a
        /// full viewport's worth of page centred on the word, which
        /// scroll-to-visible can only satisfy by putting the word in the
        /// middle.
        private func destination(view: PDFView, page: PDFPage, bounds: CGRect, force: Bool) -> CGRect {
            guard force else { return bounds.insetBy(dx: -30, dy: -90) }

            let scale = max(view.scaleFactor, 0.01)
            let viewportHeight = view.bounds.height / scale
            guard viewportHeight > bounds.height else { return bounds.insetBy(dx: -30, dy: -90) }

            var rect = CGRect(x: bounds.minX,
                              y: bounds.midY - viewportHeight / 2,
                              width: bounds.width,
                              height: viewportHeight)
            // A destination hanging off the page just scrolls to the page edge,
            // which is the right answer near the top or bottom anyway.
            let pageBox = page.bounds(for: view.displayBox)
            if rect.height < pageBox.height {
                rect.origin.y = min(max(rect.minY, pageBox.minY), pageBox.maxY - rect.height)
            }
            return rect
        }

        private func isLaidOut(_ view: PDFView) -> Bool {
            view.window != nil && view.bounds.height > 1 && view.bounds.width > 1
        }

        // MARK: The parked scroll

        private func park(page: PDFPage, bounds: CGRect, force: Bool) {
            // A newer target always replaces an older one — there is only ever
            // one place the reader wants to be.
            pendingScroll = (page: page, bounds: bounds, force: force)
            guard !pendingScrollScheduled else { return }
            pendingScrollAttempts = 0
            schedulePendingScroll()
        }

        /// Polls for the first layout pass. `PDFView` publishes no "I have laid
        /// out" notification, and the ones it does publish only fire *after*
        /// something scrolls — which is the very thing being waited for.
        private func schedulePendingScroll() {
            guard pendingScroll != nil else {
                pendingScrollScheduled = false
                return
            }
            guard pendingScrollAttempts < 50 else {
                // Five seconds without a window is not a slow layout, it is a
                // view that never appeared. Forget it rather than jumping the
                // reader somewhere much later.
                pendingScrollScheduled = false
                pendingScroll = nil
                return
            }
            pendingScrollAttempts += 1
            pendingScrollScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self else { return }
                self.pendingScrollScheduled = false
                if !self.flushPendingScroll() { self.schedulePendingScroll() }
            }
        }

        /// Runs the parked scroll if the view can finally honour it. Returns
        /// true when it did, so the caller knows the movement was ours.
        @discardableResult
        private func flushPendingScroll() -> Bool {
            guard let pending = pendingScroll, let view, isLaidOut(view) else { return false }
            pendingScroll = nil
            lastScaleFactor = view.scaleFactor
            lastViewSize = view.bounds.size
            programmaticUntil = Date().addingTimeInterval(0.6)
            view.go(to: destination(view: view,
                                    page: pending.page,
                                    bounds: pending.bounds,
                                    force: pending.force),
                    on: pending.page)
            lastScrollOrigin = currentScrollOrigin
            return true
        }

        /// Re-runs the current highlight's scroll unconditionally — what a zoom
        /// needs, since the word's position in the viewport changed without any
        /// new highlight to react to.
        private func rescrollToHighlight() {
            guard let view,
                  let highlight = lastHighlight,
                  let mapped = parent.map.rawRange(forCleanRange: highlight),
                  let page = view.document?.page(at: mapped.pageIndex) else { return }
            let rects = self.rects(forRawRange: mapped.range, pageIndex: mapped.pageIndex, page: page)
            guard !rects.isEmpty else { return }
            scrollIfNeeded(view: view, rects: rects, force: true)
        }

        // MARK: Click-to-jump

        @objc func handleTap(_ recognizer: PlatformGestureRecognizer) {
            guard let view, let clean = cleanOffset(at: recognizer.location(in: view)) else { return }
            programmaticUntil = Date().addingTimeInterval(0.6)
            parent.onJump(clean)
        }

        /// The second click/tap of a double. The first one already seeked
        /// (`handleTap` above fires on it), so all this adds is playback —
        /// which it starts unconditionally, including from paused.
        @objc func handleDoubleTap(_ recognizer: PlatformGestureRecognizer) {
            clearPDFViewSelection()
            guard let view, let clean = cleanOffset(at: recognizer.location(in: view)) else { return }
            programmaticUntil = Date().addingTimeInterval(0.6)
            parent.onJumpAndPlay(clean)
        }

        /// `PDFView` selects the word under a double click all by itself. That
        /// selection is the user's, not ours, and left behind it reads as a
        /// second cursor next to the playback highlight, so it goes — both now
        /// and after `PDFView`'s own mouse handling has run.
        private func clearPDFViewSelection() {
            guard let view else { return }
            view.clearSelection()
            DispatchQueue.main.async { [weak view] in
                view?.clearSelection()
            }
        }

        /// A point in view coordinates → the clean offset the user meant, or
        /// nil when it reverse-maps nowhere (empty page, stripped furniture,
        /// margin far from any word).
        private func cleanOffset(at point: CGPoint) -> Int? {
            guard let view, let document = view.document else { return nil }
            guard let page = view.page(for: point, nearest: true) else { return nil }
            let pageIndex = document.index(for: page)
            guard pageIndex >= 0 else { return nil }

            let pagePoint = view.convert(point, to: page)
            // `tapTolerance` is a distance on *screen*; the hit-testing below
            // all happens in page space, where a point is worth `scaleFactor`
            // screen points. Without the division, zooming in narrows the
            // usable target and zooming out makes it swallow the margins.
            let tolerance = OCRExtractor.tapTolerance / max(view.scaleFactor, 0.01)
            let rawIndex: Int
            if let geometry = parent.ocrGeometry {
                // No text layer to hit-test: find the nearest recognised word
                // and use where it starts in the synthetic page text.
                guard let word = geometry.word(onPage: pageIndex,
                                               nearest: pagePoint,
                                               tolerance: tolerance) else { return nil }
                rawIndex = word.rawLocation
            } else {
                rawIndex = page.characterIndex(at: pagePoint)
                guard rawIndex >= 0 else { return nil }
                // `characterIndex(at:)` snaps to the *nearest* character, even
                // for clicks in a margin or a blank region — which made
                // double-clicks land on surprising words. Only accept the hit
                // when the click is actually near that character.
                let bounds = page.characterBounds(at: rawIndex)
                if !bounds.isEmpty {
                    let dx = max(0, max(bounds.minX - pagePoint.x, pagePoint.x - bounds.maxX))
                    let dy = max(0, max(bounds.minY - pagePoint.y, pagePoint.y - bounds.maxY))
                    guard dx <= tolerance, dy <= tolerance else { return nil }
                }
            }
            return parent.map.cleanOffset(pageIndex: pageIndex, rawOffset: rawIndex)
        }
    }
}

#if os(iOS)
extension PDFPageReader.Coordinator: UIGestureRecognizerDelegate {
    /// Everything recognises alongside everything else: our two tap recognisers
    /// alongside each other (so the single tap never waits on the double tap
    /// failing) and both alongside `PDFView`'s own gestures.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }
}

extension PDFPageReader: UIViewRepresentable {
    func makeUIView(context: Context) -> ReaderPDFView { makeView(coordinator: context.coordinator) }
    func updateUIView(_ view: ReaderPDFView, context: Context) { updateView(view, coordinator: context.coordinator) }
    static func dismantleUIView(_ view: ReaderPDFView, coordinator: Coordinator) {
        dismantle(view, coordinator: coordinator)
    }
}
#else
extension PDFPageReader.Coordinator: NSGestureRecognizerDelegate {
    /// Same rule as on iOS: the one-click recogniser must fire on the first
    /// click of a double click rather than being cancelled by the two-click one.
    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: NSGestureRecognizer) -> Bool {
        true
    }
}

extension PDFPageReader: NSViewRepresentable {
    func makeNSView(context: Context) -> ReaderPDFView { makeView(coordinator: context.coordinator) }
    func updateNSView(_ view: ReaderPDFView, context: Context) { updateView(view, coordinator: context.coordinator) }
    static func dismantleNSView(_ view: ReaderPDFView, coordinator: Coordinator) {
        dismantle(view, coordinator: coordinator)
    }
}
#endif

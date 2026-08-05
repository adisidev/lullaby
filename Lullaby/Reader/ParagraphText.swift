import SwiftUI

/// One paragraph of the book.
///
/// Performance contract: only the paragraph that currently contains the
/// spoken word receives a non-nil `highlight` and therefore builds an
/// `AttributedString`; every other paragraph renders a plain `Text`. The
/// view is `Equatable`, so SwiftUI skips re-rendering paragraphs whose
/// highlight didn't change — the whole book's attributed text is never
/// rebuilt.
struct ParagraphText: View, Equatable {
    let index: Int
    let text: String
    let isHeading: Bool
    /// Highlight range **relative to this paragraph**, or nil.
    let highlight: NSRange?
    let fontSize: Double
    /// Reports where in the paragraph the user tapped, as a 0...1 fraction of
    /// the paragraph's text, plus whether it was a double tap — which means
    /// "jump here *and* start reading", where a single tap only seeks.
    var onTap: (Double, Bool) -> Void = { _, _ in }
    /// The paragraph's rendered height. `ReaderView` only cares whether the
    /// paragraph being read is taller than the viewport — a paragraph that is
    /// needs follow-along to scroll *inside* it, not just to its top.
    var onHeightChange: (Double) -> Void = { _ in }

    @State private var size: CGSize = .zero

    static func == (lhs: ParagraphText, rhs: ParagraphText) -> Bool {
        lhs.index == rhs.index
            && lhs.highlight == rhs.highlight
            && lhs.fontSize == rhs.fontSize
            && lhs.isHeading == rhs.isHeading
            && lhs.text == rhs.text
    }

    private var lineSpacing: Double { fontSize * 0.42 }
    private var estimatedLineHeight: Double { fontSize * 1.25 + lineSpacing }

    var body: some View {
        Text(attributed)
            .font(font)
            .lineSpacing(lineSpacing)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .contentShape(Rectangle())
            .onGeometryChange(for: CGSize.self) { proxy in
                proxy.size
            } action: { newSize in
                size = newSize
                onHeightChange(newSize.height)
            }
            .gesture(tapGesture)
            .accessibilityLabel(text)
    }

    /// Single tap seeks; double tap seeks *and* plays.
    ///
    /// The two are recognised **simultaneously**, deliberately: making the
    /// single tap wait for the double tap to fail would put a ~250 ms delay on
    /// every ordinary tap-to-jump. So the first tap of a double tap seeks (as
    /// it always did) and the second one adds the play — the same order the
    /// PDF reader's two click recognisers produce.
    private var tapGesture: some Gesture {
        SpatialTapGesture(count: 2, coordinateSpace: .local)
            .onEnded { value in onTap(fraction(at: value.location), true) }
            .simultaneously(with:
                SpatialTapGesture(count: 1, coordinateSpace: .local)
                    .onEnded { value in onTap(fraction(at: value.location), false) })
    }

    private var font: Font {
        isHeading
            ? .system(size: fontSize * 1.22, weight: .semibold, design: .serif)
            : .system(size: fontSize, design: .serif)
    }

    private var attributed: AttributedString {
        let ns = text as NSString
        guard let highlight,
              highlight.location >= 0,
              highlight.length > 0,
              highlight.upperBoundExclusive <= ns.length else {
            return AttributedString(text)
        }
        var result = AttributedString(ns.substring(to: highlight.location))
        var word = AttributedString(ns.substring(with: highlight))
        word.swiftUI.backgroundColor = Color.accentColor.opacity(0.32)
        word.swiftUI.foregroundColor = Color.primary
        result += word
        result += AttributedString(ns.substring(from: highlight.upperBoundExclusive))
        return result
    }

    /// SwiftUI's `Text` offers no character hit-testing, so tap-to-jump is
    /// approximated geometrically: the tap's y coordinate picks a line, the
    /// x coordinate a position within it, and the resulting fraction is
    /// mapped onto the paragraph's character range (then snapped to the
    /// nearest word start by the caller). Accurate to a word or two, which
    /// is all the feature needs.
    private func fraction(at location: CGPoint) -> Double {
        let height = max(size.height, 1)
        let width = max(size.width, 1)
        let lineHeight = max(estimatedLineHeight, 1)
        let totalLines = max(1.0, (height / lineHeight).rounded())
        let lineIndex = min(totalLines - 1, max(0, (location.y / lineHeight).rounded(.down)))
        let xFraction = min(1, max(0, location.x / width))
        return min(1, max(0, (lineIndex + xFraction) / totalLines))
    }
}

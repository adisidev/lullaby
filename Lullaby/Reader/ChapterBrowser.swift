import PDFKit
import SwiftUI

/// One line of the chapter browser: everything the row needs, precomputed, so
/// the view never touches the engine or the position map while scrolling.
struct ChapterRow: Identifiable, Equatable {
    enum State: Equatable {
        case finished
        case current
        case upcoming
    }

    var index: Int
    var title: String
    /// "p. 214" (or "p. xiv") for a PDF with a position map, "37%" for
    /// everything else.
    var locationLabel: String
    /// "1h 04m" — estimated listening time for this chapter at the current pace.
    var durationLabel: String
    var state: State
    /// 0…1 through this chapter. Only drawn for `.current`.
    var progress: Double

    var id: Int { index }
}

/// Turns the book's chapter list into rows. Pure: the page lookup, the word
/// count and the pace all arrive as parameters, which is also what makes it
/// testable without a `SpeechEngine`.
enum ChapterRows {
    /// `pageLabel` answers "what page is this offset on?" with whatever the
    /// document *prints* there — "xiv" for front matter, "C-3" for an appendix
    /// — and nil for a book that has no pages at all. It is a label rather than
    /// a number because a PDF's page labels are frequently neither sequential
    /// nor arabic, and "p. 14" for a page printed "xiv" sends the reader to the
    /// wrong place.
    ///
    /// `chapterSeconds` is the duration model's answer for a chapter — exact
    /// once that chapter has been silently rendered (v1.5 §F). It falls back to
    /// words × pace for anything the model has no figure for, which is what
    /// every row showed before. It is asked by *position in this list*, which
    /// is the only thing the model and the browser are guaranteed to agree on:
    /// `Chapter.index` is whatever the parser that made it chose.
    static func make(chapters: [Chapter],
                     currentOffset: Int,
                     totalLength: Int,
                     secondsPerWord: Double,
                     wordCount: (NSRange) -> Int,
                     pageLabel: (Int) -> String?,
                     chapterSeconds: (Int) -> TimeInterval? = { _ in nil }) -> [ChapterRow] {
        chapters.enumerated().map { position, chapter in
            let start = max(0, chapter.location)
            let nextStart = position + 1 < chapters.count
                ? chapters[position + 1].location
                : totalLength
            let end = max(start, chapter.length > 0 ? chapter.location + chapter.length : nextStart)

            let state: ChapterRow.State
            if currentOffset >= end && end > start {
                state = .finished
            } else if currentOffset >= start {
                state = .current
            } else {
                state = .upcoming
            }

            let span = end - start
            let progress = span > 0
                ? min(1, max(0, Double(currentOffset - start) / Double(span)))
                : 0

            let words = wordCount(NSRange(location: start, length: span))
            return ChapterRow(index: chapter.index,
                              title: chapter.title.isBlank ? "Chapter \(position + 1)" : chapter.title,
                              locationLabel: ChapterRowFormat.location(pageLabel: pageLabel(start),
                                                                      location: start,
                                                                      totalLength: totalLength),
                              durationLabel: ChapterRowFormat.duration(chapterSeconds(position)
                                                                       ?? Double(words) * secondsPerWord),
                              state: state,
                              progress: progress)
        }
    }
}

enum ChapterRowFormat {
    /// A page label when the book has one (PDFs carry a position map), the
    /// position through the text otherwise (EPUBs, and PDFs that reached the
    /// reader without a map).
    static func location(pageLabel: String?, location: Int, totalLength: Int) -> String {
        if let pageLabel, !pageLabel.isBlank { return "p. \(pageLabel)" }
        guard totalLength > 0 else { return "" }
        let fraction = Double(max(0, location)) / Double(totalLength)
        return "\(min(100, max(0, Int((fraction * 100).rounded()))))%"
    }

    /// Rounded **up** to the minute, like every other duration the app shows:
    /// "I'd rather overestimate than underestimate", and a chapter list whose
    /// rows sum to less than the total reads as a bug.
    static func duration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "—" }
        return DurationFormatter.compact(BookDurationMath.roundedUpToMinute(seconds))
    }
}

/// The chapter list itself (v1.3 §3): a popover on macOS, a sheet on iOS,
/// both triggered by the chapter title in the controls bar.
struct ChapterBrowser: View {
    let engine: SpeechEngine
    /// The rendered document, when there is one, purely for its page labels.
    var pdfDocument: PDFDocument?
    /// Called after a jump, so the reader can re-enable follow-along.
    var onNavigate: () -> Void = {}

    @Environment(\.dismiss) private var dismiss
    @State private var rows: [ChapterRow] = []
    @State private var didScrollToCurrent = false
    @State private var lastRebuildAt = Date.distantPast

    /// How often the within-chapter refresh is allowed to run. An hour-long
    /// chapter moves its progress bar by a pixel every few seconds; rebuilding
    /// the whole list on every paragraph would be pure waste.
    private static let refreshInterval: TimeInterval = 2

    var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            header
            Divider()
            list
        }
        .frame(width: 340, height: 420)
        .onAppear(perform: rebuild)
        .onChange(of: engine.currentChapterIndex, initial: false) { _, _ in rebuild() }
        .onChange(of: engine.currentParagraphIndex, initial: false) { _, _ in refresh() }
        #else
        NavigationStack {
            list
                .navigationTitle("Chapters")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
        .onAppear(perform: rebuild)
        .onChange(of: engine.currentChapterIndex, initial: false) { _, _ in rebuild() }
        .onChange(of: engine.currentParagraphIndex, initial: false) { _, _ in refresh() }
        #endif
    }

    private var header: some View {
        HStack {
            Text("Chapters")
                .font(.headline)
            Spacer()
            Text("\(rows.count)")
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    /// Auto-scrolls to the chapter being read, which for a 300-chapter book is
    /// the difference between a useful list and a wall of text.
    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { row in
                        Button { jump(to: row) } label: { rowLabel(row) }
                            .buttonStyle(.plain)
                            .id(row.index)
                        Divider()
                            .padding(.leading, 40)
                    }
                }
            }
            // Once, when the rows first arrive — not on every rebuild, or a
            // chapter boundary would yank the list out from under someone who
            // is reading it.
            .onChange(of: rows, initial: true) { _, _ in
                guard !didScrollToCurrent,
                      let current = rows.first(where: { $0.state == .current }) ?? rows.first else { return }
                didScrollToCurrent = true
                proxy.scrollTo(current.index, anchor: .center)
            }
        }
    }

    private func rowLabel(_ row: ChapterRow) -> some View {
        HStack(alignment: .top, spacing: 10) {
            marker(row)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 4) {
                Text(row.title)
                    .font(.subheadline.weight(row.state == .current ? .semibold : .regular))
                    .foregroundStyle(row.state == .finished ? .secondary : .primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                HStack(spacing: 6) {
                    if !row.locationLabel.isEmpty {
                        Text(row.locationLabel)
                        Text("·")
                    }
                    Text(row.durationLabel)
                }
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)

                if row.state == .current {
                    ProgressView(value: row.progress)
                        .progressViewStyle(.linear)
                        .tint(.accentColor)
                        .frame(height: 2)
                        .padding(.top, 1)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .contentShape(Rectangle())
        .background(row.state == .current ? Color.accentColor.opacity(0.09) : Color.clear)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel(row))
    }

    @ViewBuilder
    private func marker(_ row: ChapterRow) -> some View {
        switch row.state {
        case .finished:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.secondary)
        case .current:
            Image(systemName: "waveform")
                .foregroundStyle(Color.accentColor)
                .symbolRenderingMode(.hierarchical)
        case .upcoming:
            Image(systemName: "circle")
                .foregroundStyle(.quaternary)
        }
    }

    private func accessibilityLabel(_ row: ChapterRow) -> String {
        let state: String
        switch row.state {
        case .finished: state = "finished"
        case .current: state = "now playing"
        case .upcoming: state = "not started"
        }
        return "\(row.title), \(row.locationLabel), \(row.durationLabel), \(state)"
    }

    private func jump(to row: ChapterRow) {
        if let chapter = engine.content?.chapters.first(where: { $0.index == row.index }) {
            engine.jumpToChapter(chapter)
            onNavigate()
        }
        dismiss()
    }

    /// The chapter list is not a static thing: the current row carries a
    /// progress bar, and an hour-long chapter left it frozen for the whole time
    /// the browser was open. Paragraph changes are the right granularity to
    /// notice — throttled, because they arrive every few seconds.
    private func refresh() {
        let now = Date()
        guard now.timeIntervalSince(lastRebuildAt) >= Self.refreshInterval else { return }
        rebuild()
    }

    private func rebuild() {
        lastRebuildAt = Date()
        guard let content = engine.content else {
            rows = []
            return
        }
        rows = ChapterRows.make(chapters: content.chapters,
                                currentOffset: engine.currentOffset,
                                totalLength: max(engine.totalLength, content.utf16Length),
                                secondsPerWord: engine.secondsPerWord,
                                wordCount: { engine.wordCount(in: $0) },
                                pageLabel: { offset in
                                    guard let index = content.pdfMap?.pageIndex(forCleanOffset: offset) else {
                                        return nil
                                    }
                                    // The printed label when the document has
                                    // one — front matter is "xiv", not "14".
                                    // Physical position is the fallback.
                                    if let label = pdfDocument?.page(at: index)?.label, !label.isBlank {
                                        return label
                                    }
                                    return String(index + 1)
                                },
                                chapterSeconds: { engine.chapterSeconds($0) })
    }
}

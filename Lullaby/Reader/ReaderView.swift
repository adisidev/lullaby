import SwiftData
import SwiftUI

struct ReaderView: View {
    let book: Book

    @Environment(AppState.self) private var appState
    @Environment(\.modelContext) private var context

    @State private var engine = SpeechEngine()
    @State private var content: BookContent?
    /// Paragraph strings extracted once, so no substring work happens per frame.
    @State private var paragraphTexts: [String] = []
    @State private var isLoading = true
    @State private var loadingMessage = "Opening…"
    @State private var loadError: String?
    @State private var isFollowing = true

    var body: some View {
        @Bindable var appState = appState

        Group {
            if isLoading {
                loadingView
            } else if let loadError {
                ContentUnavailableView {
                    Label("Can't read this book", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(loadError)
                }
            } else if appState.rsvpEnabled {
                RSVPView(engine: engine)
            } else {
                readerBody
            }
        }
        .safeAreaInset(edge: .bottom) {
            if !isLoading && loadError == nil {
                ControlsBar(engine: engine,
                            rsvpEnabled: $appState.rsvpEnabled,
                            voiceIdentifier: $appState.voiceIdentifier,
                            speedMultiplier: $appState.speedMultiplier)
            }
        }
        .navigationTitle(book.displayTitle)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.visible, for: .navigationBar)
        #endif
        .toolbar { toolbarContent }
        .task { await load() }
        .onDisappear {
            engine.pause()
            engine.unload()
        }
    }

    // MARK: - Loading

    private var loadingView: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text(loadingMessage)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func load() async {
        guard content == nil else { return }
        isLoading = true
        loadError = nil

        let id = book.id
        if let cached = ContentCache.load(id: id) {
            apply(cached)
            return
        }

        let fileName = book.fileName
        let format = book.bookFormat
        loadingMessage = "Extracting text…"

        do {
            let url = try await resolveFileURL(fileName: fileName)
            let parsed = try await Task.detached(priority: .userInitiated) {
                try BookParsers.parse(url: url, format: format)
            }.value
            ContentCache.save(parsed.content, id: id)
            apply(parsed.content)
        } catch {
            loadError = error.localizedDescription
            isLoading = false
        }
    }

    private func resolveFileURL(fileName: String) async throws -> URL {
        switch FileStore.shared.downloadState(fileName: fileName) {
        case .ready:
            return FileStore.shared.url(forFileName: fileName)
        case .downloading:
            loadingMessage = "Downloading from iCloud…"
            return try await FileStore.shared.waitForDownload(fileName: fileName)
        case .missing:
            throw FileStore.StoreError.notDownloaded(fileName)
        }
    }

    private func apply(_ loaded: BookContent) {
        content = loaded
        paragraphTexts = loaded.paragraphs.map { loaded.paragraphText($0) }
        if book.totalLength != loaded.utf16Length { book.totalLength = loaded.utf16Length }
        engine.load(content: loaded,
                    book: book,
                    modelContext: context,
                    startOffset: book.currentOffset,
                    multiplier: appState.speedMultiplier,
                    voiceIdentifier: appState.voiceIdentifier)
        if book.totalWords != engine.totalWords { book.totalWords = engine.totalWords }
        book.lastReadAt = Date()
        try? context.save()
        isLoading = false
    }

    // MARK: - Reader

    @ViewBuilder
    private var readerBody: some View {
        if let content {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(content.paragraphs) { paragraph in
                            ParagraphText(index: paragraph.index,
                                          text: paragraphText(paragraph),
                                          isHeading: paragraph.isHeading,
                                          highlight: engine.highlightRange(inParagraph: paragraph),
                                          fontSize: appState.readerFontSize,
                                          onTapFraction: { fraction in
                                              jump(to: paragraph, fraction: fraction)
                                          })
                                .equatable()
                                .id(paragraph.index)
                        }
                    }
                    .frame(maxWidth: 720, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 24)
                }
                .onScrollPhaseChange { _, newPhase in
                    // Only a genuine user drag turns follow-along off;
                    // programmatic `scrollTo` animations don't.
                    if newPhase == .interacting {
                        isFollowing = false
                    }
                }
                .onChange(of: engine.currentParagraphIndex, initial: false) { _, newIndex in
                    guard isFollowing else { return }
                    withAnimation(.easeInOut(duration: 0.28)) {
                        proxy.scrollTo(newIndex, anchor: .center)
                    }
                }
                .onAppear {
                    proxy.scrollTo(engine.currentParagraphIndex, anchor: .center)
                }
                .overlay(alignment: .bottom) {
                    resumeFollowingPill(proxy: proxy)
                }
            }
        }
    }

    @ViewBuilder
    private func resumeFollowingPill(proxy: ScrollViewProxy) -> some View {
        if !isFollowing {
            Button {
                isFollowing = true
                withAnimation(.easeInOut(duration: 0.28)) {
                    proxy.scrollTo(engine.currentParagraphIndex, anchor: .center)
                }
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

    private func paragraphText(_ paragraph: Paragraph) -> String {
        paragraphTexts.indices.contains(paragraph.index)
            ? paragraphTexts[paragraph.index]
            : (content?.paragraphText(paragraph) ?? "")
    }

    /// Tap-to-jump: geometric approximation inside the paragraph, snapped to
    /// the nearest word start.
    private func jump(to paragraph: Paragraph, fraction: Double) {
        let approximate = paragraph.location + Int(fraction * Double(paragraph.length))
        engine.seek(toOffset: approximate)
        isFollowing = true
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            if let content, content.chapters.count > 1 {
                Menu {
                    ForEach(content.chapters) { chapter in
                        Button {
                            engine.jumpToChapter(chapter)
                            isFollowing = true
                        } label: {
                            if engine.currentChapterIndex == chapter.index {
                                Label(chapter.title, systemImage: "checkmark")
                            } else {
                                Text(chapter.title)
                            }
                        }
                    }
                } label: {
                    Label("Chapters", systemImage: "list.bullet")
                }
            }
        }
    }
}

import os
import PDFKit
import SwiftData
import SwiftUI

struct ReaderView: View {
    let book: Book

    private static let logger = Logger(subsystem: "zip.adi.hearsay", category: "Reader")

    @Environment(AppState.self) private var appState
    @Environment(\.modelContext) private var context
    /// The exact-duration pass runs only while the app is in front of the user
    /// (spec F6): it is a background CPU cost nobody asked for, and on iOS the
    /// background is where the *audio* has to keep going. Cancelling it loses
    /// nothing — every chapter it finished is already on disk.
    @Environment(\.scenePhase) private var scenePhase

    @State private var engine = SpeechEngine()
    @State private var content: BookContent?
    /// Paragraph strings extracted once, so no substring work happens per frame.
    @State private var paragraphTexts: [String] = []
    /// PDFs only: the real pages, so the spoken word can be highlighted on them.
    @State private var pdfDocument: PDFDocument?
    @State private var isLoading = true
    @State private var loadingMessage = "Opening…"
    @State private var loadError: String?
    @State private var isFollowing = true

    // MARK: Per-book voice and speed (v1.5 §G3)

    /// The values this reader is actually using: the book's own when it has
    /// them, the global defaults otherwise. Held here rather than read straight
    /// off `AppState` so the controls show what is playing — and every change
    /// made here writes *both* the book override and the global default, so a
    /// user who never thinks about per-book settings still sees their last
    /// choice on the next book they open.
    @State private var voiceIdentifier: String?
    @State private var speedMultiplier: Double = 1.0
    /// Debounces the `save()` behind a slider drag; the model writes themselves
    /// are free, the save is not.
    @State private var preferenceSaveToken = 0

    // MARK: Key grammar (v1.4 §1)

    /// The one interpreter both key routes feed. A plain `let`-like `@State`
    /// reference: it is not `@Observable`, so a half-typed `3` or `m` doesn't
    /// redraw the reader.
    @State private var interpreter = ReaderKeyInterpreter()
    /// What `.` replays.
    @State private var lastMotion: ReaderKeyInterpreter.Action?
    /// Bumped by `zz`; both readers watch it and re-centre unconditionally.
    @State private var recenterToken = 0
    @State private var showHelp = false

    @State private var isSearching = false
    @State private var searchQuery = ""
    /// The query `n` / `N` step through — only set once a search is submitted.
    @State private var activeQuery = ""
    /// Where the last match was found, so `n` can advance past a match that
    /// `seek` snapped back to the start of its word.
    @State private var searchCursor: Int?

    /// The transient one-word aside ("wrapped", "not found", "mark a").
    @State private var hint: String?
    @State private var hintToken = 0

    /// `=` / `-` write the multiplier straight through but only tell the engine
    /// once the burst stops; see `changeSpeed(byWPM:)`.
    @State private var speedApplyToken = 0
    private static let speedApplyDelay: TimeInterval = 0.3

    // MARK: Follow-along inside a very long paragraph (R7)

    /// Rendered heights of the paragraphs near the head, reported by
    /// `ParagraphText`. Only used to answer "is the current paragraph taller
    /// than the viewport?", and pruned as the head moves.
    @State private var paragraphHeights: [Int: Double] = [:]
    @State private var viewportHeight: Double = 0

    /// True once the PDF page view can be shown: a PDF book whose document
    /// loaded and whose parse produced a position map. Anything missing falls
    /// back to the extracted-text reader.
    ///
    /// An OCR'd (image-only) book qualifies on the same terms — its map is over
    /// the synthetic page text — and showing it the pages matters even more
    /// there, since the reflowed text is Vision's guess while the page image is
    /// the original.
    private var usesPDFPages: Bool {
        guard book.bookFormat == .pdf, pdfDocument != nil, let content else { return false }
        return content.pdfMap != nil || content.ocrGeometry != nil
    }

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
            } else if usesPDFPages, let pdfDocument, let map = content?.pdfMap {
                PDFReaderView(document: pdfDocument,
                              map: map,
                              ocrGeometry: content?.ocrGeometry,
                              engine: engine,
                              isFollowing: $isFollowing,
                              onUserMove: userMoved,
                              keyHandler: { character, isRepeat in
                                  handleKey(character, isRepeat: isRepeat)
                              },
                              recenterToken: recenterToken)
            } else {
                readerBody
            }
        }
        .overlay(alignment: .top) { searchOverlay }
        .overlay(alignment: .topTrailing) { hintOverlay }
        .overlay { helpOverlay }
        .animation(.easeInOut(duration: 0.18), value: isSearching)
        .animation(.easeInOut(duration: 0.18), value: showHelp)
        .animation(.easeInOut(duration: 0.18), value: hint)
        .background(keyCommandLayer)
        .safeAreaInset(edge: .bottom) {
            if !isLoading && loadError == nil {
                ControlsBar(engine: engine,
                            rsvpEnabled: $appState.rsvpEnabled,
                            voiceIdentifier: voiceBinding,
                            speedMultiplier: speedBinding,
                            pdfDocument: pdfDocument,
                            onNavigate: userMoved)
            }
        }
        .navigationTitle(book.displayTitle)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.visible, for: .navigationBar)
        #endif
        .toolbar { readerToolbar }
        .task { await load() }
        .onChange(of: scenePhase, initial: true) { _, phase in
            engine.setActive(phase == .active)
        }
        .onDisappear {
            // OCR of a 900-page scan runs for minutes. Closing the reader has
            // to stop it, or it keeps a core busy for a book nobody is reading
            // — and reopening would start a *second* pass alongside the first.
            BookParseTasks.shared.cancel(id: book.id)
            engine.pause()
            engine.unload()
        }
    }

    // MARK: - Keyboard

    /// Zero-size, invisible, and never focusable — its only job is to register
    /// the bare-key shortcuts with SwiftUI so they work in the extracted-text
    /// reader and in RSVP as well as over a `PDFView`. Kept out of the
    /// accessibility tree; the visible controls carry the labels.
    ///
    /// This is the *same* table `ReaderPDFView` forwards to, and both routes
    /// land in `perform(_:)`. See the comment on `ReaderPDFView` for why the
    /// two can never both fire for one keystroke.
    ///
    /// Registration is per *character*, not per command: the grammar has counts
    /// and two-key sequences now, so a keystroke's meaning isn't known until
    /// `ReaderKeyInterpreter` has seen it. The whole layer disappears while the
    /// search field is up — typing must be typing.
    @ViewBuilder
    private var keyCommandLayer: some View {
        if !isSearching {
            ZStack {
                ForEach(shortcutCharacters, id: \.self) { character in
                    Button(ReaderKeyCommands.title(forShortcut: character)) {
                        _ = handleKey(character)
                    }
                    .keyboardShortcut(KeyEquivalent(character), modifiers: [])
                }
                Button("Cancel") {
                    _ = handleKey(ReaderKeyInterpreter.escape)
                }
                .keyboardShortcut(.escape, modifiers: [])
                // The one modifier shortcut that belongs to no control:
                // ⌘F is what every other app's reader answers to, and
                // `ReaderPDFView` lets ⌘-anything past, so registering it here
                // covers both routes. It is also what puts "Search" in the
                // iPad ⌘-hold discoverability HUD.
                Button("Search") { beginSearch() }
                    .keyboardShortcut("f", modifiers: .command)
            }
            .buttonStyle(.plain)
            .frame(width: 0, height: 0)
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    /// Which characters the SwiftUI layer claims.
    ///
    /// Over a `PDFView` it claims only the unconditionally-owned ones, because
    /// a `.keyboardShortcut` resolves *before* `keyDown` ever runs: registering
    /// all of `a`–`z` here would take the letters from `PDFView` for good and
    /// make `ReaderKeyInterpreter`'s dynamic ownership unreachable. Everywhere
    /// else there is no second route, so the mark letters have to be claimed up
    /// front. See `ReaderKeyCommands.pdfShortcutCharacters`.
    private var shortcutCharacters: [Character] {
        usesPDFPages ? ReaderKeyCommands.pdfShortcutCharacters : ReaderKeyCommands.shortcutCharacters
    }

    /// The single entry point for both key routes. Returns true when the
    /// character was consumed — which is what tells `ReaderPDFView` to keep it
    /// away from `PDFView`.
    private func handleKey(_ character: Character, isRepeat: Bool = false) -> Bool {
        guard !isLoading, loadError == nil, !isSearching else { return false }
        guard character == ReaderKeyInterpreter.escape || interpreter.owns(character) else {
            // A key the reader doesn't want still throws away a half-typed
            // command — vim does the same — but stays someone else's to handle.
            interpreter.reset()
            return false
        }

        let hadPending = interpreter.hasPendingInput
        switch interpreter.input(character) {
        case .perform(let action):
            // A held key still belongs to the reader — swallowing the repeat is
            // what stops it reaching `PDFView`'s page-down — but only the
            // cumulative commands actually run again. See
            // `ReaderKeyCommands.Command.allowsAutorepeat`.
            if isRepeat && !action.allowsAutorepeat { return true }
            perform(action)
            return true
        case .pending:
            return true
        case .cancelled(let byEscape):
            // Only Esc closes things. A sequence that went nowhere (`m]`, `gw`)
            // has already forgotten its operator; swallowing the key is all it
            // owes anyone, and it must not take the help overlay with it.
            guard byEscape else { return true }
            let dismissed = dismissOverlays()
            return hadPending || dismissed
        case .unhandled:
            return false
        }
    }

    private func perform(_ action: ReaderKeyInterpreter.Action) {
        guard !isLoading, loadError == nil else { return }
        switch action {
        case .command(let command, let count):
            perform(command, count: count)
        case .setMark(let letter):
            setMark(letter)
        case .jumpToMark(let letter):
            jumpToMark(letter)
        }
        if action.isRepeatable { lastMotion = action }
    }

    private func perform(_ command: ReaderKeyCommands.Command, count: Int) {
        // Any motion that isn't a search step invalidates where `n` resumes
        // from, so `n` after a manual jump searches from the new position.
        if !ReaderSearch.preservesCursor(command) { searchCursor = nil }

        switch command {
        case .playPause:
            engine.togglePlayPause()
        case .nextWord:
            engine.skipWord(count)
            userMoved()
        case .previousWord:
            engine.skipWord(-count)
            userMoved()
        case .nextSentence:
            engine.skipSentence(count)
            userMoved()
        case .previousSentence:
            engine.skipSentence(-count)
            userMoved()
        case .nextParagraph:
            engine.skipParagraph(count)
            userMoved()
        case .previousParagraph:
            engine.skipParagraph(-count)
            userMoved()
        case .nextChapter:
            engine.skipChapter(count)
            userMoved()
        case .previousChapter:
            engine.skipChapter(-count)
            userMoved()
        case .forwardSeconds:
            engine.skipSeconds(ReaderKeyCommands.skipInterval * Double(count))
            userMoved()
        case .backSeconds:
            engine.skipSeconds(-ReaderKeyCommands.skipInterval * Double(count))
            userMoved()
        case .paragraphStart:
            engine.jumpToParagraphStart()
            userMoved()
        case .paragraphEnd:
            engine.jumpToParagraphEnd()
            userMoved()
        case .bookStart:
            engine.jumpToBookStart()
            userMoved()
        case .bookEnd:
            engine.jumpToBookEnd()
            userMoved()
        case .speedUp:
            changeSpeed(byWPM: ReaderKeyCommands.speedStepWPM * Double(count))
        case .speedDown:
            changeSpeed(byWPM: -ReaderKeyCommands.speedStepWPM * Double(count))
        case .openSearch:
            beginSearch()
        case .searchNext:
            step(matches: count, forward: true)
        case .searchPrevious:
            step(matches: count, forward: false)
        case .recenter:
            recenter()
        case .repeatLast:
            if let lastMotion { perform(lastMotion) } else { flash("nothing to repeat") }
        case .toggleHelp:
            showHelp.toggle()
        }
    }

    /// The one funnel for "the user went somewhere by hand".
    ///
    /// Two things are true at every such point and nowhere else: follow-along
    /// should come back on, and `n` / `N` must forget the match they were
    /// stepping from — otherwise a search, a jump across the book and an `n`
    /// resume from a match the user left long ago. Every reader-controlled seek
    /// that isn't a search step goes through here: the key commands, the mark
    /// jump, tap-to-jump on both readers, and the controls bar's own
    /// navigation (`onNavigate`).
    private func userMoved() {
        isFollowing = true
        searchCursor = nil
    }

    /// `zz`. Follow-along is usually already on, so the token is what actually
    /// moves the viewport; turning following back on covers the case where the
    /// user had scrolled away.
    private func recenter() {
        isFollowing = true
        recenterToken &+= 1
    }

    /// Esc. Closes whatever is open, innermost first, and reports whether it
    /// found anything to close.
    @discardableResult
    private func dismissOverlays() -> Bool {
        if showHelp {
            showHelp = false
            return true
        }
        if isSearching {
            endSearch()
            return true
        }
        if hint != nil {
            hint = nil
            return true
        }
        return false
    }

    // MARK: - Marks

    private func setMark(_ letter: Character) {
        book.setMark(letter, offset: engine.currentOffset)
        do {
            try context.save()
        } catch {
            Self.logger.error("Couldn't save mark ‘\(String(letter), privacy: .public)’: \(error.localizedDescription, privacy: .public)")
        }
        flash("mark \(letter)")
    }

    private func jumpToMark(_ letter: Character) {
        guard let offset = book.offset(forMark: letter) else {
            flash("no mark \(letter)")
            return
        }
        engine.seek(toOffset: offset)
        userMoved()
    }

    // MARK: - Search

    private func beginSearch() {
        searchQuery = activeQuery
        isSearching = true
    }

    private func endSearch() {
        isSearching = false
    }

    private func submitSearch() {
        let query = searchQuery
        isSearching = false
        guard !query.isEmpty else { return }
        activeQuery = query
        searchCursor = nil
        // The first jump is to the match *at or after* where the head already
        // is, so searching for what is on screen doesn't move anywhere.
        jump(toMatchFrom: engine.currentOffset, forward: true)
    }

    private func step(matches count: Int, forward: Bool) {
        guard !activeQuery.isEmpty else {
            flash("no search")
            return
        }
        var wrapped = false
        for _ in 0..<max(1, count) {
            let origin = searchCursor ?? engine.currentOffset
            guard let match = jump(toMatchFrom: forward ? origin + 1 : origin, forward: forward) else { return }
            wrapped = wrapped || match.wrapped
        }
        if wrapped { flash("wrapped") }
    }

    @discardableResult
    private func jump(toMatchFrom offset: Int, forward: Bool) -> ReaderSearch.Match? {
        guard let text = content?.fullText as NSString? else { return nil }
        let match = forward
            ? ReaderSearch.firstMatch(of: activeQuery, in: text, atOrAfter: offset)
            : ReaderSearch.lastMatch(of: activeQuery, in: text, before: offset)
        guard let match else {
            flash("not found")
            return nil
        }
        searchCursor = match.range.location
        engine.seek(toOffset: match.range.location)
        isFollowing = true
        if match.wrapped { flash("wrapped") }
        return match
    }

    // MARK: - Overlays

    @ViewBuilder
    private var searchOverlay: some View {
        if isSearching, !isLoading, loadError == nil {
            ReaderSearchBar(query: $searchQuery,
                            onSubmit: submitSearch,
                            onCancel: endSearch)
        }
    }

    @ViewBuilder
    private var hintOverlay: some View {
        if let hint, !isSearching {
            ReaderHintPill(text: hint)
        }
    }

    @ViewBuilder
    private var helpOverlay: some View {
        if showHelp {
            ReaderHelpOverlay { showHelp = false }
        }
    }

    // MARK: - Toolbar (v1.5 §G6)

    /// The grammar and the search bar were both key-only, which on a phone
    /// means unreachable and on a Mac means undiscoverable. Nothing new is
    /// bound here — these are buttons onto commands that already exist, and no
    /// bare key is registered anywhere but `ReaderKeyCommands`.
    @ToolbarContentBuilder
    private var readerToolbar: some ToolbarContent {
        #if os(iOS)
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button {
                    beginSearch()
                } label: {
                    Label("Search in Book", systemImage: "magnifyingglass")
                }
                Button {
                    showHelp = true
                } label: {
                    Label("Keyboard Shortcuts", systemImage: "questionmark.circle")
                }
                if !usesPDFPages {
                    Divider()
                    richFormattingToggle
                }
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
            .disabled(isLoading || loadError != nil)
        }
        #else
        if !usesPDFPages {
            ToolbarItem {
                Menu {
                    richFormattingToggle
                } label: {
                    Label("Text options", systemImage: "textformat")
                }
                .help("Text options")
                .disabled(isLoading || loadError != nil)
            }
        }
        ToolbarItem {
            Button {
                showHelp.toggle()
            } label: {
                Label("Keyboard shortcuts", systemImage: "questionmark.circle")
            }
            .help("Keyboard shortcuts")
            .disabled(isLoading || loadError != nil)
        }
        #endif
    }

    /// Only offered for reflowed text: a PDF is shown as its own pages, which
    /// already carry the book's formatting (v1.6 §4).
    private var richFormattingToggle: some View {
        @Bindable var appState = appState
        return Toggle(isOn: $appState.richFormattingEnabled) {
            Label("Rich Formatting", systemImage: "bold.italic.underline")
        }
    }

    // MARK: - Per-book voice and speed (v1.5 §G3)

    /// Both bindings write three places at once: the reader's own state (so the
    /// controls track), the book (so reopening it sounds the same), and
    /// `AppState` (so the *next* book starts from the last thing chosen). The
    /// engine is told by `ControlsBar` — through `setVoice` / `setSpeed`, which
    /// is what re-keys the duration model.
    private var voiceBinding: Binding<String?> {
        Binding(get: { voiceIdentifier },
                set: { newValue in
                    voiceIdentifier = newValue
                    book.preferredVoiceIdentifier = newValue
                    appState.voiceIdentifier = newValue
                    schedulePreferenceSave()
                })
    }

    private var speedBinding: Binding<Double> {
        Binding(get: { speedMultiplier },
                set: { newValue in
                    let clamped = RateMapper.clampMultiplier(newValue)
                    speedMultiplier = clamped
                    book.preferredSpeedMultiplier = clamped
                    appState.speedMultiplier = clamped
                    schedulePreferenceSave()
                })
    }

    /// A slider drag writes the binding on every tick; one `save()` after the
    /// drag settles is enough, and the engine's own periodic persist would
    /// otherwise be the only thing writing them out.
    private func schedulePreferenceSave() {
        preferenceSaveToken &+= 1
        let token = preferenceSaveToken
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard preferenceSaveToken == token else { return }
            context.saveOrLog("saving this book's voice and speed")
        }
    }

    /// Shows `message` for a moment. The token guards against an older
    /// dismissal clearing a newer message.
    ///
    /// The pill itself is `accessibilityHidden` — a capsule that appears and
    /// vanishes in the corner is not something VoiceOver can usefully focus —
    /// so the message is spoken instead. "wrapped", "not found" and "mark a"
    /// are the *only* feedback those commands give; without this they are
    /// silent for anyone not looking at the screen.
    private func flash(_ message: String) {
        hint = message
        hintToken &+= 1
        let token = hintToken
        AccessibilityNotification.Announcement(message).post()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            if hintToken == token, hint == message { hint = nil }
        }
    }

    /// Speed keys go through exactly the path the slider uses: clamp in words
    /// per minute, store the multiplier on `AppState` (so the slider and the
    /// label track), then tell the engine.
    ///
    /// The engine part is debounced. `setSpeed` restarts the current utterance,
    /// which is why the slider only applies on release; holding `=` would
    /// otherwise restart speech ten times a second and never actually say
    /// anything. The label and the slider still track every keystroke.
    private func changeSpeed(byWPM delta: Double) {
        let current = RateMapper.wpm(for: speedMultiplier)
        let target = RateMapper.clampWPM(current + delta)
        let multiplier = RateMapper.multiplier(forWPM: target)
        guard abs(multiplier - speedMultiplier) > 0.0001 else { return }
        // Through the same binding the slider writes, so `=` and `-` record the
        // per-book override and the new global default exactly as a drag does.
        speedBinding.wrappedValue = multiplier

        speedApplyToken &+= 1
        let token = speedApplyToken
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(Self.speedApplyDelay * 1_000_000_000))
            guard speedApplyToken == token else { return }
            engine.setSpeed(speedMultiplier)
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
        let fileName = book.fileName
        let format = book.bookFormat
        let cached = ContentCache.load(id: id)

        do {
            // PDFs need the file itself either way, to render the pages.
            var url: URL?
            if cached == nil || format == .pdf {
                if cached == nil { loadingMessage = "Extracting text…" }
                do {
                    url = try await resolveFileURL(fileName: fileName)
                } catch {
                    // A PDF whose file is gone or still in the cloud is not a
                    // dead end when its text is already cached: fall back to
                    // the extracted-text reader instead of failing the open.
                    guard cached != nil else { throw error }
                    Self.logger.error("""
                        Falling back to the text reader for \(fileName, privacy: .public): \
                        \(error.localizedDescription, privacy: .public)
                        """)
                    url = nil
                }
            }

            let loaded: BookContent
            if let cached {
                loaded = cached
            } else {
                guard let url else { throw FileStore.StoreError.notDownloaded(fileName) }
                // A book whose cache is stale (or that arrived from another
                // device) re-parses here, and for an image-only PDF that means
                // re-running OCR — slow enough that the loading view has to
                // report it, exactly as the importer does.
                //
                // The task is registered by book id: a reader reopened while
                // the previous pass is still finishing joins that one instead
                // of starting a rival.
                let parsed = try await BookParseTasks.shared.parse(id: id) {
                    Task.detached(priority: .userInitiated) {
                        try BookParsers.parse(url: url, format: format) { page, pageCount in
                            Task { @MainActor in
                                loadingMessage = OCRExtractor.progressMessage(page: page, of: pageCount)
                            }
                        }
                    }
                }
                // A cancelled parse is a partial one — an OCR pass stopped
                // halfway has real text for the pages it reached and nothing
                // for the rest. Caching that would make the truncation
                // permanent.
                try Task.checkCancellation()
                if !ContentCache.save(parsed.content, id: id) {
                    Self.logger.error("Couldn't cache parsed content for \(fileName, privacy: .public)")
                }
                loaded = parsed.content
            }

            if format == .pdf, let url {
                pdfDocument = PDFDocument(url: url)
                if pdfDocument == nil {
                    // Renderable pages are optional; `usesPDFPages` already
                    // falls back to the text reader.
                    Self.logger.error("PDFKit couldn't open \(fileName, privacy: .public); using the text reader")
                }
            }
            apply(loaded)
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
            return try await FileStore.shared.waitForDownload(fileName: fileName) { waited in
                guard waited >= 3 else { return }
                loadingMessage = "Downloading from iCloud… \(Int(waited.rounded()))s"
            }
        case .missing:
            throw FileStore.StoreError.notDownloaded(fileName)
        }
    }

    private func apply(_ loaded: BookContent) {
        content = loaded
        paragraphTexts = loaded.paragraphs.map { loaded.paragraphText($0) }
        if book.totalLength != loaded.utf16Length { book.totalLength = loaded.utf16Length }
        // A voice can be uninstalled, or arrive in a synced preference from a
        // device that has it. The engine falls back to the system voice; the
        // stored preference has to follow, or the picker keeps showing a voice
        // nobody can hear and the per-voice calibration is filed under its key
        // (D12). Hopped off this call so it isn't a state write inside `load`.
        let preferences = appState
        let openedBook = book
        engine.onVoiceUnavailable = { identifier in
            Task { @MainActor in
                Self.logger.notice("Clearing the stored voice \(identifier, privacy: .public): not installed.")
                preferences.voiceIdentifier = nil
                // A per-book override for a voice this device doesn't have is
                // the same lie in a second place, so it goes too (v1.5 §G3).
                if openedBook.preferredVoiceIdentifier == identifier {
                    openedBook.preferredVoiceIdentifier = nil
                }
                voiceIdentifier = nil
            }
        }
        // The book's own voice and speed when it has them, the global defaults
        // otherwise. Everything downstream — the engine, the duration model,
        // the calibration table — is told through the ordinary load path, so a
        // per-book speed is keyed and cached exactly like a global one.
        voiceIdentifier = book.preferredVoiceIdentifier ?? appState.voiceIdentifier
        speedMultiplier = book.speedMultiplier(default: appState.speedMultiplier)
        engine.load(content: loaded,
                    book: book,
                    modelContext: context,
                    startOffset: book.currentOffset,
                    multiplier: speedMultiplier,
                    voiceIdentifier: voiceIdentifier)
        if book.totalWords != engine.totalWords { book.totalWords = engine.totalWords }
        book.lastReadAt = Date()
        do {
            try context.save()
        } catch {
            Self.logger.error("Couldn't save book metadata on open: \(error.localizedDescription, privacy: .public)")
        }
        isLoading = false
    }

    // MARK: - Reader (extracted text: EPUBs, and PDFs whose pages can't load)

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
                                          styles: appState.richFormattingEnabled ? paragraph.styles : [],
                                          onTap: { fraction, play in
                                              jump(to: paragraph, fraction: fraction, play: play)
                                          },
                                          onHeightChange: { height in
                                              noteParagraphHeight(height, at: paragraph.index)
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
                .onGeometryChange(for: Double.self) { proxy in
                    proxy.size.height
                } action: { height in
                    viewportHeight = height
                }
                .onChange(of: engine.currentParagraphIndex, initial: false) { _, newIndex in
                    guard isFollowing else { return }
                    withAnimation(.easeInOut(duration: 0.28)) {
                        proxy.scrollTo(newIndex, anchor: followAnchor(bucket: followBucket))
                    }
                }
                .onChange(of: followBucket, initial: false) { _, bucket in
                    // A paragraph taller than the viewport only fires the
                    // paragraph-change scroll once, at its top, and the
                    // highlight then walks off the bottom for the next few
                    // screens. Stepping the anchor keeps it in sight without
                    // scrolling on every word.
                    guard isFollowing, bucket != nil else { return }
                    withAnimation(.easeInOut(duration: 0.28)) {
                        proxy.scrollTo(engine.currentParagraphIndex, anchor: followAnchor(bucket: bucket))
                    }
                }
                .onChange(of: isFollowing, initial: false) { _, following in
                    guard following else { return }
                    withAnimation(.easeInOut(duration: 0.28)) {
                        proxy.scrollTo(engine.currentParagraphIndex, anchor: followAnchor(bucket: followBucket))
                    }
                }
                .onChange(of: recenterToken, initial: false) { _, _ in
                    // `zz` when following was already on: no state changed
                    // above, so the scroll has to be driven from the token. It
                    // re-centres on the *word*, which inside a tall paragraph
                    // is not the middle of the paragraph.
                    withAnimation(.easeInOut(duration: 0.28)) {
                        proxy.scrollTo(engine.currentParagraphIndex, anchor: followAnchor(bucket: followBucket))
                    }
                }
                .onAppear {
                    proxy.scrollTo(engine.currentParagraphIndex, anchor: followAnchor(bucket: followBucket))
                }
                .overlay(alignment: .bottom) {
                    resumeFollowingPill
                }
            }
        }
    }

    @ViewBuilder
    private var resumeFollowingPill: some View {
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

    /// How far through the current paragraph the spoken word is, 0…1.
    private var paragraphFraction: Double? {
        guard let content,
              content.paragraphs.indices.contains(engine.currentParagraphIndex),
              let word = engine.currentWordRange else { return nil }
        let paragraph = content.paragraphs[engine.currentParagraphIndex]
        guard paragraph.length > 0 else { return nil }
        let through = Double(word.location - paragraph.location) / Double(paragraph.length)
        return min(1, max(0, through))
    }

    /// The scroll anchor follow-along should use, bucketed into elevenths so a
    /// long paragraph scrolls a step at a time instead of on every word.
    ///
    /// `nil` for the ordinary case — a paragraph that fits on screen is
    /// centred, as it always was. Only a paragraph taller than the viewport
    /// needs the word's position inside it to matter, and then the anchor is
    /// proportional: the word a third of the way down the paragraph sits a
    /// third of the way down the viewport, and reaching the end of a
    /// three-screen paragraph doesn't leave the highlight off the bottom.
    private var followBucket: Int? {
        guard viewportHeight > 0,
              let height = paragraphHeights[engine.currentParagraphIndex],
              height > viewportHeight,
              let fraction = paragraphFraction else { return nil }
        return min(10, max(0, Int(fraction * 10)))
    }

    private func followAnchor(bucket: Int?) -> UnitPoint {
        guard let bucket else { return .center }
        return UnitPoint(x: 0.5, y: Double(bucket) / 10)
    }

    private func noteParagraphHeight(_ height: Double, at index: Int) {
        // Every visible paragraph reports its height, and each recorded one is
        // a `@State` write and so a body evaluation. Only the neighbourhood of
        // the head can ever be asked about, so only it is kept — scrolling
        // through a long book must not cost a re-render per paragraph.
        guard abs(index - engine.currentParagraphIndex) <= 2 else { return }
        guard paragraphHeights[index] != height else { return }
        paragraphHeights[index] = height
        // The dictionary only exists to answer a question about the paragraph
        // being read, so it never has to remember more than its neighbourhood.
        if paragraphHeights.count > 64 {
            let current = engine.currentParagraphIndex
            paragraphHeights = paragraphHeights.filter { abs($0.key - current) <= 16 }
        }
    }

    private func paragraphText(_ paragraph: Paragraph) -> String {
        paragraphTexts.indices.contains(paragraph.index)
            ? paragraphTexts[paragraph.index]
            : (content?.paragraphText(paragraph) ?? "")
    }

    /// Tap-to-jump: geometric approximation inside the paragraph, snapped to
    /// the nearest word start.
    ///
    /// `play` comes from a double tap and always starts playback, even from
    /// paused — "read from here" is the whole point of double-tapping a word.
    /// A single tap only moves the cursor and leaves the transport alone.
    private func jump(to paragraph: Paragraph, fraction: Double, play: Bool) {
        let approximate = paragraph.location + Int(fraction * Double(paragraph.length))
        if play {
            engine.play(from: approximate)
        } else {
            engine.seek(toOffset: approximate)
        }
        userMoved()
    }
}

/// The one in-flight parse per book.
///
/// `Task.detached` is deliberately *not* a child of the `.task` that starts it,
/// which is the whole point (SwiftUI cancels that one on every transient
/// disappearance) and also the whole problem: nothing was left holding the
/// handle, so closing a reader mid-OCR left the pass running and reopening
/// started a second one beside it. Registering by book id fixes both — a
/// reopened reader joins the pass already running, and `cancel(id:)` on
/// disappear actually stops it.
///
/// Cancellation is cooperative: the parsers check `Task.isCancelled`, and the
/// caller refuses to cache whatever a cancelled pass returned.
final class BookParseTasks {
    static let shared = BookParseTasks()

    private let lock = NSLock()
    private var tasks: [UUID: (token: Int, task: Task<ParsedBook, Error>)] = [:]
    private var nextToken = 0

    private init() {}

    /// Awaits the parse registered for `id`, starting one with `make` if there
    /// isn't one already.
    func parse(id: UUID, make: () -> Task<ParsedBook, Error>) async throws -> ParsedBook {
        let entry: (token: Int, task: Task<ParsedBook, Error>) = {
            lock.lock()
            defer { lock.unlock() }
            if let existing = tasks[id] { return existing }
            nextToken &+= 1
            let started = (token: nextToken, task: make())
            tasks[id] = started
            return started
        }()

        defer { forget(id: id, token: entry.token) }
        return try await entry.task.value
    }

    func cancel(id: UUID) {
        lock.lock()
        let entry = tasks.removeValue(forKey: id)
        lock.unlock()
        entry?.task.cancel()
    }

    private func forget(id: UUID, token: Int) {
        lock.lock()
        if tasks[id]?.token == token { tasks[id] = nil }
        lock.unlock()
    }
}

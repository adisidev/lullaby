import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @Environment(\.modelContext) private var context
    @Environment(AppState.self) private var appState

    @Query private var books: [Book]
    @Query(sort: [SortDescriptor(\Folder.name)]) private var folders: [Folder]

    @State private var selection: LibrarySelection? = .allBooks
    @State private var path: [Book] = []
    /// The app-level importer, shared with `onOpenURL` so a book handed to the
    /// app from outside gets the same progress banner and failure alert as one
    /// picked from the toolbar.
    @Environment(ImportController.self) private var importer
    @State private var showFileImporter = false
    @State private var showSettings = false
    @State private var showStats = false
    @State private var renamingBook: Book?
    @State private var renameText = ""
    @State private var renamingFolder: Folder?
    @State private var folderRenameText = ""
    @State private var isDropTargeted = false
    @State private var deletingBook: Book?
    /// The `.searchable` field over the grid (v1.5 §G4).
    @State private var search = ""

    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 220), spacing: 18)]

    var body: some View {
        @Bindable var importer = importer
        NavigationSplitView {
            FolderSidebar(selection: $selection)
                #if os(macOS)
                .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 320)
                #endif
        } detail: {
            NavigationStack(path: $path) {
                detailContent
                    .navigationDestination(for: Book.self) { book in
                        ReaderView(book: book)
                    }
            }
        }
        .fileImporter(isPresented: $showFileImporter,
                      allowedContentTypes: BookFormat.importableContentTypes,
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                Task { await importer.importFiles(urls, into: currentFolder, context: context) }
            case .failure(let error):
                importer.failures = [.init(fileName: "Import", message: error.localizedDescription)]
                importer.showFailures = true
            }
        }
        .alert("Some files couldn't be imported",
               isPresented: $importer.showFailures) {
            Button("OK", role: .cancel) { importer.failures = [] }
        } message: {
            Text(importer.failures.map { "\($0.fileName): \($0.message)" }.joined(separator: "\n\n"))
        }
        // Deleting a book destroys its file, its reading position and its
        // marks, and there is no undo — so it asks first.
        .alert("Delete “\(deletingBook?.displayTitle ?? "")”?",
               isPresented: Binding(get: { deletingBook != nil },
                                    set: { if !$0 { deletingBook = nil } })) {
            Button("Cancel", role: .cancel) { deletingBook = nil }
            Button("Delete", role: .destructive) {
                if let book = deletingBook { importer.delete(book, context: context) }
                deletingBook = nil
            }
        } message: {
            Text(FileStore.shared.isUsingiCloud
                 ? "Removes the book and its file from all your devices. Your place in it is lost."
                 : "Removes the book and its file from this device. Your place in it is lost.")
        }
        .alert("Rename Book", isPresented: Binding(get: { renamingBook != nil },
                                                   set: { if !$0 { renamingBook = nil } })) {
            TextField("Title", text: $renameText)
            Button("Cancel", role: .cancel) { renamingBook = nil }
            Button("Rename") {
                if let book = renamingBook, !renameText.isBlank {
                    book.title = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                    context.saveOrLog("renaming a book")
                }
                renamingBook = nil
            }
        }
        .alert("Rename Folder", isPresented: Binding(get: { renamingFolder != nil },
                                                    set: { if !$0 { renamingFolder = nil } })) {
            TextField("Name", text: $folderRenameText)
            Button("Cancel", role: .cancel) { renamingFolder = nil }
            Button("Rename") {
                if let folder = renamingFolder {
                    FolderActions.rename(folder, to: folderRenameText, context: context)
                }
                renamingFolder = nil
            }
        }
        #if os(iOS)
        .sheet(isPresented: $showSettings) {
            NavigationStack { SettingsView() }
                // A sheet is its own presentation: the host below is behind it,
                // and its banner would time out unseen. The host is drop-in
                // over shared state, so one per sheet is the whole fix.
                .overlay(alignment: .top) { AchievementBannerHost() }
        }
        #endif
        // Statistics is a sheet on both platforms (v1.4 §3); Settings stays
        // where each platform already put it.
        .sheet(isPresented: $showStats) {
            NavigationStack { StatsView() }
                #if os(macOS)
                .frame(minWidth: 560, idealWidth: 620, minHeight: 620, idealHeight: 720)
                #endif
                .overlay(alignment: .top) { AchievementBannerHost() }
        }
        // Above everything, including a pushed reader.
        .overlay(alignment: .top) { AchievementBannerHost() }
    }

    // MARK: - Detail

    @ViewBuilder
    private var detailContent: some View {
        Group {
            if isSearching && visibleBooks.isEmpty {
                ContentUnavailableView.search(text: search)
            } else if isEmpty {
                emptyState
            } else {
                grid
            }
        }
        .navigationTitle(navigationTitle)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .searchable(text: $search, prompt: "Search by title or author")
        .toolbar { toolbarContent }
        .overlay(alignment: .bottom) { importBanner }
        // Everything dropped goes to the importer, including files that aren't
        // books: it counts them and says so afterwards. Filtering here made
        // them vanish with no explanation.
        .dropDestination(for: URL.self) { urls, _ in
            guard !urls.isEmpty else { return false }
            Task { await importer.importFiles(urls, into: currentFolder, context: context) }
            return true
        } isTargeted: { isDropTargeted = $0 }
        // Books deleted on another device leave their extracted text behind;
        // nothing local ever ran `remove(id:)` for them.
        .task(id: books.count) {
            let live = Set(books.map(\.id))
            await Task.detached(priority: .utility) {
                ContentCache.sweep(keeping: live)
                // Measured durations are keyed by the same book id and go the
                // same way when the book does.
                DurationCache.sweep(keeping: live)
            }.value
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
    }

    /// "All Books" is a shelf of folders over a shelf of loose books (v1.3
    /// §4); a selected folder is just its own books, as before.
    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 18) {
                if showsFolderSection {
                    Section {
                        ForEach(folders) { folder in
                            folderCell(folder)
                        }
                    } header: {
                        sectionHeader("Folders")
                    }
                }

                Section {
                    ForEach(visibleBooks) { book in
                        bookCell(book)
                    }
                } header: {
                    if showsFolderSection && !visibleBooks.isEmpty {
                        sectionHeader("Books")
                    }
                }
            }
            .padding(18)
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        HStack {
            Text(title)
                .font(.headline)
            Spacer()
        }
        .padding(.top, 4)
        .padding(.bottom, 2)
    }

    private func bookCell(_ book: Book) -> some View {
        NavigationLink(value: book) {
            BookCard(book: book, speedMultiplier: appState.speedMultiplier)
        }
        .buttonStyle(.plain)
        .contextMenu { contextMenu(for: book) }
    }

    /// Tapping a folder card is the same navigation the sidebar performs — it
    /// drives the one `selection` both of them read.
    private func folderCell(_ folder: Folder) -> some View {
        Button {
            selection = .folder(folder.persistentModelID)
        } label: {
            FolderCard(folder: folder, speedMultiplier: appState.speedMultiplier)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Rename…") {
                folderRenameText = folder.name
                renamingFolder = folder
            }
            Divider()
            Button("Delete Folder", role: .destructive) {
                FolderActions.delete(folder, context: context, selection: &selection)
            }
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No books yet", systemImage: "books.vertical")
        } description: {
            Text("Import a PDF or EPUB to start listening.\nYou can also drag files straight into this window.")
        } actions: {
            Button("Import…") { showFileImporter = true }
                .buttonStyle(.borderedProminent)
        }
    }

    @ViewBuilder
    private var importBanner: some View {
        if importer.isImporting {
            banner {
                ProgressView()
                    .controlSize(.small)
                Text(importer.progressText)
                    .font(.callout)
                    .lineLimit(1)
            }
        } else if let summary = importer.summaryText {
            // Duplicates and non-book files are invisible otherwise: nothing
            // appears in the grid and no alert fires.
            banner {
                Text(summary)
                    .font(.callout)
                    .lineLimit(2)
            }
        }
    }

    private func banner<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 10) { content() }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
            .shadow(radius: 6, y: 2)
            .padding(.bottom, 16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            sortMenu
        }
        ToolbarItem(placement: .primaryAction) {
            Button {
                showFileImporter = true
            } label: {
                Label("Import", systemImage: "plus")
            }
            .help("Import PDFs or EPUBs")
        }
        ToolbarItem(placement: .primaryAction) {
            Button {
                showStats = true
            } label: {
                Label("Statistics", systemImage: "chart.bar")
            }
            .help("Listening statistics and achievements")
        }
        #if os(iOS)
        ToolbarItem(placement: .topBarLeading) {
            Button {
                showSettings = true
            } label: {
                Label("Settings", systemImage: "gearshape")
            }
        }
        #endif
    }

    /// Sort order (v1.5 §G4). A `Picker` rather than a row of buttons so the
    /// current choice is ticked on both platforms without any state of its own.
    private var sortMenu: some View {
        @Bindable var appState = appState
        return Menu {
            Picker("Sort By", selection: $appState.librarySort) {
                ForEach(LibrarySort.allCases) { order in
                    Label(order.label, systemImage: order.systemImage).tag(order)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label("Sort", systemImage: "arrow.up.arrow.down")
        }
        .help("Sort the library")
        .accessibilityLabel("Sort")
        .accessibilityValue(appState.librarySort.label)
    }

    @ViewBuilder
    private func contextMenu(for book: Book) -> some View {
        Button("Rename…") {
            renameText = book.title
            renamingBook = book
        }
        Menu("Move to Folder") {
            Button("None") {
                book.folder = nil
                context.saveOrLog("unfiling a book")
            }
            if !folders.isEmpty { Divider() }
            ForEach(folders) { folder in
                Button(folder.displayName) {
                    book.folder = folder
                    context.saveOrLog("moving a book to a folder")
                }
            }
        }
        Divider()
        Button("Delete", role: .destructive) {
            deletingBook = book
        }
    }

    // MARK: - Data

    private var currentFolder: Folder? {
        guard case .folder(let id) = selection else { return nil }
        return folders.first { $0.persistentModelID == id }
    }

    private var isAllBooks: Bool {
        if case .folder = selection { return false }
        return true
    }

    /// Folders are a way of *browsing*; a search is a way of not browsing, so
    /// the folder shelf steps out of the way while one is running.
    private var showsFolderSection: Bool { isAllBooks && !folders.isEmpty && !isSearching }

    private var isSearching: Bool {
        !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The grid's books. In a folder: that folder's books. In "All Books":
    /// only the *loose* ones — books that live in a folder are reached through
    /// their folder card, exactly as in Books (v1.3 §4).
    ///
    /// A search in "All Books" looks through the whole library instead,
    /// folders included: a book you are searching for is one you can't see, and
    /// that is exactly the book filed away somewhere.
    private var visibleBooks: [Book] {
        let scoped: [Book]
        switch selection {
        case .folder(let id):
            scoped = books.filter { $0.folder?.persistentModelID == id }
        default:
            scoped = isSearching ? books : books.filter { $0.folder == nil }
        }
        return appState.librarySort.apply(to: LibraryFilter.apply(scoped, query: search))
    }

    /// The "no books yet" state must not appear just because every book has
    /// been filed away: with folders on screen there is something to show.
    private var isEmpty: Bool { visibleBooks.isEmpty && !showsFolderSection }

    private var navigationTitle: String {
        switch selection {
        case .folder:
            return currentFolder?.displayName ?? "Folder"
        default:
            return "All Books"
        }
    }
}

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
    @State private var importer = ImportController()
    @State private var showFileImporter = false
    @State private var showSettings = false
    @State private var renamingBook: Book?
    @State private var renameText = ""
    @State private var isDropTargeted = false

    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 220), spacing: 18)]

    var body: some View {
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
        .alert("Rename Book", isPresented: Binding(get: { renamingBook != nil },
                                                   set: { if !$0 { renamingBook = nil } })) {
            TextField("Title", text: $renameText)
            Button("Cancel", role: .cancel) { renamingBook = nil }
            Button("Rename") {
                if let book = renamingBook, !renameText.isBlank {
                    book.title = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                    try? context.save()
                }
                renamingBook = nil
            }
        }
        #if os(iOS)
        .sheet(isPresented: $showSettings) {
            NavigationStack { SettingsView() }
        }
        #endif
    }

    // MARK: - Detail

    @ViewBuilder
    private var detailContent: some View {
        Group {
            if visibleBooks.isEmpty {
                emptyState
            } else {
                grid
            }
        }
        .navigationTitle(navigationTitle)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar { toolbarContent }
        .overlay(alignment: .bottom) { importBanner }
        .dropDestination(for: URL.self) { urls, _ in
            let supported = urls.filter { BookFormat.from(url: $0) != nil }
            guard !supported.isEmpty else { return false }
            Task { await importer.importFiles(supported, into: currentFolder, context: context) }
            return true
        } isTargeted: { isDropTargeted = $0 }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 18) {
                ForEach(visibleBooks) { book in
                    NavigationLink(value: book) {
                        BookCard(book: book, speedMultiplier: appState.speedMultiplier)
                    }
                    .buttonStyle(.plain)
                    .contextMenu { contextMenu(for: book) }
                }
            }
            .padding(18)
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
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(importer.progressText)
                    .font(.callout)
                    .lineLimit(1)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
            .shadow(radius: 6, y: 2)
            .padding(.bottom, 16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button {
                showFileImporter = true
            } label: {
                Label("Import", systemImage: "plus")
            }
            .help("Import PDFs or EPUBs")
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

    @ViewBuilder
    private func contextMenu(for book: Book) -> some View {
        Button("Rename…") {
            renameText = book.title
            renamingBook = book
        }
        Menu("Move to Folder") {
            Button("None") {
                book.folder = nil
                try? context.save()
            }
            if !folders.isEmpty { Divider() }
            ForEach(folders) { folder in
                Button(folder.displayName) {
                    book.folder = folder
                    try? context.save()
                }
            }
        }
        Divider()
        Button("Delete", role: .destructive) {
            importer.delete(book, context: context)
        }
    }

    // MARK: - Data

    private var currentFolder: Folder? {
        guard case .folder(let id) = selection else { return nil }
        return folders.first { $0.persistentModelID == id }
    }

    private var visibleBooks: [Book] {
        let filtered: [Book]
        switch selection {
        case .folder(let id):
            filtered = books.filter { $0.folder?.persistentModelID == id }
        default:
            filtered = books
        }
        return filtered.sorted { lhs, rhs in
            let left = lhs.lastReadAt ?? lhs.addedAt
            let right = rhs.lastReadAt ?? rhs.addedAt
            if left == right { return lhs.displayTitle < rhs.displayTitle }
            return left > right
        }
    }

    private var navigationTitle: String {
        switch selection {
        case .folder:
            return currentFolder?.displayName ?? "Folder"
        default:
            return "All Books"
        }
    }
}

import SwiftData
import SwiftUI

enum LibrarySelection: Hashable {
    case allBooks
    case folder(PersistentIdentifier)
}

/// Flat list of folders (no nesting in v1) plus "All Books".
struct FolderSidebar: View {
    @Binding var selection: LibrarySelection?
    @Environment(\.modelContext) private var context
    @Query(sort: [SortDescriptor(\Folder.name)]) private var folders: [Folder]
    @Query private var books: [Book]

    @State private var newFolderName = ""
    @State private var isAddingFolder = false
    @State private var renaming: Folder?
    @State private var renameText = ""
    @FocusState private var newFolderFocused: Bool

    var body: some View {
        List(selection: $selection) {
            Section {
                Label {
                    HStack {
                        Text("All Books")
                        Spacer()
                        Text("\(books.count)")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                } icon: {
                    Image(systemName: "books.vertical")
                }
                .tag(LibrarySelection.allBooks)
            }

            Section("Folders") {
                ForEach(folders) { folder in
                    Label {
                        HStack {
                            Text(folder.displayName)
                            Spacer()
                            Text("\(folder.bookCount)")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    } icon: {
                        Image(systemName: "folder")
                    }
                    .tag(LibrarySelection.folder(folder.persistentModelID))
                    .contextMenu {
                        Button("Rename…") {
                            renameText = folder.name
                            renaming = folder
                        }
                        Button("Delete Folder", role: .destructive) {
                            delete(folder)
                        }
                    }
                }
                .onDelete { indexSet in
                    for index in indexSet where folders.indices.contains(index) {
                        delete(folders[index])
                    }
                }

                if isAddingFolder {
                    TextField("Folder name", text: $newFolderName)
                        .focused($newFolderFocused)
                        .onSubmit(commitNewFolder)
                        .submitLabel(.done)
                } else {
                    Button {
                        isAddingFolder = true
                        newFolderFocused = true
                    } label: {
                        Label("New Folder", systemImage: "folder.badge.plus")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Lullaby")
        .alert("Rename Folder", isPresented: Binding(get: { renaming != nil },
                                                     set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renameText)
            Button("Cancel", role: .cancel) { renaming = nil }
            Button("Rename") {
                if let folder = renaming, !renameText.isBlank {
                    folder.name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                    try? context.save()
                }
                renaming = nil
            }
        }
    }

    private func commitNewFolder() {
        let trimmed = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            context.insert(Folder(name: trimmed))
            try? context.save()
        }
        newFolderName = ""
        isAddingFolder = false
    }

    private func delete(_ folder: Folder) {
        // Books survive their folder; they just become unfiled.
        folder.books?.forEach { $0.folder = nil }
        if selection == .folder(folder.persistentModelID) {
            selection = .allBooks
        }
        context.delete(folder)
        try? context.save()
    }
}

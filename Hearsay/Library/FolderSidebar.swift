import SwiftData
import SwiftUI

enum LibrarySelection: Hashable {
    case allBooks
    case folder(PersistentIdentifier)
}

/// Folder management, in one place: the sidebar and the folder cards in the
/// grid (v1.3 §4) are two front ends onto the same two operations, and
/// "deleting a folder keeps its books" must mean the same thing in both.
enum FolderActions {
    static func rename(_ folder: Folder, to name: String, context: ModelContext) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        folder.name = trimmed
        context.saveOrLog("renaming a folder")
    }

    /// Books survive their folder; they just become unfiled.
    static func delete(_ folder: Folder, context: ModelContext, selection: inout LibrarySelection?) {
        folder.books?.forEach { $0.folder = nil }
        if selection == .folder(folder.persistentModelID) {
            selection = .allBooks
        }
        context.delete(folder)
        context.saveOrLog("deleting a folder")
    }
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
        .navigationTitle("hearsay")
        .alert("Rename Folder", isPresented: Binding(get: { renaming != nil },
                                                     set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renameText)
            Button("Cancel", role: .cancel) { renaming = nil }
            Button("Rename") {
                if let folder = renaming {
                    FolderActions.rename(folder, to: renameText, context: context)
                }
                renaming = nil
            }
        }
    }

    private func commitNewFolder() {
        let trimmed = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            context.insert(Folder(name: trimmed))
            context.saveOrLog("creating a folder")
        }
        newFolderName = ""
        isAddingFolder = false
    }

    private func delete(_ folder: Folder) {
        FolderActions.delete(folder, context: context, selection: &selection)
    }
}

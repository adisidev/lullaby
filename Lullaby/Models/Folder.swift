import Foundation
import SwiftData

/// A flat (non-nested) library folder.
@Model
final class Folder {
    var name: String = ""
    var createdAt: Date = Date()
    @Relationship(inverse: \Book.folder) var books: [Book]? = []

    init(name: String = "", createdAt: Date = Date()) {
        self.name = name
        self.createdAt = createdAt
    }
}

extension Folder {
    var bookCount: Int { books?.count ?? 0 }

    var displayName: String { name.isBlank ? "Untitled Folder" : name }
}

import Foundation
import SwiftData
import Testing
@testable import ToWatchCore

// What Erase All Data relies on.

@Test func erasingAFolderKeepsTheFolderAndWhatLinksPointTo() throws {
    let manager = FileManager.default
    let root = URL.temporaryDirectory.appending(path: "erase-\(UUID().uuidString)")
    defer { try? manager.removeItem(at: root) }
    let folder = root.appending(path: "Support"), outside = root.appending(path: "Outside")
    try manager.createDirectory(at: folder.appending(path: "Library Copies"), withIntermediateDirectories: true)
    try manager.createDirectory(at: outside, withIntermediateDirectories: true)
    for file in [folder.appending(path: "ToWatchDB.store"), folder.appending(path: ".hidden"),
                 folder.appending(path: "Library Copies/Library.json"), outside.appending(path: "Kept")] {
        try Data("x".utf8).write(to: file)
    }
    try manager.createSymbolicLink(at: folder.appending(path: "Link"), withDestinationURL: outside)

    #expect(StoredFiles.eraseContents(of: [folder, root.appending(path: "Missing")]).isEmpty)
    #expect(try manager.contentsOfDirectory(atPath: folder.path) == ["Link"])
    #expect(manager.fileExists(atPath: outside.appending(path: "Kept").path))
}

@Test func erasingReportsWhatStays() throws {
    let manager = FileManager.default
    let folder = URL.temporaryDirectory.appending(path: "erase-\(UUID().uuidString)")
    try manager.createDirectory(at: folder, withIntermediateDirectories: true)
    defer {
        try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try? manager.removeItem(at: folder)
    }
    try Data("x".utf8).write(to: folder.appending(path: "Stuck"))
    try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
    #expect(StoredFiles.eraseContents(of: [folder]).map(\.lastPathComponent) == ["Stuck"])
}

/// Doesn't wait anywhere while the library is closed: the flag is shared with the other tests, on the same actor.
@MainActor
@Test func nothingIsSavedOnceTheLibraryIsClosed() throws {
    let container = try ModelContainer(for: ToWatchSchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    container.mainContext.autosaveEnabled = false
    let library = LibraryService(context: container.mainContext, client: nil)
    LibraryService.isClosed = true
    defer { LibraryService.isClosed = false }
    var backup = LibraryBackup()
    backup.tags = [.init(uuid: UUID(), name: "Rewatch", colorName: "red", createdAt: .now)]
    #expect(throws: LibraryService.Closed.self) { try library.importBackup(backup) }
    container.mainContext.insert(Movie(tmdbID: 1, title: "Arrival"))
    #expect(!library.save())
    #expect(!container.mainContext.hasChanges)
    #expect(try ModelContext(container).fetchCount(FetchDescriptor<MediaTag>()) == 0)
    #expect(try ModelContext(container).fetchCount(FetchDescriptor<Movie>()) == 0)
}

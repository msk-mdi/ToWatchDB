import Foundation

/// Deletes the files the app stored, for Erase All Data.
public enum StoredFiles {
    /// Deletes everything in `folders`, keeping the folders themselves: the system made them, and expects them.
    /// Links stay too: they hold nothing, and macOS puts some in a sandboxed app's folders. Returns what's still there.
    public static func eraseContents(of folders: [URL]) -> [URL] {
        folders.flatMap { folder in
            do {
                let items = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isSymbolicLinkKey])
                return erase(items.filter { (try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true })
            } catch CocoaError.fileReadNoSuchFile {
                return []
            } catch {
                Log.library.error("Couldn't list a folder to erase: \(error.localizedDescription, privacy: .public)")
                return [folder]
            }
        }
    }

    /// Deletes `items`. Returns the ones still there.
    public static func erase(_ items: [URL]) -> [URL] {
        items.filter { item in
            do {
                try FileManager.default.removeItem(at: item)
                return false
            } catch CocoaError.fileNoSuchFile {
                return false
            } catch {
                Log.library.error("Couldn't erase \(item.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return true
            }
        }
    }
}

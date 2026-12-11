import Foundation

/// Which files appeared or changed since a chat was opened, for the dots in the Files panel.
///
/// The project's file list is saved when the chat is created. Comparing against that list (rather than creation
/// dates) matters: Claude, Codex and most editors save by replacing the file, which gives an edited file a new
/// creation date.
enum ChatFiles {
    enum Mark: Equatable { case new, changed }

    /// Dependencies, VCS data and build caches: thousands of files nobody is looking for.
    private static let skipped: Set<String> = [".git", "node_modules", ".build", "DerivedData", "Pods", ".next",
                                               ".venv", "venv", "__pycache__", "target", "vendor", ".DS_Store"]
    /// Bigger folders (a home directory, say) are not tracked: a partial list would mark old files as new.
    static let limit = 30_000

    private static let queue = DispatchQueue(label: "dev.projectn.chat-files", qos: .userInitiated)
    private static var dir: URL { AppHome.root.appendingPathComponent("chat-files") }
    private static func file(_ chat: UUID) -> URL { dir.appendingPathComponent("\(chat.uuidString).json") }

    /// When a file was created and last modified.
    struct Stamp: Equatable {
        var created: Date
        var modified: Date
    }

    /// Relative path → dates of every file under `root`; nil when there are more than `limit`.
    static func scan(_ root: URL, limit: Int = limit) -> [String: Stamp]? {
        let keys: [URLResourceKey] = [.isDirectoryKey, .creationDateKey, .contentModificationDateKey]
        guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
                                                        options: [.producesRelativePathURLs]) else { return nil }
        var out: [String: Stamp] = [:]
        for case let url as URL in walk {
            let v = try? url.resourceValues(forKeys: Set(keys))
            if skipped.contains(url.lastPathComponent) {
                // Only for a folder: called on a file (a .DS_Store), it makes the enumerator skip the next folder.
                if v?.isDirectory == true { walk.skipDescendants() }
                continue
            }
            guard let v, v.isDirectory != true else { continue }
            if out.count >= limit { return nil }
            let modified = v.contentModificationDate ?? .distantPast
            out[url.relativePath] = Stamp(created: v.creationDate ?? modified, modified: modified)
        }
        return out
    }

    /// Remembers what `root` holds as `chat` starts.
    static func snapshot(_ chat: UUID, root: URL) {
        queue.async {
            guard let files = scan(root) else { return }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            AppHome.save(Array(files.keys), to: file(chat))
        }
    }

    static func forget(_ chat: UUID) {
        queue.async { try? FileManager.default.removeItem(at: file(chat)) }
    }

    /// The files known when `chat` started; nil for chats opened before this was recorded.
    static func baseline(_ chat: UUID) -> Set<String>? {
        queue.sync { AppHome.load([String].self, from: file(chat)).map(Set.init) }
    }

    /// Marks by relative path. Folders holding a marked file are marked too, so a collapsed folder still shows it.
    /// A file missing from the baseline but created before `since` was there all along (snapshots taken before
    /// the .DS_Store fix in `scan` left whole folders out): it is marked only if it changed.
    static func marks(_ files: [String: Stamp], baseline: Set<String>, since: Date) -> [String: Mark] {
        var out: [String: Mark] = [:]
        for (path, stamp) in files {
            let mark: Mark
            if !baseline.contains(path) && stamp.created > since { mark = .new }
            else if stamp.modified > since { mark = .changed }
            else { continue }
            out[path] = mark
            var parent = (path as NSString).deletingLastPathComponent
            while !parent.isEmpty {
                if out[parent] != .new { out[parent] = mark }
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
        return out
    }
}

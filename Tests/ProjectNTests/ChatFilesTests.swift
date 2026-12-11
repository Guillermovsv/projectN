import Foundation
import Testing
@testable import ProjectN

struct ChatFilesTests {
    @Test func marksNewAndChangedFilesAndTheirFolders() throws {
        _ = TestHome.url
        let fm = FileManager.default
        let root = TestHome.projects.appendingPathComponent("chat-files-\(UUID())")
        func write(_ path: String) throws {
            let url = root.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "x".write(to: url, atomically: true, encoding: .utf8)
        }
        for p in ["kept.txt", "src/edited.txt", "node_modules/dep.js"] { try write(p) }
        let old = Date(timeIntervalSinceNow: -60)
        for p in ["kept.txt", "src/edited.txt"] {
            try fm.setAttributes([.modificationDate: old], ofItemAtPath: root.appendingPathComponent(p).path)
        }
        let chat = UUID()
        let since = Date(timeIntervalSinceNow: -30)
        ChatFiles.snapshot(chat, root: root)
        let baseline = try #require(ChatFiles.baseline(chat))
        // An atomic save replaces the file: still "changed", not "new".
        for p in ["src/edited.txt", "docs/made/new.md", "node_modules/other.js"] { try write(p) }

        let marks = ChatFiles.marks(try #require(ChatFiles.scan(root)), baseline: baseline, since: since)
        #expect(marks == ["src/edited.txt": .changed, "src": .changed,
                          "docs/made/new.md": .new, "docs/made": .new, "docs": .new])
        #expect(ChatFiles.scan(root, limit: 1) == nil)
        ChatFiles.forget(chat)
        #expect(ChatFiles.baseline(chat) == nil)
    }

    /// A .DS_Store used to make the scan skip whatever folder came next, so changes there never showed.
    @Test func scanDoesNotSkipFoldersNextToADSStore() throws {
        _ = TestHome.url
        let fm = FileManager.default
        let root = TestHome.projects.appendingPathComponent("chat-files-\(UUID())")
        let paths = [".DS_Store"] + (0..<12).flatMap { ["d\($0)/.DS_Store", "d\($0)/f.txt", "d\($0)/e\($0)/g.txt"] }
        for p in paths {
            let url = root.appendingPathComponent(p)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "x".write(to: url, atomically: true, encoding: .utf8)
        }
        let files = try #require(ChatFiles.scan(root))
        #expect(Set(files.keys) == Set(paths.filter { !$0.hasSuffix(".DS_Store") }))
    }

    /// Snapshots taken with that bug miss files: one created before the chat is not new, only changed if edited.
    @Test func fileMissingFromAnOldSnapshotIsNotNew() {
        let since = Date()
        let before = since.addingTimeInterval(-60), after = since.addingTimeInterval(60)
        let files: [String: ChatFiles.Stamp] = [
            "missed/old.txt": .init(created: before, modified: before),
            "missed/edited.txt": .init(created: before, modified: after),
            "made.txt": .init(created: after, modified: after),
        ]
        #expect(ChatFiles.marks(files, baseline: [], since: since)
                == ["missed/edited.txt": .changed, "missed": .changed, "made.txt": .new])
    }
}

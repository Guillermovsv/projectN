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
}

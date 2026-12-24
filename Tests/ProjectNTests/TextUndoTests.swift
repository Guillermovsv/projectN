import AppKit
import SwiftUI
import Testing
@testable import ProjectN

/// ⌘Z in ProjectN's own text boxes. Their undo steps used to live in the window's history, which outlives the box:
/// undoing after the box was gone (another chat, a closed note) closed the app.
@MainActor
struct TextUndoTests {
    final class Draft: ObservableObject {
        @Published var text = ""
        @Published var shown = true
        var picks = 0
    }

    struct Chat: View {
        @ObservedObject var draft: Draft
        var body: some View {
            if draft.shown {
                PromptInput(text: $draft.text, placeholder: "", onSubmit: {}, onAt: { draft.picks += 1 }, onFocus: {})
            } else {
                Text("another chat")
            }
        }
    }

    private func makeWindow(_ content: NSView) -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = content
        return w
    }

    private func find<T: NSView>(_ type: T.Type, in v: NSView) -> T? {
        (v as? T) ?? v.subviews.lazy.compactMap { find(type, in: $0) }.first
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(150)) }

    private func type(_ s: String, in tv: NSTextView) async throws {
        tv.insertText(s, replacementRange: tv.selectedRange())
        tv.breakUndoCoalescing()
        try await settle()
    }

    /// What the Edit menu's Undo does, from the focused view up.
    private func pressUndo(_ w: NSWindow) async throws {
        w.firstResponder?.tryToPerform(Selector(("undo:")), with: nil)
        try await settle()
    }

    @Test func undoWorksInTheChatBox() async throws {
        let draft = Draft()
        let w = makeWindow(NSHostingView(rootView: Chat(draft: draft)))
        defer { w.close() }
        try await settle()
        let tv = try #require(find(PromptInput.InputTextView.self, in: w.contentView!))
        w.makeFirstResponder(tv)
        try await type("one ", in: tv)
        try await type("two", in: tv)
        try await pressUndo(w)
        #expect(tv.string == "one ")
        #expect(draft.text == "one ")
    }

    @Test func undoAfterTheChatBoxIsGoneDoesNothing() async throws {
        let draft = Draft()
        let w = makeWindow(NSHostingView(rootView: Chat(draft: draft)))
        defer { w.close() }
        try await settle()
        do {
            let tv = try #require(find(PromptInput.InputTextView.self, in: w.contentView!))
            w.makeFirstResponder(tv)
            try await type("pasted", in: tv)
        }
        draft.shown = false
        try await settle()
        try #require(w.undoManager?.canUndo != true)   // stop here: undoing would take the whole test run down
        try await pressUndo(w)
        #expect(draft.text == "pasted")
    }

    @Test func undoAfterSendingStaysWithinTheNewText() async throws {
        let draft = Draft()
        let w = makeWindow(NSHostingView(rootView: Chat(draft: draft)))
        defer { w.close() }
        try await settle()
        let tv = try #require(find(PromptInput.InputTextView.self, in: w.contentView!))
        w.makeFirstResponder(tv)
        try await type("a long message that was sent", in: tv)
        draft.text = ""
        try await settle()
        #expect(tv.string == "")
        #expect(tv.undoManager?.canUndo == false)
        try await type("new", in: tv)
        try await pressUndo(w)
        #expect(tv.string == "")
        #expect(tv.undoManager?.canUndo == false)
        try await type("again", in: tv)
        try await pressUndo(w)
        #expect(tv.string == "")
    }

    @Test func undoAfterAtOpensThePickerIsSafe() async throws {
        let draft = Draft()
        let w = makeWindow(NSHostingView(rootView: Chat(draft: draft)))
        defer { w.close() }
        try await settle()
        let tv = try #require(find(PromptInput.InputTextView.self, in: w.contentView!))
        w.makeFirstResponder(tv)
        try await type("ask ", in: tv)
        try await type("@", in: tv)
        #expect(draft.picks == 1)
        #expect(tv.string == "ask ")
        try await type("now", in: tv)
        try await pressUndo(w)
        #expect(tv.string == "ask ")
        #expect(tv.undoManager?.canUndo == false)
    }

    @Test func aClosedNoteLeavesNoUndoBehind() async throws {
        let w = makeWindow(NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200)))
        defer { w.close() }
        let note = CanvasNoteView("")
        note.frame = w.contentView!.bounds
        w.contentView!.addSubview(note)
        w.makeFirstResponder(note.text)
        try await type("one ", in: note.text)
        try await type("two", in: note.text)
        try await pressUndo(w)
        #expect(note.text.string == "one ")
        note.removeFromSuperview()
        #expect(w.undoManager?.canUndo != true)
    }

    /// macOS kills an app that asks for the camera without saying why, and any page in the browser can ask.
    @Test func theAppSaysWhyAPageMayUseTheCameraAndMicrophone() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = try String(contentsOf: root.appendingPathComponent("build.sh"), encoding: .utf8)
        #expect(script.contains("<key>NSCameraUsageDescription</key><string>"))
        #expect(script.contains("<key>NSMicrophoneUsageDescription</key><string>"))
    }
}

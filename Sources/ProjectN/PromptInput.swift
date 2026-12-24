import AppKit
import SwiftUI

/// Multi-line chat input: Return sends, ⇧⏎ / ⌥⏎ insert a new line at the cursor.
/// Fixed height (`lines` tall, longer text scrolls) so the terminal above never resizes while you type.
struct PromptInput: NSViewRepresentable {
    /// Keys the owner may take instead of the text view (true = handled).
    enum Key { case up, down, escape }

    @Binding var text: String
    var placeholder: String
    var lines: Int = 4
    var focusTrigger: Int = 0
    var onSubmit: () -> Void
    var onAt: () -> Void
    var onFocus: () -> Void
    var onBlur: () -> Void = {}
    var onKey: (Key) -> Bool = { _ in false }
    /// A drag the owner takes instead of the text view (true = taken).
    var onDrop: DropHandler? = nil
    /// Hands the owner a way to type text at this view's cursor (given again when it's focused, so with several
    /// views of one draft the last one used gets it).
    var onAttach: (@escaping (String) -> Bool) -> Void = { _ in }

    struct DropHandler {
        var takes: (NSPasteboard) -> Bool
        var perform: @MainActor (NSPasteboard) -> Void
    }

    static let fontSize: CGFloat = 13
    static func height(lines: Int) -> CGFloat {
        let f = NSFont.systemFont(ofSize: fontSize)
        return ceil(NSLayoutManager().defaultLineHeight(for: f)) * CGFloat(lines) + 2
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        let tv = InputTextView()
        tv.delegate = context.coordinator
        tv.coordinator = context.coordinator
        tv.isRichText = false
        tv.allowsUndo = true
        tv.drawsBackground = false
        tv.font = .systemFont(ofSize: Self.fontSize)
        tv.textColor = .labelColor
        tv.textContainerInset = NSSize(width: 0, height: 1)
        tv.textContainer?.lineFragmentPadding = 0
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.placeholder = placeholder
        tv.string = text
        scroll.documentView = tv
        context.coordinator.attach(tv)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let tv = scroll.documentView as? InputTextView else { return }
        if tv.string != text { context.coordinator.replaceText(of: tv, with: text); tv.needsDisplay = true }
        if tv.placeholder != placeholder { tv.placeholder = placeholder; tv.needsDisplay = true }
        if focusTrigger != context.coordinator.lastFocusTrigger {
            context.coordinator.lastFocusTrigger = focusTrigger
            DispatchQueue.main.async { tv.window?.makeFirstResponder(tv) }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: PromptInput
        var lastFocusTrigger = 0
        /// This view's own undo history. The window's is shared and outlives the view: ⌘Z after the view was gone
        /// undid into freed memory and closed the app.
        private let undo = UndoManager()
        init(_ p: PromptInput) { parent = p; lastFocusTrigger = p.focusTrigger }

        func undoManager(for view: NSTextView) -> UndoManager? { undo }

        /// Sets the text from code. Undo steps recorded for the old text don't fit the new one, so they go.
        func replaceText(of tv: NSTextView, with s: String) {
            tv.breakUndoCoalescing()
            tv.string = s
            undo.removeAllActions()
        }

        func attach(_ tv: NSTextView) {
            parent.onAttach { [weak tv] s in
                guard let tv, tv.window != nil else { return false }
                Self.insert(s, into: tv)
                return true
            }
        }

        /// Types `s` at the cursor (replacing a selection), spaced from the words around it; undoable.
        static func insert(_ s: String, into tv: NSTextView) {
            let ns = tv.string as NSString
            let r = tv.selectedRange()
            let before = r.location > 0 ? ns.substring(with: NSRange(location: r.location - 1, length: 1)) : " "
            let afterAt = r.location + r.length
            let after = afterAt < ns.length ? ns.substring(with: NSRange(location: afterAt, length: 1)) : ""
            let piece = (before.rangeOfCharacter(from: .whitespacesAndNewlines) == nil ? " " : "") + s
                + (after.isEmpty || after.rangeOfCharacter(from: .whitespacesAndNewlines) == nil ? " " : "")
            guard tv.shouldChangeText(in: r, replacementString: piece) else { return }
            tv.replaceCharacters(in: r, with: piece)
            tv.didChangeText()
            tv.setSelectedRange(NSRange(location: r.location + (piece as NSString).length, length: 0))
            tv.scrollRangeToVisible(tv.selectedRange())
        }

        func textDidChange(_ n: Notification) {
            guard let tv = n.object as? NSTextView else { return }
            // Typing "@" opens the agent picker (the "@" itself isn't kept).
            if tv.string.count == parent.text.count + 1, tv.string.hasSuffix("@") {
                replaceText(of: tv, with: String(tv.string.dropLast()))
                parent.onAt()
            }
            parent.text = tv.string
        }

        func textView(_ tv: NSTextView, doCommandBy sel: Selector) -> Bool {
            if sel == #selector(NSResponder.insertNewline(_:)) {
                let mods = NSApp.currentEvent?.modifierFlags.intersection([.shift, .option, .control]) ?? []
                if !mods.isEmpty { tv.insertText("\n", replacementRange: tv.selectedRange()); return true }
                parent.onSubmit()
                return true
            }
            // ⌥⏎ / ⌃⏎ arrive as these selectors.
            if sel == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)) || sel == #selector(NSResponder.insertLineBreak(_:)) {
                tv.insertText("\n", replacementRange: tv.selectedRange())
                return true
            }
            if sel == #selector(NSResponder.moveUp(_:)) { return parent.onKey(.up) }
            if sel == #selector(NSResponder.moveDown(_:)) { return parent.onKey(.down) }
            if sel == #selector(NSResponder.cancelOperation(_:)) { return parent.onKey(.escape) }
            return false
        }
    }

    final class InputTextView: NSTextView {
        weak var coordinator: Coordinator?
        var placeholder = ""
        private var takenDrop = false

        override var acceptableDragTypes: [NSPasteboard.PasteboardType] { super.acceptableDragTypes + FileDrop.pasteboardTypes }

        private func owned(_ sender: NSDraggingInfo) -> DropHandler? {
            coordinator?.parent.onDrop.flatMap { $0.takes(sender.draggingPasteboard) ? $0 : nil }
        }

        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
            owned(sender) == nil ? super.draggingEntered(sender) : .copy
        }

        override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
            owned(sender) == nil ? super.draggingUpdated(sender) : .copy
        }

        override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
            owned(sender) == nil ? super.prepareForDragOperation(sender) : true
        }

        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            guard let handler = owned(sender) else { return super.performDragOperation(sender) }
            takenDrop = true
            handler.perform(sender.draggingPasteboard)
            return true
        }

        override func concludeDragOperation(_ sender: NSDraggingInfo?) {
            if takenDrop { takenDrop = false } else { super.concludeDragOperation(sender) }
        }

        override func becomeFirstResponder() -> Bool {
            let ok = super.becomeFirstResponder()
            if ok { coordinator?.attach(self); coordinator?.parent.onFocus() }
            return ok
        }

        override func resignFirstResponder() -> Bool {
            let ok = super.resignFirstResponder()
            if ok { coordinator?.parent.onBlur() }
            return ok
        }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard string.isEmpty, !placeholder.isEmpty else { return }
            let attrs: [NSAttributedString.Key: Any] = [.font: font ?? .systemFont(ofSize: 13), .foregroundColor: NSColor.placeholderTextColor]
            (placeholder as NSString).draw(at: NSPoint(x: textContainerInset.width, y: textContainerInset.height), withAttributes: attrs)
        }
    }
}

/// Latest prompt given to an agent, pinned above its terminal. Click to see it in full.
struct LastPromptBar: View {
    let prompt: String?
    @ViewState private var showFull = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "text.bubble").font(.caption2).foregroundStyle(.secondary)
            Text(prompt.map { $0.replacingOccurrences(of: "\n", with: " ") } ?? "No prompt yet")
                .font(.caption)
                .foregroundStyle(prompt == nil ? .tertiary : .primary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(height: 22)
        .frame(maxWidth: .infinity)
        .background(Color.primary.opacity(0.05))
        .contentShape(Rectangle())
        .onTapGesture { if prompt != nil { showFull = true } }
        .help(prompt ?? "")
        .popover(isPresented: $showFull, arrowEdge: .bottom) {
            ScrollView {
                Text(prompt ?? "").font(.callout).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
            .frame(width: 420).frame(maxHeight: 320)
        }
    }
}

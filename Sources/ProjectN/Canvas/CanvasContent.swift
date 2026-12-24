import AppKit
import Combine
import SwiftUI
import WebKit

/// An agent window's own chat box: the same one as under its pane in a workspace, with model, effort, permissions,
/// attachments and send. It exists only while the window is live; otherwise `CanvasChatStub` stands in.
final class CanvasChatBox: NSHostingView<AnyView> {
    private var shown: (pane: Pane, workspace: UUID, runtime: ObjectIdentifier?)?

    func show(_ pane: Pane, workspaceID: UUID, runtime: TerminalSession?, store: Store) {
        let key = (pane: pane, workspace: workspaceID, runtime: runtime.map(ObjectIdentifier.init))
        if let s = shown, s == key { return }
        shown = key
        rootView = AnyView(ComposerView(state: store.composer(pane.id), pane: pane, workspaceID: workspaceID, runtime: runtime,
                                        fills: true, commandReturn: false)
            .equatable()
            .id(key.runtime)
            .environmentObject(store))
        // The window gives it its size.
        sizingOptions = []
    }

    /// Puts the keyboard in its text area. False while that isn't built yet.
    @discardableResult
    func takeKeyboard() -> Bool {
        func find(_ v: NSView) -> NSTextView? { (v as? NSTextView) ?? v.subviews.lazy.compactMap(find).first }
        guard let text = find(self) else { return false }
        return window?.makeFirstResponder(text) ?? false
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// A chat box that isn't live: drawn, so it costs nothing.
final class CanvasChatStub: NSView {
    var placeholder = "" { didSet { if placeholder != oldValue { needsDisplay = true } } }
    var options = "" { didSet { if options != oldValue { needsDisplay = true } } }

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }
    required init?(coder: NSCoder) { nil }

    override func setFrameSize(_ s: NSSize) {
        if s != frame.size { needsDisplay = true }
        super.setFrameSize(s)
    }

    override func draw(_ dirtyRect: NSRect) {
        let t = AppTheme.current, box = CGRect(x: 8, y: 4, width: bounds.width - 16, height: bounds.height - 12)
        guard box.width > 20, box.height > 20 else { return }
        let path = NSBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
        t.termForeground.withAlphaComponent(0.06).setFill()
        path.fill()
        t.termForeground.withAlphaComponent(0.14).setStroke()
        path.stroke()
        let cut = NSMutableParagraphStyle()
        cut.lineBreakMode = .byTruncatingTail
        func text(_ s: String, _ size: Double, _ alpha: Double, y: Double) {
            NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: t.termForeground.withAlphaComponent(alpha), .paragraphStyle: cut])
                .draw(in: CGRect(x: box.minX + 10, y: y, width: box.width - 20, height: size + 6))
        }
        text(placeholder, 13, 0.35, y: box.minY + 8)
        text(options, 11.5, 0.6, y: box.maxY - 26)
    }
}

/// The strip between a terminal and its chat box: drag it to give the chat box more or less room.
final class CanvasGrip: NSView {
    static let height = 10.0

    override func draw(_ dirtyRect: NSRect) {
        AppTheme.current.termForeground.withAlphaComponent(0.28).setFill()
        NSBezierPath(roundedRect: CGRect(x: bounds.midX - 18, y: bounds.midY - 1.5, width: 36, height: 3), xRadius: 1.5, yRadius: 1.5).fill()
    }
}

/// The bottom-right corner's mark: drag it to resize the window.
final class CanvasCorner: NSView {
    static let size = 16.0
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let p = NSBezierPath()
        for d in [4.0, 8.0] {
            p.move(to: CGPoint(x: bounds.maxX - 3, y: bounds.maxY - 3 - d))
            p.line(to: CGPoint(x: bounds.maxX - 3 - d, y: bounds.maxY - 3))
        }
        p.lineWidth = 1.5
        p.lineCapStyle = .round
        AppTheme.current.termForeground.withAlphaComponent(0.45).setStroke()
        p.stroke()
    }
}

/// A web page in a window: back, forward, reload, an address field and the page.
final class CanvasBrowserView: NSView, NSTextFieldDelegate {
    static let barHeight = 34.0

    let tab: BrowserTab
    private let field = NSTextField()
    private let back = NSButton(), forward = NSButton(), reload = NSButton()
    private let note = NSTextField(labelWithString: "")
    private var changes: Set<AnyCancellable> = []
    /// Its address or title changed.
    var onChange: () -> Void = {}

    override var isFlipped: Bool { true }

    init(tab: BrowserTab) {
        self.tab = tab
        super.init(frame: .zero)
        wantsLayer = true
        for (b, symbol, tip, action) in [(back, "chevron.left", "Back", #selector(goBack)), (forward, "chevron.right", "Forward", #selector(goForward)),
                                         (reload, "arrow.clockwise", "Reload", #selector(reloadPage))] {
            b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
            b.isBordered = false
            b.toolTip = tip
            b.target = self
            b.action = action
            addSubview(b)
        }
        field.placeholderString = "Address, localhost:3000 or search"
        field.font = .systemFont(ofSize: 12)
        field.bezelStyle = .roundedBezel
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.delegate = self
        field.stringValue = tab.address
        note.font = .systemFont(ofSize: 12.5)
        note.textColor = .secondaryLabelColor
        note.alignment = .center
        for v in [field, note] { addSubview(v) }
        tab.webView.autoresizingMask = []
        addSubview(tab.webView, positioned: .below, relativeTo: note)

        tab.$address.removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] a in
            guard let self else { return }
            if self.field.currentEditor() == nil { self.field.stringValue = a }
            self.onChange()
        }.store(in: &changes)
        tab.$title.removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] _ in self?.onChange() }.store(in: &changes)
        tab.$canGoBack.combineLatest(tab.$canGoForward).receive(on: DispatchQueue.main).sink { [weak self] b, f in
            self?.back.isEnabled = b
            self?.forward.isEnabled = f
        }.store(in: &changes)
        tab.$errorText.combineLatest(tab.$hasPage, tab.$isLoading).receive(on: DispatchQueue.main).sink { [weak self] error, page, loading in
            guard let self else { return }
            self.note.stringValue = error ?? (page || loading ? "" : "Type an address above and press ⏎")
            self.note.isHidden = self.note.stringValue.isEmpty
            self.tab.webView.isHidden = error != nil || !(page || loading)
        }.store(in: &changes)
    }

    required init?(coder: NSCoder) { nil }

    override func setFrameSize(_ s: NSSize) {
        super.setFrameSize(s)
        let h = Self.barHeight
        for (i, b) in [back, forward, reload].enumerated() { b.frame = CGRect(x: 2 + Double(i) * 26, y: 5, width: 24, height: 24) }
        field.frame = CGRect(x: 86, y: 6, width: max(s.width - 90, 40), height: 22)
        let page = CGRect(x: 0, y: h, width: s.width, height: max(s.height - h, 0))
        if tab.webView.superview === self, tab.webView.frame != page { tab.webView.frame = page }
        note.frame = CGRect(x: 12, y: h + page.height / 2 - 20, width: max(s.width - 24, 0), height: 40)
    }

    /// The address field for an empty window, else the page.
    func takeKeyboard() {
        window?.makeFirstResponder(tab.hasPage || !tab.address.isEmpty ? tab.webView : field)
    }

    var holdsPage: Bool { tab.webView.superview === self }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
        tab.go(textView.string)
        window?.makeFirstResponder(tab.webView)
        return true
    }

    @objc private func goBack() { tab.back() }
    @objc private func goForward() { tab.forward() }
    @objc private func reloadPage() { tab.reload() }
}

/// A note: plain text kept on the board.
final class CanvasNoteView: NSScrollView, NSTextViewDelegate {
    let text: NSTextView
    private var pending: DispatchWorkItem?
    /// The note's own undo history: the window's outlives a closed note, and ⌘Z would then crash.
    private let undo = UndoManager()
    var onText: (String) -> Void = { _ in }

    init(_ string: String) {
        let scroll = NSTextView.scrollableTextView()
        text = scroll.documentView as! NSTextView
        super.init(frame: .zero)
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        text.isRichText = false
        text.allowsUndo = true
        text.drawsBackground = false
        text.font = .systemFont(ofSize: 14)
        text.textContainerInset = NSSize(width: 4, height: 4)
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.string = string
        text.delegate = self
        documentView = text
        style()
    }

    required init?(coder: NSCoder) { nil }

    func style() {
        let t = AppTheme.current
        text.textColor = t.termForeground
        text.insertionPointColor = t.termForeground
    }

    override func setFrameSize(_ s: NSSize) {
        super.setFrameSize(s)
        text.setFrameSize(NSSize(width: contentSize.width, height: max(text.frame.height, contentSize.height)))
    }

    func undoManager(for view: NSTextView) -> UndoManager? { undo }

    func textDidChange(_ n: Notification) {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.flush() } }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    /// Hands over what's typed, if anything changed since last time.
    func flush() {
        guard pending != nil else { return }
        pending?.cancel()
        pending = nil
        onText(text.string)
    }
}

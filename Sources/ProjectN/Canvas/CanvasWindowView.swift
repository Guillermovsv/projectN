import AppKit
import SwiftUI
import WebKit

/// One window on the board: a header, and under it a terminal (live, or a picture of its text) with the agent's chat
/// box, a web page, or a note.
final class CanvasWindowView: NSView {
    enum Status: Equatable {
        case working, needsYou, idle, starting, asleep, exited
        var label: String {
            switch self {
            case .working: return "Working"
            case .needsYou: return "Needs you"
            case .idle: return ""
            case .starting: return "Starting…"
            case .asleep: return "Asleep"
            case .exited: return "Exited"
            }
        }
        var color: NSColor {
            switch self {
            case .working: return CanvasStyle.green
            case .needsYou: return CanvasStyle.amber
            default: return .secondaryLabelColor
            }
        }
    }

    struct Info: Equatable {
        var title = "", project = "", branch: String?, question: String?, status = Status.idle, tool = Tool.terminal, focused = false
        var kind = CanvasWindow.Kind.pane, selected = false, expanded = false
        /// What the chat box says while it's only drawn.
        var placeholder = "", options = ""
    }

    static let headerHeight = 40.0
    /// The last prompt given to the agent, under the header, as in a workspace.
    static let promptHeight = 22.0
    /// Around the terminal: room to grab an edge.
    static let margin = 10.0

    let id: UUID
    let kind: CanvasWindow.Kind
    private unowned let surface: CanvasSurfaceView
    private var controller: CanvasController { surface.controller }
    private let label = CanvasLabel()
    private let body = NSView()
    private let picture = CALayer()
    private let buttons = NSStackView()
    /// The question it waits on, with its answers. Not over the focused window: there the terminal shows it.
    private let card = CanvasAskCard()
    private let grip = CanvasGrip(), corner = CanvasCorner()
    private var chatBox: CanvasChatBox?
    private var promptBar: NSHostingView<LastPromptBar>?
    private let stub = CanvasChatStub()
    private var chatButton: NSButton?
    private var removeButton: NSButton?
    private var expandButton: NSButton?
    private var browserView: CanvasBrowserView?
    private var noteView: CanvasNoteView?
    private(set) var session: TerminalSession?
    private var detail = CanvasDetail.hidden
    private var scale = 1.0, backing = 1.0
    /// 0 = no chat box.
    private var chatHeight = 0.0
    private var wantsChatKeyboard = false
    private var overlay: CanvasDropOverlay?
    private var pictured: (output: Date, size: CGSize, pixels: Double, theme: String)?
    private var picturing = false

    var isLive: Bool { detail == .live }

    var info = Info() {
        didSet {
            guard info != oldValue else { return }
            label.info = info
            setAccessibilityLabel("\(info.title), \(info.status.label) \(info.question ?? info.project)")
            style()
        }
    }

    override var isFlipped: Bool { true }

    init(id: UUID, kind: CanvasWindow.Kind, surface: CanvasSurfaceView) {
        self.id = id
        self.kind = kind
        self.surface = surface
        super.init(frame: .zero)
        wantsLayer = true
        isHidden = true
        clipsToBounds = true
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        body.wantsLayer = true
        body.clipsToBounds = true
        picture.contentsGravity = .resize
        picture.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
        body.layer?.addSublayer(picture)
        for v in [label, body, stub, grip, card, buttons, corner] as [NSView] { addSubview(v) }
        for v in [stub, grip, corner] as [NSView] { v.isHidden = true }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)

        buttons.spacing = 4
        card.onApprove = { [weak self] in if let self { self.controller.answer(self.id, approve: true) } }
        card.onDecline = { [weak self] in if let self { self.controller.answer(self.id, approve: false) } }
        card.onOpen = { [weak self] in self?.fly() }
        card.isHidden = true
        for (symbol, tip, action) in [("text.bubble", "Show or hide this window's chat box", #selector(toggleChat)),
                                      ("arrow.up.left.and.arrow.down.right", "Expand this window", #selector(expand)),
                                      ("ellipsis", "Window options", #selector(menuPressed)),
                                      ("xmark", kind == .pane ? "Take off the canvas (the pane keeps running)" : "Close", #selector(takeOff))] {
            let b = NSButton(image: symbol == "ellipsis" ? .verticalEllipsis : NSImage(systemSymbolName: symbol, accessibilityDescription: tip) ?? NSImage(), target: self, action: action)
            b.isBordered = false
            b.toolTip = tip
            b.contentTintColor = .secondaryLabelColor
            b.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
            b.widthAnchor.constraint(equalToConstant: 22).isActive = true
            buttons.addArrangedSubview(b)
            if symbol == "text.bubble" { chatButton = b }
            if symbol == "xmark" { removeButton = b }
            if action == #selector(expand) { expandButton = b }
        }
        chatButton?.isHidden = true
        if kind == .pane { registerForDraggedTypes(FileDrop.pasteboardTypes) }
        style()
    }

    required init?(coder: NSCoder) { nil }

    // MARK: Layout

    private var boardFrame = CGRect.zero
    private var dragFrame: CGRect?

    func place(_ frame: CGRect, scale: Double, backing: Double, chat: Double) {
        guard dragFrame == nil, drag == nil || drag?.mode != .chat else { return }
        guard frame != boardFrame || scale != self.scale || backing != self.backing || chat != chatHeight else { return }
        boardFrame = frame
        chatHeight = chat
        self.scale = scale
        self.backing = backing
        self.frame = frame
        label.scale = scale
        arrange()
        style()
        // What AppKit recorded at the old zoom has its rows rounded to that zoom's pixels.
        if isLive { session?.view.needsDisplay = true }
    }

    /// Where a window shows when it's dragged along with others.
    func nudge(_ d: CGSize) { frame.origin = CGPoint(x: boardFrame.minX + d.width, y: boardFrame.minY + d.height) }
    func settleNudge() { frame.origin = boardFrame.origin }

    /// On a whole pixel at this zoom, so text isn't smeared over two.
    private func pixel(_ v: Double) -> Double { (v * scale * backing).rounded() / (scale * backing) }

    private var bodySize: CGSize {
        CGSize(width: boardFrame.width - 2 * Self.margin, height: max(boardFrame.height - Self.headerHeight - promptSpace - 2 * Self.margin - chatHeight, 20))
    }

    private var promptSpace: Double { promptBar == nil ? 0 : Self.promptHeight }

    private var chatFrame: CGRect {
        CGRect(x: 2, y: pixel(bounds.height - Self.margin - chatHeight), width: bounds.width - 4, height: chatHeight + 8)
    }

    /// `resizing`: the chat box is being dragged; the terminal takes its new size when you let go.
    private func arrange(resizing: Bool = false) {
        label.frame = detail == .chip ? bounds : CGRect(x: 0, y: 0, width: bounds.width, height: Self.headerHeight)
        body.frame = CGRect(origin: CGPoint(x: pixel(Self.margin), y: pixel(Self.headerHeight + promptSpace + 6)), size: bodySize)
        picture.frame = body.bounds
        promptBar?.frame = CGRect(x: 0, y: Self.headerHeight, width: bounds.width, height: Self.promptHeight)
        promptBar?.isHidden = detail == .chip
        let s = buttons.fittingSize
        buttons.frame = CGRect(x: bounds.width - s.width - 10, y: (Self.headerHeight - s.height) / 2, width: s.width, height: s.height)
        label.trailing = buttons.isHidden ? 12 : s.width + 18
        let chatted = chatHeight > 0 && detail != .chip && detail != .hidden
        stub.isHidden = !chatted || (chatBox != nil && !floatsChat)
        grip.isHidden = !chatted
        if chatted {
            stub.frame = chatFrame
            placeChat()
            grip.frame = CGRect(x: Self.margin, y: chatFrame.minY - CanvasGrip.height / 2 - 1, width: bounds.width - 2 * Self.margin, height: CanvasGrip.height)
        }
        corner.frame = CGRect(x: bounds.width - CanvasCorner.size, y: bounds.height - CanvasCorner.size, width: CanvasCorner.size, height: CanvasCorner.size)
        let h = CanvasAskCard.height
        card.frame = CGRect(x: 14, y: bounds.height - h - 14 - chatHeight, width: max(bounds.width - 28, 100), height: h)
        guard !resizing else { return }
        if isLive, let t = session?.view, t.superview === body, t.frame != body.bounds { t.frame = body.bounds }
        if let b = browserView, b.frame != body.bounds { b.frame = body.bounds }
        if let n = noteView, n.frame != body.bounds { n.frame = body.bounds }
    }

    private func style() {
        let t = AppTheme.current
        layer?.backgroundColor = t.termBackground.cgColor
        let asking = info.status == .needsYou
        layer?.borderColor = (asking ? CanvasStyle.amber : info.focused || info.selected ? t.accent : NSColor.gray.withAlphaComponent(0.3)).cgColor
        // As thick on screen at any zoom.
        layer?.borderWidth = (info.selected ? 3 : asking || info.focused ? 2 : 1) / min(scale, 1)
        let readable = detail != .chip && scale >= 0.6, hidden = buttons.isHidden
        buttons.isHidden = !(readable && (hovered || info.focused))
        corner.isHidden = !(detail != .chip && (hovered || info.focused)) || info.expanded
        let tip = info.expanded ? "Back to its size" : "Expand this window"
        if expandButton?.toolTip != tip {
            expandButton?.toolTip = tip
            expandButton?.image = NSImage(systemSymbolName: info.expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                                          accessibilityDescription: tip)
        }
        card.isHidden = !(readable && asking && !info.focused)
        card.question = info.question ?? ""
        stub.placeholder = info.placeholder
        stub.options = info.options
        if hidden != buttons.isHidden { arrange() }
        placeChat()
    }

    func themeChanged() {
        style()
        noteView?.style()
        for v in [label, stub, grip, corner] as [NSView] { v.needsDisplay = true }
    }

    // MARK: Detail

    func show(_ new: CanvasDetail, session s: TerminalSession?) {
        let changed = new != detail || s !== session
        if !changed {
            // Another view may have borrowed the terminal.
            if isLive, let t = s?.view, t.superview !== body { attach(t) }
            return
        }
        let old = session
        detail = new
        session = s
        isHidden = new == .hidden
        body.isHidden = new == .chip || new == .hidden
        switch kind {
        case .pane: showTerminal(new, old: old)
        case .browser: showPage(new)
        case .note: showNote(new)
        }
        arrange()
        style()
        label.asChip = new == .chip
        if new == .preview { refreshPreview() }
    }

    private func showTerminal(_ new: CanvasDetail, old: TerminalSession?) {
        let s = session
        if new == .live, let t = s?.view {
            if let o = old?.view, o !== t, o.superview === body { o.removeFromSuperview() }
            attach(t)
        } else if let t = old?.view, t.superview === body {
            if new == .preview, old === s, let s {
                // Until its picture is ready the terminal stays, so the window doesn't blink.
                renderPicture(s) { [weak self] in if let self, !self.isLive { self.detachTerminal(t) } }
            } else { detachTerminal(t) }
        }
        if new != .preview, !(new == .live) || s != nil { picture.contents = nil; pictured = nil }
    }

    private func showPage(_ new: CanvasDetail) {
        if new == .live {
            picture.contents = nil
            guard browserView?.holdsPage != true else { return }
            browserView?.removeFromSuperview()
            let tab = controller.browser(id)
            let v = CanvasBrowserView(tab: tab)
            v.frame = CGRect(origin: .zero, size: bodySize)
            v.onChange = { [weak self] in
                guard let self else { return }
                if !tab.savedURL.isEmpty { self.controller.setText(tab.savedURL, of: self.id) }
                self.surface.sync()
            }
            body.addSubview(v)
            browserView = v
            tab.didShow()
            if info.focused { takeKeyboard() }
            return
        }
        picture.contents = new == .preview ? controller.snapshots[id] : nil
        guard let v = browserView else { return }
        browserView = nil
        let tab = v.tab
        let done = { [weak self] in
            if v.holdsPage { tab.webView.removeFromSuperview(); tab.didHide() }
            v.removeFromSuperview()
            if let self, self.detail == .preview { self.picture.contents = self.controller.snapshots[self.id] }
        }
        guard new == .preview, tab.hasPage, tab.webView.window != nil else { return done() }
        release(v)
        // A small picture of the page to stand in for it.
        let configuration = WKSnapshotConfiguration()
        configuration.snapshotWidth = NSNumber(value: max(bodySize.width * min(scale, 0.6), 200))
        tab.webView.takeSnapshot(with: configuration) { [weak self] image, _ in
            MainActor.assumeIsolated {
                if let self, let cg = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) { self.controller.snapshots[self.id] = cg }
                done()
            }
        }
    }

    private func showNote(_ new: CanvasDetail) {
        if new == .live {
            guard noteView == nil else { return }
            let v = CanvasNoteView(controller.window(id)?.text ?? "")
            let id = id
            v.onText = { [weak controller] in controller?.setText($0, of: id); controller?.surface?.sync() }
            v.frame = CGRect(origin: .zero, size: bodySize)
            body.addSubview(v)
            noteView = v
            if info.focused { takeKeyboard() }
        } else if let v = noteView {
            v.flush()
            release(v)
            v.removeFromSuperview()
            noteView = nil
        }
    }

    /// Hands the keyboard back to the board if `v` has it.
    private func release(_ v: NSView) {
        if let w = window, let r = w.firstResponder as? NSView, r.isDescendant(of: v) { w.makeFirstResponder(surface) }
    }

    private var floatsChat: Bool { info.focused && abs(scale - 1) > 0.001 && dragFrame == nil }

    /// In the window at full size; for the focused window at other zooms, over the board and unzoomed (the same chat
    /// box, at the size it has in a workspace).
    func placeChat() {
        guard let box = chatBox else { return }
        if floatsChat {
            let slot = convert(chatFrame, to: surface)
            // Never smaller than it needs to be usable.
            let height = max(slot.height, CanvasLayout.minChatHeight + 20), width = max(slot.width, 300)
            var frame = CGRect(x: slot.midX - width / 2, y: slot.maxY - height, width: width, height: height)
            // Zoomed in past the window's end: it stays on screen while any of the window does.
            let shown = convert(bounds, to: surface).intersection(surface.bounds)
            if !shown.isEmpty, frame.maxY > surface.bounds.maxY - 64 { frame.origin.y = max(surface.bounds.maxY - 64 - height, shown.minY) }
            frame = frame.integral
            if box.superview !== surface.chatLayer { moveChat(box, to: surface.chatLayer) }
            if box.frame != frame { box.frame = frame }
        } else {
            if box.superview !== self { moveChat(box, to: self) }
            if box.frame != chatFrame { box.frame = chatFrame }
        }
        stub.isHidden = !floatsChat
    }

    private func moveChat(_ box: NSView, to parent: NSView) {
        let typing = (window?.firstResponder as? NSView).map { $0.isDescendant(of: box) } ?? false
        let responder = window?.firstResponder
        box.removeFromSuperview()
        if parent === self { addSubview(box, positioned: .below, relativeTo: grip) } else { parent.addSubview(box) }
        if typing, let responder { window?.makeFirstResponder(responder) }
    }

    /// While the board moves under it, the floating chat box goes back into its window.
    func dockChat() {
        if let box = chatBox, box.superview !== self { moveChat(box, to: self); box.frame = chatFrame; stub.isHidden = true }
    }

    // MARK: Dropping another window on this one

    func offerDrop(context: Bool, at p: CGPoint) {
        let o = overlay ?? CanvasDropOverlay()
        if overlay == nil { addSubview(o); overlay = o }
        o.frame = bounds
        o.offersContext = context
        o.scale = scale
        o.choose(x: p.x - boardFrame.minX)
        o.needsDisplay = true
    }

    var dropAction: CanvasDropAction { overlay?.action ?? .swap }

    func endDrop() {
        overlay?.removeFromSuperview()
        overlay = nil
    }

    /// Agent panes only.
    func updatePrompt(_ pane: Pane?) {
        guard let pane, pane.tool != .terminal else {
            if let bar = promptBar { bar.removeFromSuperview(); promptBar = nil; arrange() }
            return
        }
        if let bar = promptBar {
            if bar.rootView.prompt != pane.lastPrompt { bar.rootView = LastPromptBar(prompt: pane.lastPrompt) }
        } else {
            let bar = NSHostingView(rootView: LastPromptBar(prompt: pane.lastPrompt))
            // The window gives it its size.
            bar.sizingOptions = []
            addSubview(bar, positioned: .above, relativeTo: label)
            promptBar = bar
            arrange()
        }
    }

    /// The chat box: real while the window is live.
    func updateChat(_ pane: Pane?, workspaceID: UUID?) {
        removeButton?.isHidden = !controller.canRemove(id)
        chatButton?.isHidden = pane == nil || pane?.tool == .terminal || !controller.chatShown
        if isLive, chatHeight > 0, let pane, let workspaceID, let store = controller.store {
            if chatBox == nil {
                let box = CanvasChatBox(rootView: AnyView(EmptyView()))
                addSubview(box, positioned: .below, relativeTo: grip)
                chatBox = box
                box.show(pane, workspaceID: workspaceID, runtime: session, store: store)
                arrange()
                if wantsChatKeyboard { focusChat() }
            } else {
                chatBox?.show(pane, workspaceID: workspaceID, runtime: session, store: store)
                placeChat()
            }
        } else if let box = chatBox {
            release(box)
            box.removeFromSuperview()
            chatBox = nil
            arrange()
        }
    }

    /// Typing goes to the chat box, now or as soon as it's there.
    func focusChat(tries: Int = 8) {
        wantsChatKeyboard = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.wantsChatKeyboard, self.info.focused, let box = self.chatBox else { return }
            if box.takeKeyboard() { self.wantsChatKeyboard = false }
            else if tries > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { self.focusChat(tries: tries - 1) } }
        }
    }

    /// The keyboard goes to the terminal, page or note, unless you're already typing in the chat box.
    func takeKeyboard() {
        guard isLive, !wantsChatKeyboard else { return }
        if let box = chatBox, let r = window?.firstResponder as? NSView, r.isDescendant(of: box) { return }
        switch kind {
        case .pane: if let t = session?.view { window?.makeFirstResponder(t) }
        case .browser: browserView?.takeKeyboard()
        case .note: if let n = noteView { window?.makeFirstResponder(n.text) }
        }
    }

    /// True for a view inside the chat box.
    func isChat(_ v: NSView) -> Bool { chatBox.map { v.isDescendant(of: $0) } ?? false }

    func flush() {
        noteView?.flush()
        if let tab = browserView?.tab, !tab.savedURL.isEmpty { controller.setText(tab.savedURL, of: id) }
    }

    private func attach(_ t: NSView) {
        t.removeFromSuperview()
        t.autoresizingMask = []
        t.isHidden = false
        // Only the first time here, or after you resize the window: the CLI redraws its screen when this changes.
        if t.frame != body.bounds { t.frame = CGRect(origin: .zero, size: bodySize) }
        body.addSubview(t)
        t.needsDisplay = true
        if info.focused { surface.typeInto(id) }
    }

    private func detachTerminal(_ t: NSView) {
        guard t.superview === body else { return }
        if let w = window, let r = w.firstResponder as? NSView, r.isDescendant(of: t) { w.makeFirstResponder(surface) }
        t.removeFromSuperview()
    }

    /// Redraws the picture if the terminal printed something since, or it's shown at another size.
    func refreshPreview() {
        guard kind == .pane, detail == .preview, let session else { return }
        if let p = pictured, p.output >= session.lastOutputAt, p.size == bodySize, p.pixels == scale * backing, p.theme == AppTheme.current.id { return }
        renderPicture(session)
    }

    private func renderPicture(_ s: TerminalSession, then: @escaping () -> Void = {}) {
        guard !picturing else { return then() }
        picturing = true
        let key = (output: s.lastOutputAt, size: bodySize, pixels: scale * backing, theme: AppTheme.current.id)
        CanvasPreviews.render(s, size: key.size, pixels: key.pixels, fontSize: controller.store?.settings.fontSize ?? 13) { [weak self] image in
            guard let self else { return }
            self.picturing = false
            if self.detail == .preview, self.session === s, let image { self.picture.contents = image; self.pictured = key }
            then()
        }
    }

    // MARK: Mouse

    private var hovered = false { didSet { if hovered != oldValue { style() } } }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    private struct Edges: OptionSet { let rawValue: Int; static let left = Edges(rawValue: 1), right = Edges(rawValue: 2), top = Edges(rawValue: 4), bottom = Edges(rawValue: 8) }

    private func edges(at p: CGPoint) -> Edges {
        guard detail != .chip else { return [] }
        let corner = min(CanvasCorner.size / min(scale, 1), 40)
        if p.x > bounds.width - corner, p.y > bounds.height - corner { return [.right, .bottom] }
        let m = min(8 / min(scale, 1), 20)
        var e: Edges = []
        if p.x < m { e.insert(.left) } else if p.x > bounds.width - m { e.insert(.right) }
        if p.y < m / 2 { e.insert(.top) } else if p.y > bounds.height - m { e.insert(.bottom) }
        return e
    }

    private func onGrip(_ p: CGPoint) -> Bool { !grip.isHidden && grip.frame.contains(p) }

    /// Only the focused window's content gets the mouse: elsewhere a click focuses and a drag moves the window.
    /// A chat box can be used straight away.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        if hit is NSButton, hit.isDescendant(of: buttons) || hit.isDescendant(of: card) { return hit }
        let p = convert(point, from: superview)
        if !edges(at: p).isEmpty || onGrip(p) { return self }
        if isChat(hit) { return abs(scale - 1) <= 0.001 ? hit : self }
        // Click the focused window's prompt to read all of it.
        if let bar = promptBar, hit.isDescendant(of: bar) { return info.focused && abs(scale - 1) <= 0.001 ? hit : self }
        if hit.isDescendant(of: body), hit !== body, info.focused, isLive { return hit }
        return self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private enum DragMode: Equatable { case window, chat, group }
    private var drag: (mode: DragMode, edges: Edges, start: CGPoint, frame: CGRect, chat: Double, moved: Bool)?

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.shift) { return controller.toggleSelected(id) }
        let p = convert(event.locationInWindow, from: nil)
        let e = edges(at: p)
        if controller.selection.count > 1, controller.selection.contains(id), e.isEmpty, !onGrip(p) {
            drag = (.group, [], event.locationInWindow, boardFrame, chatHeight, false)
            return
        }
        if event.clickCount == 2 {
            controller.focus(id)
            return controller.fly(to: id, toggle: true)
        }
        // A click where the chat box is drawn means you want to type there.
        if onGrip(p) {
            drag = (.chat, [], event.locationInWindow, boardFrame, chatHeight, false)
        } else {
            drag = (.window, e, event.locationInWindow, boardFrame, chatHeight, false)
            if chatHeight > 0, chatFrame.contains(p), e.isEmpty {
                if info.expanded { drag = nil }
                controller.focus(id, typing: false)
                focusChat()
                return
            }
        }
        // An expanded window stays where it is: moving it would save the large size.
        if info.expanded, drag?.mode == .window { drag = nil }
        controller.focus(id, typing: drag?.mode != .chat)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let d = drag else { return }
        let dx = (event.locationInWindow.x - d.start.x) / scale, dy = (d.start.y - event.locationInWindow.y) / scale
        guard d.moved || hypot(dx, dy) * scale > 3 else { return }
        drag?.moved = true
        switch d.mode {
        case .group:
            surface.nudgeSelection(CGSize(width: CanvasLayout.snap(dx), height: CanvasLayout.snap(dy)))
        case .chat:
            chatHeight = CanvasLayout.chat(d.chat - dy, available: boardFrame.height - Self.headerHeight - promptSpace - 2 * Self.margin)
            arrange(resizing: true)
        case .window:
            var next = Self.dragged(d.frame, dx: dx, dy: dy, edges: d.edges)
            if !d.edges.isEmpty { next = CanvasLayout.clamp(next, from: d.frame, avoiding: controller.windows.filter { $0.id != id }.map(\.frame)) }
            dragFrame = next
            dockChat()
            if d.edges.isEmpty { surface.hoverDrop(id, at: boardPoint(event)) }
            boardFrame = dragFrame ?? boardFrame
            frame = boardFrame
            // The terminal takes its new size once, when you let go.
            label.frame.size.width = bounds.width
            promptBar?.frame.size.width = bounds.width
            buttons.frame.origin.x = bounds.width - buttons.frame.width - 10
            corner.frame.origin = CGPoint(x: bounds.width - CanvasCorner.size, y: bounds.height - CanvasCorner.size)
            if chatHeight > 0 { arrange(resizing: true) }
        }
    }

    private func boardPoint(_ e: NSEvent) -> CGPoint {
        let p = convert(e.locationInWindow, from: nil)
        return CGPoint(x: boardFrame.minX + p.x - bounds.minX, y: boardFrame.minY + p.y - bounds.minY)
    }

    private static func dragged(_ f: CGRect, dx: Double, dy: Double, edges: Edges) -> CGRect {
        guard !edges.isEmpty else { return CGRect(x: CanvasLayout.snap(f.minX + dx), y: CanvasLayout.snap(f.minY + dy), width: f.width, height: f.height) }
        var l = f.minX, r = f.maxX, t = f.minY, b = f.maxY
        let min = CanvasLayout.minSize
        if edges.contains(.left) { l = Swift.min(CanvasLayout.snap(l + dx), r - min.width) }
        if edges.contains(.right) { r = Swift.max(CanvasLayout.snap(r + dx), l + min.width) }
        if edges.contains(.top) { t = Swift.min(CanvasLayout.snap(t + dy), b - min.height) }
        if edges.contains(.bottom) { b = Swift.max(CanvasLayout.snap(b + dy), t + min.height) }
        return CGRect(x: l, y: t, width: r - l, height: b - t)
    }

    override func mouseUp(with event: NSEvent) {
        guard let d = drag else { return }
        drag = nil
        switch d.mode {
        case .group:
            if d.moved {
                let dx = (event.locationInWindow.x - d.start.x) / scale, dy = (d.start.y - event.locationInWindow.y) / scale
                surface.nudgeSelection(nil)
                controller.moveSelection(by: CGSize(width: CanvasLayout.snap(dx), height: CanvasLayout.snap(dy)))
            } else {
                controller.select([])
                controller.focus(id)
            }
        case .chat:
            guard d.moved else { return }
            let h = chatHeight
            chatHeight = -1   // placed again, terminal included
            controller.setChatHeight(h, of: id)
        case .window:
            guard let f = dragFrame else { return }
            dragFrame = nil
            boardFrame = .zero   // placed again, terminal included
            if let drop = surface.takeDrop() {
                // Back where it was; then it trades places, or hands over what it holds.
                controller.move(id, to: d.frame)
                if drop.action == .swap { controller.swap(id, drop.target) } else { controller.share(id, with: drop.target) }
            } else {
                controller.move(id, to: f)
            }
        }
        window?.invalidateCursorRects(for: self)
    }

    override func rightMouseDown(with event: NSEvent) { NSMenu.popUpContextMenu(makeMenu(), with: event, for: self) }

    override func resetCursorRects() {
        guard detail != .chip, detail != .hidden else { return }
        let m = min(8 / min(scale, 1), 20), w = bounds.width, h = bounds.height, c = min(CanvasCorner.size / min(scale, 1), 40)
        addCursorRect(CGRect(x: 0, y: m, width: m, height: h - 2 * m), cursor: .frameResize(position: .left, directions: .all))
        addCursorRect(CGRect(x: w - m, y: m, width: m, height: h - m - c), cursor: .frameResize(position: .right, directions: .all))
        addCursorRect(CGRect(x: m, y: h - m, width: w - m - c, height: m), cursor: .frameResize(position: .bottom, directions: .all))
        addCursorRect(CGRect(x: w - c, y: h - c, width: c, height: c), cursor: .frameResize(position: .bottomRight, directions: .all))
        addCursorRect(CGRect(x: 0, y: h - m, width: m, height: m), cursor: .frameResize(position: .bottomLeft, directions: .all))
        if !grip.isHidden { addCursorRect(grip.frame, cursor: .resizeUpDown) }
    }

    // MARK: Files dropped on the window

    private var dropPane: (workspace: Workspace, pane: Pane)? { controller.locate(id) }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        dropPane != nil && PaneDrop.takes(sender.draggingPasteboard) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let (w, pane) = dropPane, let store = controller.store, PaneDrop.takes(sender.draggingPasteboard) else { return false }
        controller.focus(id)
        PaneDrop.handle(sender.draggingPasteboard, pane: pane, workspaceID: w.id, store: store)
        return true
    }

    // MARK: Actions

    @objc private func fly() { controller.focus(id); controller.fly(to: id, toggle: true) }
    @objc private func expand() { controller.toggleExpand(id) }
    @objc private func takeOff() { controller.remove(id) }
    @objc private func toggleChat() { controller.toggleChat(id) }
    @objc private func menuPressed(_ sender: NSButton) { makeMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height), in: sender) }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func item(_ title: String, _ action: @escaping () -> Void) -> NSMenuItem {
            let i = ClosureMenuItem(title: title, run: action)
            menu.addItem(i)
            return i
        }
        let id = id, controller = controller
        if kind == .browser {
            if let tab = controller.browsers[id] {
                _ = item("Reload") { tab.reload() }
                _ = item("Open in Your Default Browser") { tab.openExternally() }
                menu.addItem(.separator())
            }
            _ = item("Close") { controller.remove(id) }
            return menu
        }
        if kind == .note {
            _ = item("Copy Text") {
                controller.surface?.flush()
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(controller.window(id)?.text ?? "", forType: .string)
            }
            _ = item("Delete Note") { controller.remove(id) }
            return menu
        }
        guard let store = controller.store, let (w, pane) = controller.locate(id) else { return menu }
        if pane.tool != .terminal {
            item("Chat Box") { controller.toggleChat(id) }.state = controller.window(id)?.chatHidden == true ? .off : .on
            item("Auto · Complete") { store.setAutoComplete(!pane.isAutoComplete, pane: id, in: w.id) }.state = pane.isAutoComplete ? .on : .off
            _ = item("Restart & Resume Conversation") { store.start(pane, in: w.id, resume: true) }
        } else {
            _ = item("Restart Shell") { store.start(pane, in: w.id, resume: false) }
        }
        _ = item("Rename…") { controller.renaming = id }
        menu.addItem(.separator())
        if controller.canRemove(id) { _ = item("Take Off the Canvas") { controller.remove(id) } }
        _ = item("Close Pane") { controller.closePane(id) }
        return menu
    }
}

private final class ClosureMenuItem: NSMenuItem {
    private let run: () -> Void
    init(title: String, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { run() }
}

/// The header's text. Far out it's drawn larger, so it can still be read; as a chip it fills the window.
private final class CanvasLabel: NSView {
    var info = CanvasWindowView.Info() { didSet { if info != oldValue { needsDisplay = true } } }
    var scale = 1.0 { didSet { if scale != oldValue { needsDisplay = true } } }
    var trailing = 12.0 { didSet { if trailing != oldValue { needsDisplay = true } } }
    var asChip = false { didSet { if asChip != oldValue { needsDisplay = true } } }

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

    override func viewDidChangeBackingProperties() { needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        let t = AppTheme.current
        let cut = NSMutableParagraphStyle()
        cut.lineBreakMode = .byTruncatingTail
        func text(_ s: String, _ size: Double, _ weight: NSFont.Weight, _ color: NSColor, _ p: NSParagraphStyle = cut) -> NSAttributedString {
            NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color, .paragraphStyle: p])
        }
        let dim = t.termForeground.withAlphaComponent(0.6)
        if asChip {
            let wrap = NSMutableParagraphStyle()
            wrap.alignment = .center
            let size = min(12 / scale, bounds.height / 5)
            let s = NSMutableAttributedString(attributedString: text(info.title, size, .semibold, t.termForeground, wrap))
            if !info.status.label.isEmpty { s.append(text("\n" + info.status.label, size * 0.85, .medium, info.status.color, wrap)) }
            s.append(text("\n" + (info.kind == .pane ? "\(info.tool.label) · \(info.project)" : info.project), size * 0.8, .regular, dim, wrap))
            let r = bounds.insetBy(dx: size / 2, dy: size / 3)
            let h = min(s.boundingRect(with: r.size, options: .usesLineFragmentOrigin).height, r.height)
            s.draw(with: CGRect(x: r.minX, y: r.midY - h / 2, width: r.width, height: h), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            return
        }
        t.termForeground.withAlphaComponent(0.09).setFill()
        CGRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
        let width = bounds.width - trailing
        let single = scale < 0.6
        let size = single ? min(12 / scale, 24) : 13
        func symbol(_ name: String, _ points: Double, _ color: NSColor, x: Double, midY: Double) -> Double {
            guard let i = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: points, weight: .medium).applying(.init(paletteColors: [color]))) else { return 0 }
            i.draw(in: CGRect(x: x, y: midY - i.size.height / 2, width: i.size.width, height: i.size.height),
                   from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            return i.size.width
        }
        let icon = info.kind == .browser ? "globe" : info.kind == .note ? "note.text" : info.tool == .terminal ? "terminal" : "bubble.left.and.text.bubble.right"
        let x = 12 + symbol(icon, size, info.kind == .note ? CanvasStyle.amber : CanvasStyle.blue, x: 12, midY: bounds.height / 2) + size * 0.8
        let title = text(info.title, size, .semibold, t.termForeground)
        let status = text(info.status == .working && info.tool != .terminal ? "\(info.tool.label) running" : info.status.label, size * 0.88, .semibold, info.status.color)
        let statusWidth = status.size().width.rounded(.up) + size * 1.4
        let titleWidth = min(title.size().width.rounded(.up), max(width - x - statusWidth - 10, 20))
        let y = single ? (bounds.height - title.size().height) / 2 : 4
        title.draw(in: CGRect(x: x, y: y, width: titleWidth, height: title.size().height))
        if !info.status.label.isEmpty {
            var sx = x + titleWidth + 10
            let mid = y + title.size().height / 2
            if info.status == .working { sx += symbol("chart.bar.fill", size * 0.75, CanvasStyle.green, x: sx, midY: mid) + 4 }
            if info.status == .needsYou { sx += symbol("diamond.fill", size * 0.75, CanvasStyle.amber, x: sx, midY: mid) + 4 }
            status.draw(at: CGPoint(x: sx, y: y + size * 0.1))
        }
        guard !single else { return }
        if info.kind != .pane {
            text(info.project, 11, .regular, dim).draw(in: CGRect(x: x, y: 21, width: max(width - x, 0), height: 15))
            return
        }
        // Tool · project · ● branch
        var lx = x
        ToolLogo.image(info.tool, size: 13)
            .draw(in: CGRect(x: lx, y: 21.5, width: 13, height: 13), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        lx += 18
        let place = text("\(info.tool.label)   \(info.project)", 11, .regular, dim)
        place.draw(in: CGRect(x: lx, y: 21, width: max(width - lx, 0), height: 15))
        lx += place.size().width + 12
        if let b = info.branch, lx + 40 < width {
            CanvasStyle.blue.setFill()
            NSBezierPath(ovalIn: CGRect(x: lx, y: 26, width: 5, height: 5)).fill()
            NSAttributedString(string: b, attributes: [.font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular), .foregroundColor: dim, .paragraphStyle: cut])
                .draw(in: CGRect(x: lx + 10, y: 21, width: width - lx - 10, height: 15))
        }
    }
}

enum CanvasStyle {
    static let amber = AppTheme.hex(0xEBA13A), green = AppTheme.hex(0x3CCB7F), blue = AppTheme.hex(0x6AA5F8), coral = AppTheme.hex(0xF97C5F)
    /// Bars: nearly black in dark themes. Flat and opaque: live blur would cost GPU on every frame of a video behind it.
    @MainActor static var bar: NSColor { AppTheme.current.dark ? AppTheme.hex(0x17181B) : .windowBackgroundColor }
}

/// "Waiting for you": the question a pane stopped on, and buttons to answer it without opening the window.
private final class CanvasAskCard: NSView {
    static let height = 104.0
    var onApprove: () -> Void = {}, onDecline: () -> Void = {}, onOpen: () -> Void = {}
    var question = "" { didSet { if question != oldValue { needsDisplay = true } } }
    private let row = NSStackView()

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 1
        layer?.borderColor = CanvasStyle.amber.withAlphaComponent(0.45).cgColor
        layer?.backgroundColor = AppTheme.hex(0x211C14).cgColor
        row.spacing = 8
        for (title, fill, color, action) in [("Open", NSColor.clear, NSColor.white, #selector(open)), ("Decline", AppTheme.hex(0x3A1F1B), CanvasStyle.coral, #selector(decline)),
                                             ("Approve once", CanvasStyle.coral, NSColor.black, #selector(approve))] {
            let b = NSButton(title: title, target: self, action: action)
            b.isBordered = false
            b.wantsLayer = true
            b.layer?.cornerRadius = 6
            b.layer?.backgroundColor = fill.cgColor
            b.layer?.borderWidth = fill == .clear ? 1 : 0
            b.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
            b.attributedTitle = NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: color])
            b.widthAnchor.constraint(equalToConstant: b.attributedTitle.size().width + 22).isActive = true
            b.heightAnchor.constraint(equalToConstant: 24).isActive = true
            row.addArrangedSubview(b)
        }
        addSubview(row)
    }
    required init?(coder: NSCoder) { nil }

    @objc private func approve() { onApprove() }
    @objc private func decline() { onDecline() }
    @objc private func open() { onOpen() }

    override func setFrameSize(_ s: NSSize) {
        super.setFrameSize(s)
        let f = row.fittingSize
        row.frame = CGRect(x: s.width - f.width - 12, y: s.height - f.height - 10, width: f.width, height: f.height)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSAttributedString(string: "◆  Waiting for you", attributes: [.font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold), .foregroundColor: CanvasStyle.amber])
            .draw(at: CGPoint(x: 12, y: 10))
        NSAttributedString(string: question, attributes: [.font: NSFont.systemFont(ofSize: 12.5), .foregroundColor: NSColor.white])
            .draw(with: CGRect(x: 12, y: 28, width: bounds.width - 24, height: 34), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}

import AppKit
import SwiftUI

/// One pane on the board: a header, and under it the live terminal or a picture of its text.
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
    }

    static let headerHeight = 40.0
    /// Around the terminal: room to grab an edge.
    static let margin = 10.0

    let id: UUID
    private unowned let surface: CanvasSurfaceView
    private var controller: CanvasController { surface.controller }
    private let label = CanvasLabel()
    private let body = NSView()
    private let picture = CALayer()
    private let buttons = NSStackView()
    /// The question it waits on, with its answers. Not over the focused window: there the terminal shows it.
    private let card = CanvasAskCard()
    private(set) var session: TerminalSession?
    private var detail = CanvasDetail.hidden
    private var scale = 1.0, backing = 1.0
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

    init(id: UUID, surface: CanvasSurfaceView) {
        self.id = id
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
        for v in [label, body, card, buttons] as [NSView] { addSubview(v) }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)

        buttons.spacing = 4
        card.onApprove = { [weak self] in if let self { self.controller.answer(self.id, approve: true) } }
        card.onDecline = { [weak self] in if let self { self.controller.answer(self.id, approve: false) } }
        card.onOpen = { [weak self] in self?.fly() }
        card.isHidden = true
        for (symbol, tip, action) in [("arrow.up.left.and.arrow.down.right", "Go to this window (again: back)", #selector(fly)),
                                      ("ellipsis", "Pane options", #selector(menuPressed)),
                                      ("xmark", "Take off the canvas (the pane keeps running)", #selector(takeOff))] {
            let b = NSButton(image: symbol == "ellipsis" ? .verticalEllipsis : NSImage(systemSymbolName: symbol, accessibilityDescription: tip) ?? NSImage(), target: self, action: action)
            b.isBordered = false
            b.toolTip = tip
            b.contentTintColor = .secondaryLabelColor
            b.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
            b.widthAnchor.constraint(equalToConstant: 22).isActive = true
            buttons.addArrangedSubview(b)
        }
        registerForDraggedTypes([.fileURL])
        style()
    }

    required init?(coder: NSCoder) { nil }

    // MARK: Layout

    private var boardFrame = CGRect.zero
    private var dragFrame: CGRect?

    func place(_ frame: CGRect, scale: Double, backing: Double) {
        guard dragFrame == nil else { return }
        guard frame != boardFrame || scale != self.scale || backing != self.backing else { return }
        boardFrame = frame
        self.scale = scale
        self.backing = backing
        self.frame = frame
        label.scale = scale
        arrange()
        style()
        // What AppKit recorded at the old zoom has its rows rounded to that zoom's pixels.
        if isLive { session?.view.needsDisplay = true }
    }

    /// On a whole pixel at this zoom, so text isn't smeared over two.
    private func pixel(_ v: Double) -> Double { (v * scale * backing).rounded() / (scale * backing) }

    private var bodySize: CGSize { CGSize(width: boardFrame.width - 2 * Self.margin, height: boardFrame.height - Self.headerHeight - 2 * Self.margin) }

    private func arrange() {
        label.frame = detail == .chip ? bounds : CGRect(x: 0, y: 0, width: bounds.width, height: Self.headerHeight)
        body.frame = CGRect(origin: CGPoint(x: pixel(Self.margin), y: pixel(Self.headerHeight + 6)), size: bodySize)
        picture.frame = body.bounds
        let s = buttons.fittingSize
        buttons.frame = CGRect(x: bounds.width - s.width - 10, y: (Self.headerHeight - s.height) / 2, width: s.width, height: s.height)
        label.trailing = buttons.isHidden ? 12 : s.width + 18
        let h = CanvasAskCard.height
        card.frame = CGRect(x: 14, y: bounds.height - h - 14, width: max(bounds.width - 28, 100), height: h)
        if isLive, let t = session?.view, t.superview === body, t.frame != body.bounds {
            t.frame = body.bounds
        }
    }

    private func style() {
        let t = AppTheme.current
        layer?.backgroundColor = t.termBackground.cgColor
        let asking = info.status == .needsYou
        layer?.borderColor = (asking ? CanvasStyle.amber : info.focused ? t.accent : NSColor.gray.withAlphaComponent(0.3)).cgColor
        // As thick on screen at any zoom.
        layer?.borderWidth = (asking || info.focused ? 2 : 1) / min(scale, 1)
        let readable = detail != .chip && scale >= 0.6, hidden = buttons.isHidden
        buttons.isHidden = !(readable && (hovered || info.focused))
        card.isHidden = !(readable && asking && !info.focused)
        card.question = info.question ?? ""
        if hidden != buttons.isHidden { arrange() }
    }

    func themeChanged() {
        style()
        label.needsDisplay = true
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
        arrange()
        style()
        label.asChip = new == .chip
        if new == .preview { refreshPreview() }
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
        guard detail == .preview, let session else { return }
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
        let m = min(8 / min(scale, 1), 20)
        var e: Edges = []
        if p.x < m { e.insert(.left) } else if p.x > bounds.width - m { e.insert(.right) }
        if p.y < m / 2 { e.insert(.top) } else if p.y > bounds.height - m { e.insert(.bottom) }
        return e
    }

    /// Only the focused window's terminal gets the mouse: elsewhere a click focuses and a drag moves the window.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        if hit is NSButton { return hit }
        let p = convert(point, from: superview)
        if hit.isDescendant(of: body), hit !== body, info.focused, isLive, edges(at: p).isEmpty { return hit }
        return self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var drag: (edges: Edges, start: CGPoint, frame: CGRect)?

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            controller.focus(id)
            return controller.fly(to: id, toggle: true)
        }
        drag = (edges(at: convert(event.locationInWindow, from: nil)), event.locationInWindow, boardFrame)
        controller.focus(id)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let d = drag else { return }
        let dx = (event.locationInWindow.x - d.start.x) / scale, dy = (d.start.y - event.locationInWindow.y) / scale
        guard dragFrame != nil || hypot(dx, dy) * scale > 3 else { return }
        dragFrame = Self.dragged(d.frame, dx: dx, dy: dy, edges: d.edges)
        boardFrame = dragFrame ?? boardFrame
        frame = boardFrame
        // The terminal takes its new size once, when you let go.
        label.frame.size.width = bounds.width
        buttons.frame.origin.x = bounds.width - buttons.frame.width - 10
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
        drag = nil
        guard let f = dragFrame else { return }
        dragFrame = nil
        boardFrame = .zero   // placed again, terminal included
        controller.move(id, to: f)
        window?.invalidateCursorRects(for: self)
    }

    override func rightMouseDown(with event: NSEvent) { NSMenu.popUpContextMenu(makeMenu(), with: event, for: self) }

    override func resetCursorRects() {
        guard detail != .chip, detail != .hidden else { return }
        let m = min(8 / min(scale, 1), 20), w = bounds.width, h = bounds.height
        addCursorRect(CGRect(x: 0, y: m, width: m, height: h - 2 * m), cursor: .frameResize(position: .left, directions: .all))
        addCursorRect(CGRect(x: w - m, y: m, width: m, height: h - 2 * m), cursor: .frameResize(position: .right, directions: .all))
        addCursorRect(CGRect(x: m, y: h - m, width: w - 2 * m, height: m), cursor: .frameResize(position: .bottom, directions: .all))
        addCursorRect(CGRect(x: w - m, y: h - m, width: m, height: m), cursor: .frameResize(position: .bottomRight, directions: .all))
        addCursorRect(CGRect(x: 0, y: h - m, width: m, height: m), cursor: .frameResize(position: .bottomLeft, directions: .all))
    }

    // MARK: Files dropped on the window

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty, let store = controller.store else { return false }
        if info.tool == .terminal { session?.send(urls.map { Shell.quote($0.path) }.joined(separator: " ") + " ") } else { store.composer(id).attach(urls) }
        controller.focus(id)
        return true
    }

    // MARK: Actions

    @objc private func fly() { controller.focus(id); controller.fly(to: id, toggle: true) }
    @objc private func takeOff() { controller.remove(id) }
    @objc private func menuPressed(_ sender: NSButton) { makeMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height), in: sender) }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func item(_ title: String, _ action: @escaping () -> Void) -> NSMenuItem {
            let i = ClosureMenuItem(title: title, run: action)
            menu.addItem(i)
            return i
        }
        guard let store = controller.store, let (w, pane) = controller.locate(id) else { return menu }
        let id = id, controller = controller
        if pane.tool != .terminal {
            item("Auto · Complete") { store.setAutoComplete(!pane.isAutoComplete, pane: id, in: w.id) }.state = pane.isAutoComplete ? .on : .off
            _ = item("Restart & Resume Conversation") { store.start(pane, in: w.id, resume: true) }
        } else {
            _ = item("Restart Shell") { store.start(pane, in: w.id, resume: false) }
        }
        _ = item("Rename…") { controller.renaming = id }
        menu.addItem(.separator())
        _ = item("Take Off the Canvas") { controller.remove(id) }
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
            s.append(text("\n\(info.tool.label) · \(info.project)", size * 0.8, .regular, dim, wrap))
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
        let x = 12 + symbol(info.tool == .terminal ? "terminal" : "bubble.left.and.text.bubble.right", size, CanvasStyle.blue, x: 12, midY: bounds.height / 2) + size * 0.8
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
        // Tool · project · ● branch
        var lx = x
        lx += symbol(info.tool.symbol, 9, NSColor(toolColor(info.tool)), x: lx, midY: 28) + 5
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

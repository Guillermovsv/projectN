import AppKit
import Combine
import SwiftUI

/// The board itself. AppKit, because live terminals are AppKit views and the Store changes far too often to rebuild
/// every window from SwiftUI.
///
/// Zooming scales `world`'s bounds: windows keep their size in points, so a terminal never changes columns and the CLI
/// never redraws, while its text is drawn sharp at the new zoom. During a gesture only `stage`'s layer is transformed (the
/// GPU moves and stretches what's there); the real zoom is applied once, when it ends.
final class CanvasSurfaceView: NSView {
    private final class Flipped: NSView { override var isFlipped: Bool { true } }
    /// The rectangle you draw around windows to pick them.
    private final class Marquee: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) {
            AppTheme.current.accent.withAlphaComponent(0.14).setFill()
            bounds.fill()
            AppTheme.current.accent.setStroke()
            NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5)).stroke()
        }
    }

    let controller: CanvasController
    private let background = CanvasBackgroundView()
    private let stage: NSView = Flipped()
    private let world: NSView = Flipped()
    private(set) var windowViews: [UUID: CanvasWindowView] = [:]
    /// What `world` shows; `camera` runs ahead of it during a zoom.
    private var applied = CanvasCamera()
    private(set) var camera: CanvasCamera
    private var details: [UUID: CanvasDetail] = [:]
    private var commitWork: DispatchWorkItem?
    private var settled: DispatchWorkItem?
    private var zoomAnchor = CGPoint.zero
    private let marquee = Marquee()
    let chatLayer = CanvasChatLayer()
    private var dropTarget: UUID?
    private var marqueeStart: CGPoint?
    private var published: CFTimeInterval = 0

    private var monitor: Any?
    private var timer: Timer?
    private var storeChanges: AnyCancellable?
    private var tickCount = 0
    private var theme = AppTheme.current.id

    private var flight: (from: CanvasCamera, to: CanvasCamera, start: CFTimeInterval)?
    private var link: CADisplayLink?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(controller: CanvasController) {
        self.controller = controller
        camera = controller.board.camera
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        for v in [background, stage] as [NSView] { v.autoresizingMask = [.width, .height]; addSubview(v) }
        stage.wantsLayer = true
        world.wantsLayer = true
        stage.addSubview(world)
        marquee.isHidden = true
        chatLayer.autoresizingMask = [.width, .height]
        addSubview(chatLayer)
        addSubview(marquee)
        background.openLink = { [weak controller] in controller?.addBrowser($0.absoluteString) }
        // Later: the video can stop while SwiftUI is laying out.
        background.pausedChanged = { [weak controller] paused in DispatchQueue.main.async { controller?.backgroundPaused = paused } }
        controller.surface = self
    }

    required init?(coder: NSCoder) { nil }

    // MARK: Coming and going

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return tearDown() }
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify, .smartMagnify, .otherMouseDragged, .keyDown, .leftMouseDown]) { [weak self] e in
            guard let self else { return e }
            return MainActor.assumeIsolated { self.intercept(e) } ? nil : e
        }
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        // The Store announces changes before making them, and often many at once.
        storeChanges = controller.store?.objectWillChange
            .throttle(for: .milliseconds(80), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.controller.dropClosedPanes(); self?.controller.syncPanes(); self?.sync() } }
        applyBackground()
        readBranches()
    }

    /// Nothing stays behind: terminals go back to the Store, pictures and the video are freed.
    func tearDown() {
        if controller.surface === self { controller.useBackground(false) }
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        timer?.invalidate()
        timer = nil
        storeChanges = nil
        link?.invalidate()
        link = nil
        flight = nil
        commitWork?.cancel()
        dropViews()
        if controller.surface === self { controller.surface = nil; controller.snapshots = [:] }
    }

    private func dropViews() {
        windowViews.values.forEach { $0.flush(); $0.show(.hidden, session: nil); $0.updateChat(nil, workspaceID: nil); $0.removeFromSuperview() }
        windowViews = [:]
        details = [:]
    }

    /// Anything typed that hasn't reached the board yet.
    func flush() { windowViews.values.forEach { $0.flush() } }

    /// Another board is on screen now.
    func boardChanged() {
        controller.useBackground(false)
        link?.invalidate()
        link = nil
        flight = nil
        dropViews()
        camera = controller.board.camera
        controller.view.camera = camera
        commit()
        readBranches()
    }

    func applyBackground() { background.apply(controller.file.background) }

    func pauseBackground(_ paused: Bool) { background.setPaused(paused) }

    func useBackground(_ on: Bool) {
        if on { stopFlight(); window?.makeFirstResponder(self) }
        stage.isHidden = on
        chatLayer.isHidden = on
        marquee.isHidden = true
        background.setInteractive(on)
        if !on { window?.makeFirstResponder(self) }
    }

    override func layout() {
        super.layout()
        background.frame = bounds
        stage.frame = bounds
        chatLayer.frame = bounds
        if controller.view.viewport != bounds.size {
            // Published: not while SwiftUI is laying out.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.controller.view.viewport = self.bounds.size
                if self.controller.needsFit { self.controller.fitAll() }
            }
        }
        commit()
    }

    // MARK: Camera

    private func setCamera(_ c: CanvasCamera) {
        windowViews.values.forEach { $0.dockChat() }
        camera = c
        // The zoom readout and minimap follow a gesture a few times a second; `commit` gives them the final value.
        let now = CACurrentMediaTime()
        if now - published > 0.08 { published = now; controller.view.camera = c }
        let k = c.scale / applied.scale
        var dx = (applied.x - c.x) * c.scale, dy = (applied.y - c.y) * c.scale
        if k == 1, flight == nil {
            // Far enough for other windows to come into view.
            if max(abs(dx), abs(dy)) > CanvasLayout.margin * 0.8 { return commit() }
            let px = Double(window?.backingScaleFactor ?? 1)
            dx = (dx * px).rounded() / px
            dy = (dy * px).rounded() / px
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stage.layer?.sublayerTransform = CATransform3DMakeAffineTransform(
            CGAffineTransform(a: k, b: 0, c: 0, d: k, tx: dx, ty: dy))
        CATransaction.commit()
        // Windows coming into view while zooming out show at once, as they last were.
        let view = c.visible(bounds.size)
        for w in controller.windows { if let v = windowViews[w.id], v.isHidden, w.frame.intersects(view) { v.show(.chip, session: nil); details[w.id] = .chip } }
    }

    /// Applies the camera for real: text redrawn at this zoom, windows given their detail.
    private func commit() {
        commitWork?.cancel()
        commitWork = nil
        guard bounds.width > 0, bounds.height > 0 else { return }
        camera = camera.aligned(backing: Double(window?.backingScaleFactor ?? 1))
        applied = camera
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stage.layer?.sublayerTransform = CATransform3DIdentity
        if world.frame != stage.bounds { world.frame = stage.bounds }
        let visible = camera.visible(bounds.size)
        if world.bounds != visible { world.bounds = visible }
        sync()
        windowViews.values.forEach { $0.placeChat() }
        CATransaction.commit()
        if controller.view.camera != camera || controller.board.camera != camera {
            let c = camera
            settled?.cancel()
            let work = DispatchWorkItem { [controller] in
                MainActor.assumeIsolated {
                    if controller.view.camera != c { controller.view.camera = c }
                    controller.cameraSettled(c)
                }
            }
            settled = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
        }
    }

    /// Once the gesture stops.
    private func settle() {
        commitWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let rest = CanvasCamera.restingScale(self.camera.scale)
                if rest != self.camera.scale { self.camera = self.camera.zoomed(to: rest, around: self.zoomAnchor) }
                self.commit()
            }
        }
        commitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16, execute: work)
    }

    private func zoom(by factor: Double, around p: CGPoint) {
        stopFlight()
        zoomAnchor = p
        setCamera(camera.zoomed(to: camera.scale * factor, around: p))
        settle()
    }

    private func pan(_ d: CGSize) {
        stopFlight()
        setCamera(camera.panned(by: d))
        settle()
    }

    func fly(to c: CanvasCamera) {
        // Going somewhere on the board brings the windows back.
        controller.useBackground(false)
        commitWork?.cancel()
        guard window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            flight = nil
            camera = c
            return commit()
        }
        flight = (camera, c, CACurrentMediaTime())
        if link == nil {
            link = displayLink(target: self, selector: #selector(flightStep))
            link?.add(to: .main, forMode: .common)
        }
    }

    private func stopFlight() {
        guard flight != nil else { return }
        flight = nil
        link?.invalidate()
        link = nil
        commit()
    }

    @objc private func flightStep() {
        guard let f = flight else { return }
        let t = min((CACurrentMediaTime() - f.start) / 0.3, 1), e = 1 - pow(1 - t, 3)
        if t >= 1 {
            camera = f.to
            return stopFlight()
        }
        // The middle of the view travels in a straight line while the zoom changes evenly.
        let s = f.from.scale * pow(f.to.scale / f.from.scale, e)
        let a = f.from.visible(bounds.size), b = f.to.visible(bounds.size)
        let x = a.midX + (b.midX - a.midX) * e, y = a.midY + (b.midY - a.midY) * e
        setCamera(CanvasCamera(x: x - bounds.width / s / 2, y: y - bounds.height / s / 2, scale: s))
    }

    // MARK: Events

    private enum Scroll { case board, terminal }
    /// A scroll stays with what it started on, also while it coasts.
    private var scrolling: (target: Scroll, at: TimeInterval)?

    /// True when the board used the event.
    func intercept(_ e: NSEvent) -> Bool {
        guard let window, e.window === window, window.attachedSheet == nil else { return false }
        if controller.usingBackground {
            // Everything is the video's, except esc.
            guard e.type == .keyDown, e.keyCode == 53 else { return false }
            controller.useBackground(false)
            return true
        }
        if e.type == .keyDown { return selectionKey(e) || newLine(e) }
        guard let content = window.contentView, let hit = content.hitTest(content.superview?.convert(e.locationInWindow, from: nil) ?? e.locationInWindow),
              hit === self || hit.isDescendant(of: self) else { return false }
        let p = convert(e.locationInWindow, from: nil)
        switch e.type {
        case .leftMouseDown:
            // A click in a chat box makes its window the focused one; the chat box gets the click.
            if !e.modifierFlags.contains(.shift), let w = windowViews.values.first(where: { $0.isChat(hit) }) { controller.focus(w.id, typing: false) }
            return false
        case .magnify:
            zoom(by: 1 + e.magnification, around: p)
            return true
        case .smartMagnify:
            if let id = windowID(at: p) { controller.focus(id); controller.fly(to: id, toggle: true) }
            return true
        case .otherMouseDragged:
            if hit is CanvasWindowView || hit === self { pan(CGSize(width: e.deltaX, height: e.deltaY)); return true }
            return false
        case .scrollWheel:
            let precise = e.hasPreciseScrollingDeltas
            if e.modifierFlags.contains(.command) {
                let d = precise ? e.scrollingDeltaY * 0.01 : (e.scrollingDeltaY > 0 ? 0.12 : e.scrollingDeltaY < 0 ? -0.12 : 0)
                if e.momentumPhase.isEmpty, d != 0 { zoom(by: exp(d), around: p) }
                return true
            }
            let fresh = e.phase == .began || (e.phase.isEmpty && e.momentumPhase.isEmpty && e.timestamp - (scrolling?.at ?? 0) > 0.3)
            if fresh || scrolling == nil {
                let overFocused = controller.focusedID.flatMap { windowViews[$0] }.map { $0.isLive && hit !== $0 && (hit.isDescendant(of: $0) || $0.isChat(hit)) } ?? false
                scrolling = (overFocused ? .terminal : .board, e.timestamp)
            }
            scrolling?.at = e.timestamp
            guard scrolling?.target == .board else { return false }
            let k = precise ? 1.0 : 24.0
            pan(CGSize(width: e.scrollingDeltaX * k, height: e.scrollingDeltaY * k))
            return true
        default: return false
        }
    }

    /// With windows picked and nothing being typed: ⌫ takes them off, esc lets them go.
    private func selectionKey(_ e: NSEvent) -> Bool {
        guard !controller.selection.isEmpty, window?.firstResponder === self else { return false }
        if e.keyCode == 53 { controller.select([]); return true }
        if e.keyCode == 51 || e.keyCode == 117 { controller.removeCurrent(); return true }
        return false
    }

    /// ⇧⏎ in an agent's terminal: a new line (see SpaceView, which does it for the space on screen).
    private func newLine(_ e: NSEvent) -> Bool {
        guard e.keyCode == 36 || e.keyCode == 76, e.modifierFlags.intersection([.shift, .option, .control, .command]) == .shift,
              let typing = window?.firstResponder as? NSView, typing.isDescendant(of: self),
              let session = controller.focusedID.flatMap({ controller.store?.runtimes[$0] }), session.view === typing,
              session.shiftReturnInsertsNewline else { return false }
        session.send("\u{1b}\r")
        return true
    }

    private func windowID(at p: CGPoint) -> UUID? {
        let b = camera.boardPoint(p)
        return controller.shownWindows.last { $0.frame.contains(b) }?.id
    }

    override func mouseDown(with event: NSEvent) {
        if controller.usingBackground { return }
        controller.focus(nil)
        window?.makeFirstResponder(self)
        if event.modifierFlags.contains(.shift) {
            marqueeStart = convert(event.locationInWindow, from: nil)
            return
        }
        controller.select([])
        if event.clickCount == 2 { controller.fitAll() }
    }

    override func mouseDragged(with event: NSEvent) {
        if controller.usingBackground { return }
        if let a = marqueeStart {
            let b = convert(event.locationInWindow, from: nil)
            marquee.frame = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
            marquee.isHidden = false
            marquee.needsDisplay = true
            let p = camera.boardPoint(marquee.frame.origin)
            let r = CGRect(x: p.x, y: p.y, width: marquee.frame.width / camera.scale, height: marquee.frame.height / camera.scale)
            let inside = Set(controller.windows.filter { $0.frame.intersects(r) }.map(\.id))
            if inside != controller.selection { controller.select(inside) }
            return
        }
        NSCursor.closedHand.set()
        pan(CGSize(width: event.deltaX, height: event.deltaY))
    }

    override func mouseUp(with event: NSEvent) {
        marqueeStart = nil
        marquee.isHidden = true
        NSCursor.arrow.set()
    }

    /// The other selected windows follow the one being dragged (nil: back, before they're really moved).
    func nudgeSelection(_ d: CGSize?) {
        for id in controller.selection { if let v = windowViews[id] { if let d { v.nudge(d) } else { v.settleNudge() } } }
    }

    /// A window is being dragged with the pointer at `p` (on the board): the one under it offers to take it.
    func hoverDrop(_ source: UUID, at p: CGPoint) {
        let target = controller.shownWindows.last { $0.id != source && $0.frame.contains(p) }?.id
        if target != dropTarget { dropTarget.flatMap { windowViews[$0] }?.endDrop() }
        dropTarget = target
        // See-through while it's over another, so both choices can be read.
        windowViews[source]?.alphaValue = target == nil ? 1 : 0.3
        if let target { windowViews[target]?.offerDrop(context: controller.canShare(source, with: target), at: p) }
    }

    func takeDrop() -> (target: UUID, action: CanvasDropAction)? {
        windowViews.values.forEach { $0.alphaValue = 1 }
        guard let id = dropTarget, let v = windowViews[id] else { dropTarget = nil; return nil }
        let action = v.dropAction
        v.endDrop()
        dropTarget = nil
        return (id, action)
    }

    func chatKeyboard(_ id: UUID) { windowViews[id]?.focusChat() }

    func typeInto(_ id: UUID) {
        controller.useBackground(false)
        DispatchQueue.main.async { [weak self] in self?.windowViews[id]?.takeKeyboard() }
    }

    // MARK: Windows

    /// Brings the window views in line with the board and the Store. Cheap when nothing changed.
    func sync() {
        guard window != nil, bounds.width > 0, let store = controller.store else { return }
        let windows = controller.shownWindows
        let ids = Set(windows.map(\.id))
        for (id, v) in windowViews where !ids.contains(id) {
            v.show(.hidden, session: nil)
            // The chat box may be floating over the board, outside the window: it has to be taken away too.
            v.updateChat(nil, workspaceID: nil)
            v.removeFromSuperview()
            windowViews[id] = nil
            details[id] = nil
        }
        if windows.contains(where: { windowViews[$0.id] == nil }) { readBranches() }
        for w in windows where windowViews[w.id] == nil {
            let v = CanvasWindowView(id: w.id, kind: w.type, surface: self)
            windowViews[w.id] = v
            world.addSubview(v)
        }
        // Mid-zoom the sizes on screen are about to change: wait for the end.
        if applied == camera, flight == nil {
            details = CanvasLayout.details(windows, camera: camera, viewport: bounds.size, focused: controller.focusedID,
                                           running: Set(store.runtimes.keys), current: details)
        }
        let stacked = windows.compactMap { windowViews[$0.id] }
        if world.subviews != stacked {
            // Reordering must not re-add a view: its terminal would lose the keyboard.
            var place: [ObjectIdentifier: Int] = [:]
            for (i, v) in stacked.enumerated() { place[ObjectIdentifier(v)] = i }
            withUnsafeMutablePointer(to: &place) { p in
                world.sortSubviews({ a, b, ctx in
                    let place = ctx!.assumingMemoryBound(to: [ObjectIdentifier: Int].self).pointee
                    let x = place[ObjectIdentifier(a)] ?? 0, y = place[ObjectIdentifier(b)] ?? 0
                    return x < y ? .orderedAscending : x > y ? .orderedDescending : .orderedSame
                }, context: p)
            }
        }
        if theme != AppTheme.current.id {
            theme = AppTheme.current.id
            windowViews.values.forEach { $0.themeChanged() }
            applyBackground()
        }
        let backing = Double(window?.backingScaleFactor ?? 1)
        let located = Dictionary(store.state.workspaces.flatMap { w in w.spaces.flatMap { $0.panes.map { ($0.id, (w.id, $0)) } } }, uniquingKeysWith: { a, _ in a })
        for w in windows {
            guard let v = windowViews[w.id] else { continue }
            let found = w.type == .pane ? located[w.id] : nil
            if w.type == .pane, found == nil { continue }
            let chat = found.map { controller.chatShown && w.chatHidden != true && $0.1.tool != .terminal } == true
            // Before placing: it takes room from the terminal.
            v.updatePrompt(found?.1)
            v.place(w.frame, scale: applied.scale, backing: backing,
                    chat: chat ? CanvasLayout.chat(w.chat, available: w.frame.height - CanvasWindowView.headerHeight
                        - (found?.1.tool == .terminal ? 0 : CanvasWindowView.promptHeight) - 2 * CanvasWindowView.margin) : 0)
            var i = found.map { info($0.1, store: store, chat: chat) } ?? info(w)
            i.selected = controller.selection.contains(w.id)
            i.expanded = controller.expanded?.id == w.id
            v.info = i
            v.show(details[w.id] ?? .hidden, session: w.type == .pane ? store.runtimes[w.id] : nil)
            v.updateChat(found?.1, workspaceID: found?.0)
        }
        let live = Set(details.filter { $0.value == .live }.keys)
        if live != controller.liveIDs {
            DispatchQueue.main.async { [controller, weak self] in
                guard self?.window != nil else { return }
                controller.setLive(live)
                controller.trimBrowsers(live: live)
            }
        }
    }

    /// A web page's or note's header.
    private func info(_ w: CanvasWindow) -> CanvasWindowView.Info {
        var i = CanvasWindowView.Info(kind: w.type)
        i.focused = controller.focusedID == w.id
        if w.type == .note {
            let first = (w.text ?? "").split(separator: "\n").first.map { String($0.prefix(80)) }
            i.title = first?.trimmingCharacters(in: .whitespaces) ?? "Note"
            i.project = "Note"
        } else {
            let tab = controller.browsers[w.id]
            let address = tab.map(\.savedURL).flatMap { $0.isEmpty ? nil : $0 } ?? w.text ?? ""
            i.title = tab.map(\.title).flatMap { $0.isEmpty ? nil : $0 } ?? URL(string: address)?.host ?? "Web page"
            i.project = address.isEmpty ? "No page yet" : address
        }
        return i
    }

    private func info(_ p: Pane, store: Store, chat: Bool) -> CanvasWindowView.Info {
        let project = store.project(p.projectID), session = store.runtimes[p.id]
        var status = CanvasWindowView.Status.asleep, question: String?
        if let session {
            switch session.activity {
            case _ where !session.isRunning: status = .exited
            case .needsInput(let q): status = .needsYou; question = [q, session.promptContext].compactMap { $0 }.joined(separator: "\n")
            case .working: status = .working
            default: status = .idle
            }
        } else if store.hasPendingLaunch(p.id) { status = .starting }
        var info = CanvasWindowView.Info(title: store.paneTitle(p), project: project?.name ?? "?", branch: controller.branch(of: p), question: question,
                                         status: status, tool: p.tool, focused: controller.focusedID == p.id)
        if chat {
            let o = LaunchCatalog.summary(LaunchCatalog.explicit(p.launchOptions, tool: p.tool, settings: store.settings), tool: p.tool, settings: store.settings)
            info.placeholder = "Message \(p.tool.label)… (@ to tag)"
            info.options = (p.tool == .cursor ? [o.model, o.permission] : [o.model, o.effort, o.permission]).joined(separator: "   ·   ")
        }
        return info
    }

    private func tick() {
        guard window?.occlusionState.contains(.visible) == true else { return }
        tickCount += 1
        if tickCount % 10 == 0 { readBranches() }
        sync()
        windowViews.values.forEach { $0.refreshPreview() }
    }

    private func readBranches() {
        guard let store = controller.store else { return }
        let paths = Set(controller.windows.compactMap { w in controller.locate(w.id).flatMap { $0.pane.directory ?? store.project($0.pane.projectID)?.path } })
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let found = Dictionary(uniqueKeysWithValues: paths.compactMap { p in GitBranch.of(p).map { (p, $0) } })
            DispatchQueue.main.async { if let self, self.controller.branches != found { self.controller.branches = found; self.sync() } }
        }
    }

    var scale: Double { applied.scale }
}

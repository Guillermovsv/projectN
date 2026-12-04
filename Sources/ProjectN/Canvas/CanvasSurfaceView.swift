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
        controller.surface = self
    }

    required init?(coder: NSCoder) { nil }

    // MARK: Coming and going

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return tearDown() }
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify, .smartMagnify, .otherMouseDragged, .keyDown]) { [weak self] e in
            guard let self else { return e }
            return MainActor.assumeIsolated { self.intercept(e) } ? nil : e
        }
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        // The Store announces changes before making them, and often many at once.
        storeChanges = controller.store?.objectWillChange
            .throttle(for: .milliseconds(80), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.controller.dropClosedPanes(); self?.sync() } }
        applyBackground()
        readBranches()
    }

    /// Nothing stays behind: terminals go back to the Store, pictures and the video are freed.
    func tearDown() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        timer?.invalidate()
        timer = nil
        storeChanges = nil
        link?.invalidate()
        link = nil
        flight = nil
        commitWork?.cancel()
        windowViews.values.forEach { $0.show(.hidden, session: nil); $0.removeFromSuperview() }
        windowViews = [:]
        details = [:]
        if controller.surface === self { controller.surface = nil }
    }

    func applyBackground() { background.apply(controller.file.background) }

    override func layout() {
        super.layout()
        background.frame = bounds
        stage.frame = bounds
        if controller.view.viewport != bounds.size {
            // Published: not while SwiftUI is laying out.
            DispatchQueue.main.async { [weak self] in if let self { self.controller.view.viewport = self.bounds.size } }
        }
        commit()
    }

    // MARK: Camera

    private func setCamera(_ c: CanvasCamera) {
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
        if e.type == .keyDown { return newLine(e) }
        guard let content = window.contentView, let hit = content.hitTest(content.superview?.convert(e.locationInWindow, from: nil) ?? e.locationInWindow),
              hit === self || hit.isDescendant(of: self) else { return false }
        let p = convert(e.locationInWindow, from: nil)
        switch e.type {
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
                let overFocused = controller.focusedID.flatMap { windowViews[$0] }.map { $0.isLive && hit !== $0 && hit.isDescendant(of: $0) } ?? false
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
        return controller.windows.last { $0.frame.contains(b) }?.id
    }

    override func mouseDown(with event: NSEvent) {
        controller.focus(nil)
        window?.makeFirstResponder(self)
        if event.clickCount == 2 { controller.fitAll() }
    }

    override func mouseDragged(with event: NSEvent) {
        NSCursor.closedHand.set()
        pan(CGSize(width: event.deltaX, height: event.deltaY))
    }

    override func mouseUp(with event: NSEvent) { NSCursor.arrow.set() }

    func typeInto(_ id: UUID) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let v = self.windowViews[id], v.isLive, let t = v.session?.view else { return }
            self.window?.makeFirstResponder(t)
        }
    }

    // MARK: Windows

    /// Brings the window views in line with the board and the Store. Cheap when nothing changed.
    func sync() {
        guard window != nil, bounds.width > 0, let store = controller.store else { return }
        let windows = controller.windows
        let ids = Set(windows.map(\.id))
        for (id, v) in windowViews where !ids.contains(id) {
            v.show(.hidden, session: nil)
            v.removeFromSuperview()
            windowViews[id] = nil
            details[id] = nil
        }
        if windows.contains(where: { windowViews[$0.id] == nil }) { readBranches() }
        for w in windows where windowViews[w.id] == nil {
            let v = CanvasWindowView(id: w.id, surface: self)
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
        let located = Dictionary(store.state.workspaces.flatMap { w in w.spaces.flatMap { $0.panes.map { ($0.id, $0) } } }, uniquingKeysWith: { a, _ in a })
        for w in windows {
            guard let v = windowViews[w.id], let pane = located[w.id] else { continue }
            v.place(w.frame, scale: applied.scale, backing: backing)
            v.info = info(pane, store: store)
            v.show(details[w.id] ?? .hidden, session: store.runtimes[w.id])
        }
        let live = Set(details.filter { $0.value == .live }.keys)
        if live != controller.liveIDs { DispatchQueue.main.async { [controller, weak self] in if self?.window != nil { controller.setLive(live) } } }
    }

    private func info(_ p: Pane, store: Store) -> CanvasWindowView.Info {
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
        return .init(title: store.paneTitle(p), project: project?.name ?? "?", branch: controller.branch(of: p), question: question, status: status,
                     tool: p.tool, focused: controller.focusedID == p.id)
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

import AppKit
import Combine
import SwiftUI
import WebKit

/// The camera as the zoom control and minimap see it (apart, so a pinch doesn't redraw every bar).
@MainActor final class CanvasCameraState: ObservableObject {
    @Published var camera = CanvasCamera()
    @Published var viewport = CGSize.zero
}

/// The board: which panes are on it, where, and what's focused. Windows only point at panes; the Store owns those, so
/// the same session also shows in its workspace.
@MainActor
final class CanvasController: ObservableObject {
    static let shared = CanvasController()

    @Published private(set) var file: CanvasFile { didSet { if file != oldValue { scheduleSave() } } }
    @Published private(set) var focusedID: UUID?
    /// Windows picked together (⇧-click, or ⇧-drag around them): they move, tidy and leave as one.
    @Published private(set) var selection: Set<UUID> = []
    /// Panes whose terminal is live right now.
    @Published private(set) var liveIDs: Set<UUID> = []
    /// The window shown large for now. Its own place and size on the board stay as they were.
    @Published private(set) var expanded: (id: UUID, frame: CGRect, back: CanvasCamera)?
    @Published var renaming: UUID?
    @Published var renamingBoard: UUID?
    /// Web pages on the board, kept while they're loaded; the oldest ones are let go.
    private(set) var browsers: [UUID: BrowserTab] = [:]
    private var browserOrder: [UUID] = []
    /// What a web page looked like when it was last live.
    var snapshots: [UUID: CGImage] = [:]
    private var quitting: NSObjectProtocol?
    /// The workspace space that was selected when you left the canvas.
    private var spaceAtLeaving: UUID??
    /// Project folder → the branch it's on.
    @Published var branches: [String: String] = [:]
    @Published var barPinned = UserDefaults.standard.object(forKey: "canvasBarPinned") as? Bool ?? true {
        didSet { UserDefaults.standard.set(barPinned, forKey: "canvasBarPinned") }
    }
    @Published var docksShown = true
    /// Unlocked, the control panels are dragged instead of used.
    @Published var panelsLocked = true {
        didSet { if !panelsLocked { docksShown = true } }
    }
    /// The windows step aside so you can use the video behind them.
    @Published private(set) var usingBackground = false
    /// You paused the background video.
    @Published var backgroundPaused = false
    @Published var chatShown = UserDefaults.standard.object(forKey: "canvasChatShown") as? Bool ?? true {
        didSet { UserDefaults.standard.set(chatShown, forKey: "canvasChatShown") }
    }
    let view = CanvasCameraState()

    private(set) weak var store: Store?
    weak var surface: CanvasSurfaceView?
    private let url: URL
    private var saveWork: DispatchWorkItem?
    /// Where you were before flying to a window.
    private var cameBackFrom: (window: UUID, camera: CanvasCamera)?

    init(url: URL = AppHome.root.appendingPathComponent("canvas.json")) {
        self.url = url
        file = AppHome.load(CanvasFile.self, from: url) ?? CanvasFile()
        view.camera = board.camera
        quitting = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.surface?.flush(); self?.saveNow() }
        }
    }

    private var boardIndex: Int { file.boards.firstIndex { $0.id == file.current } ?? 0 }
    var board: CanvasBoard { file.boards[boardIndex] }
    var windows: [CanvasWindow] { board.windows }
    func window(_ id: UUID) -> CanvasWindow? { windows.first { $0.id == id } }
    private func edit(_ change: (inout CanvasBoard) -> Void) { change(&file.boards[boardIndex]); surface?.sync() }
    private func update(_ id: UUID, _ change: (inout CanvasWindow) -> Void) {
        edit { b in if let i = b.windows.firstIndex(where: { $0.id == id }) { change(&b.windows[i]) } }
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveNow() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    func saveNow() {
        saveWork?.cancel()
        saveWork = nil
        AppHome.save(file, to: url)
    }

    // MARK: Coming and going

    func adopt(_ store: Store) { self.store = store }

    func opened(_ store: Store) {
        self.store = store
        store.canvasPaneIDs = liveIDs
        dropClosedPanes()
        // You moved somewhere else in the workspaces since you were last here: the canvas follows.
        if let before = spaceAtLeaving, before != store.state.ui.selectedSpaceID, let space = store.selectedSpace {
            if board.projectID != nil, let p = store.focusedProjectID, p != board.projectID {
                showProject(p)
            } else {
                syncPanes()
                let mine = windows.filter { w in space.panes.contains { $0.id == w.id } }
                if let r = CanvasLayout.bounds(mine), !mine.contains(where: { visible.intersects($0.frame) }) {
                    go(.showing(r, in: view.viewport, insets: insets))
                }
            }
        }
        spaceAtLeaving = nil
        syncPanes()
    }

    /// `stillCanvas`: Settings covers the board, but it's still the chosen view.
    func left(stillCanvas: Bool, toWorkspaces: Bool = false) {
        surface?.flush()
        focus(nil)
        selection = []
        liveIDs = []
        cameBackFrom = nil
        store?.canvasPaneIDs = stillCanvas ? [] : nil
        if !stillCanvas, let store {
            // The workspaces open on the project the canvas was showing.
            if toWorkspaces, let p = board.projectID, store.focusedProjectID != p,
               let home = home(of: p) { store.selectWorkspace(home.id) }
            spaceAtLeaving = .some(store.state.ui.selectedSpaceID)
        }
        saveNow()
    }

    private func home(of projectID: UUID) -> Workspace? {
        store?.state.workspaces.filter { !$0.agentHost && $0.projectIDs.contains(projectID) }
            .max { ($0.lastOpened ?? .distantPast) < ($1.lastOpened ?? .distantPast) }
    }

    /// A board that fills itself gets every pane it's missing, and the whole of it is laid out when it starts empty.
    /// Boards saved when windows could still be stacked are spread out.
    private func unstack() {
        let spread = CanvasLayout.separated(windows)
        if spread != windows { edit { $0.windows = spread } }
    }

    func syncPanes() {
        unstack()
        guard let store, board.mirrors else { return }
        let only = board.projectID, here = Set(windows.map(\.id))
        let missing = store.state.workspaces.filter { !$0.agentHost }.flatMap { $0.spaces.flatMap(\.panes) }
            .filter { (only == nil || $0.projectID == only) && !here.contains($0.id) }
        guard !missing.isEmpty else { return }
        // Starting out, or mostly new: lay the whole board out.
        let fresh = missing.count > here.count
        let projectOf = Dictionary(store.state.workspaces.flatMap { $0.spaces.flatMap(\.panes) }.map { ($0.id, $0.projectID) }, uniquingKeysWith: { a, _ in a })
        edit { b in
            for p in missing {
                // Next to its project's other windows.
                let near = CanvasLayout.bounds(b.windows.filter { projectOf[$0.id] == p.projectID })
                    ?? CanvasLayout.bounds(b.windows).map { CGRect(x: $0.maxX + CanvasLayout.defaultSize.width, y: $0.minY, width: 0, height: CanvasLayout.defaultSize.height) }
                let center = near.map { CGPoint(x: $0.midX, y: $0.midY) } ?? CGPoint(x: visible.midX, y: visible.midY)
                b.windows.append(CanvasWindow(id: p.id, frame: CanvasLayout.freeSpot(CanvasLayout.defaultSize, near: center, avoiding: b.windows.map(\.frame))))
            }
            if fresh { b.windows = CanvasLayout.tidy(b.windows) { projectOf[$0] } }
        }
        if fresh, !usingBackground { fitAll() }
    }

    /// The canvas of one project: made the first time you go to it, with all its panes on it.
    func showProject(_ id: UUID) {
        guard let store, let project = store.project(id) else { return }
        if let b = file.boards.first(where: { $0.projectID == id }) {
            switchBoard(b.id)
        } else {
            var b = CanvasBoard()
            b.name = project.name
            b.projectID = id
            file.boards.append(b)
            switchBoard(b.id)
        }
    }

    func setLive(_ ids: Set<UUID>) {
        guard ids != liveIDs else { return }
        liveIDs = ids
        store?.canvasPaneIDs = ids
    }

    func cameraSettled(_ c: CanvasCamera) { if board.camera != c { file.boards[boardIndex].camera = c } }

    /// Panes closed anywhere leave every board.
    func dropClosedPanes() {
        guard let store else { return }
        let all = Set(store.state.workspaces.flatMap { $0.spaces.flatMap { $0.panes.map(\.id) } })
        func gone(_ w: CanvasWindow) -> Bool { w.type == .pane && !all.contains(w.id) }
        guard file.boards.contains(where: { $0.windows.contains(where: gone) }) else { return }
        if let f = focusedID, let w = window(f), gone(w) { focus(nil) }
        selection.formIntersection(windows.filter { !gone($0) }.map(\.id))
        for i in file.boards.indices { file.boards[i].windows.removeAll(where: gone) }
        surface?.sync()
    }

    // MARK: Panes

    func locate(_ id: UUID) -> (workspace: Workspace, pane: Pane)? {
        guard let store else { return nil }
        for w in store.state.workspaces { if let (_, p) = store.pane(id, in: w.id) { return (w, p) } }
        return nil
    }

    /// Focusing a window also wakes its pane: the only way the board ever starts one.
    func focus(_ id: UUID?, typing: Bool = true) {
        guard let id, let target = window(id), target.type != .pane || locate(id) != nil else {
            guard let old = focusedID else { return }
            focusedID = nil
            // Another view may have taken over already.
            if store?.focusOverride?.paneID == old { store?.focusOverride = nil }
            surface?.sync()
            return
        }
        if let (w, pane) = locate(id) {
            store?.ensureStarted(id, in: w.id)
            if focusedID != id { store?.focusOverride = (id, pane.projectID) }
        } else if let old = focusedID, store?.focusOverride?.paneID == old {
            store?.focusOverride = nil
        }
        if focusedID != id { focusedID = id }
        if let e = expanded, e.id != id { expanded = nil }
        if !selection.isEmpty, !selection.contains(id) { selection = [] }
        edit { b in
            if let i = b.windows.firstIndex(where: { $0.id == id }), i != b.windows.count - 1 { b.windows.append(b.windows.remove(at: i)) }
        }
        if typing { surface?.typeInto(id) }
    }

    func move(_ id: UUID, to frame: CGRect) {
        let others = windows.filter { $0.id != id }.map(\.frame)
        update(id) { $0.frame = CanvasLayout.settle(CanvasLayout.snap(frame), avoiding: others) }
    }

    /// Two windows trade places (and sizes, so nothing ends up on top of anything).
    func swap(_ a: UUID, _ b: UUID) {
        edit { board in
            guard let i = board.windows.firstIndex(where: { $0.id == a }), let j = board.windows.firstIndex(where: { $0.id == b }) else { return }
            let f = board.windows[i].frame
            board.windows[i].frame = board.windows[j].frame
            board.windows[j].frame = f
        }
    }

    /// Whether `source` can be handed to `target` as context: only an agent reads it.
    func canShare(_ source: UUID, with target: UUID) -> Bool {
        source != target && window(source) != nil && locate(target).map { $0.pane.tool != .terminal } == true
    }

    /// Puts what `source` holds into `target`'s chat box: a pane's recent output as a file, a note's text, a page's
    /// address. Nothing is sent until you press send.
    func share(_ source: UUID, with target: UUID) {
        guard canShare(source, with: target), let store, let w = window(source) else { return }
        surface?.flush()
        let box = store.composer(target)
        func append(_ s: String) { box.text += (box.text.isEmpty ? "" : "\n") + s }
        switch w.type {
        case .pane:
            guard let (from, _) = locate(source), let file = store.writeHandoff(from: source, in: from.id) else {
                let alert = NSAlert()
                alert.messageText = "Nothing to share yet"
                alert.informativeText = "That pane isn't running, so it has no output to hand over."
                alert.runModal()
                return
            }
            box.attach([file])
        case .note: if let t = window(source)?.text, !t.isEmpty { append(t) }
        case .browser: if let a = window(source)?.text, !a.isEmpty { append("Page: " + a) }
        }
        chatShown = true
        update(target) { $0.chatHidden = nil }
        focus(target, typing: false)
        surface?.chatKeyboard(target)
    }

    /// Every selected window, by the same amount.
    func moveSelection(by d: CGSize) {
        edit { b in
            for i in b.windows.indices where selection.contains(b.windows[i].id) {
                b.windows[i].frame = CanvasLayout.snap(b.windows[i].frame.offsetBy(dx: d.width, dy: d.height))
            }
            // Whatever they landed on makes room.
            b.windows = CanvasLayout.separated(b.windows, first: selection)
        }
    }

    func add(_ ids: [UUID], show: Bool = true) {
        let new = ids.filter { id in !windows.contains { $0.id == id } }
        new.forEach { place(CanvasWindow(id: $0, frame: CGRect(origin: .zero, size: CanvasLayout.defaultSize))) }
        guard show else { return }
        if ids.count == 1 { focus(ids[0]); reveal(ids[0]) } else { fitAll() }
    }

    /// In the free place nearest the middle of the view.
    private func place(_ window: CanvasWindow) {
        edit { b in
            var w = window
            w.frame = CanvasLayout.freeSpot(w.frame.size, near: CGPoint(x: visible.midX, y: visible.midY), avoiding: b.windows.map(\.frame))
            b.windows.append(w)
        }
    }

    // MARK: Web pages and notes

    @discardableResult
    func addBrowser(_ address: String = "") -> UUID {
        let id = UUID()
        place(CanvasWindow(id: id, frame: CGRect(origin: .zero, size: CanvasLayout.browserSize), kind: .browser, text: address))
        focus(id)
        reveal(id)
        return id
    }

    @discardableResult
    func addNote(_ text: String = "") -> UUID {
        let id = UUID()
        place(CanvasWindow(id: id, frame: CGRect(origin: .zero, size: CanvasLayout.noteSize), kind: .note, text: text))
        focus(id)
        reveal(id)
        return id
    }

    func setText(_ text: String, of id: UUID) {
        // Also for a board that isn't the one on screen any more.
        for i in file.boards.indices {
            if let j = file.boards[i].windows.firstIndex(where: { $0.id == id }), file.boards[i].windows[j].text != text { file.boards[i].windows[j].text = text }
        }
    }

    /// The page of a browser window, loaded when first asked for.
    func browser(_ id: UUID) -> BrowserTab {
        browserOrder.removeAll { $0 == id }
        browserOrder.append(id)
        if let b = browsers[id] { return b }
        let tab = BrowserTab(address: window(id)?.text ?? "")
        tab.openWindow = { [weak self] configuration in self?.openPage(configuration) }
        browsers[id] = tab
        return tab
    }

    /// A window a page asked to open, as a board window of its own. WebKit loads it.
    private func openPage(_ configuration: WKWebViewConfiguration) -> WKWebView? {
        let id = UUID()
        let tab = BrowserTab(configuration: configuration)
        tab.openWindow = { [weak self] c in self?.openPage(c) }
        browsers[id] = tab
        browserOrder.append(id)
        place(CanvasWindow(id: id, frame: CGRect(origin: .zero, size: CanvasLayout.browserSize), kind: .browser, text: ""))
        focus(id, typing: false)
        reveal(id)
        return tab.webView
    }

    /// Keeps only so many pages loaded: the one used longest ago goes, its address and picture stay.
    func trimBrowsers(live: Set<UUID>) {
        var extra = browsers.count - CanvasLayout.maxLoadedBrowsers
        for id in browserOrder where extra > 0 && !live.contains(id) && id != focusedID {
            unload(id)
            extra -= 1
        }
    }

    private func unload(_ id: UUID) {
        guard let tab = browsers.removeValue(forKey: id) else { return }
        browserOrder.removeAll { $0 == id }
        if !tab.savedURL.isEmpty { setText(tab.savedURL, of: id) }
        tab.tearDown()
    }

    // MARK: Selection

    func toggleSelected(_ id: UUID) {
        expanded = nil
        if selection.isEmpty, let f = focusedID, f != id { selection = [f] }
        focus(nil)
        if selection.remove(id) == nil { selection.insert(id) }
        surface?.sync()
    }

    func select(_ ids: Set<UUID>) {
        if !ids.isEmpty { focus(nil); expanded = nil }
        selection = ids
        surface?.sync()
    }

    /// Off the board: the selected windows, or else the focused one.
    func removeCurrent() {
        if !selection.isEmpty { removeAll(Array(selection)) } else if let f = focusedID { remove(f) }
    }

    func branch(of pane: Pane) -> String? { branches[pane.directory ?? store?.project(pane.projectID)?.path ?? ""] }

    private var visible: CGRect { view.camera.visible(view.viewport) }

    /// Every running pane that isn't on this board yet.
    var runningElsewhere: [UUID] {
        guard let store else { return [] }
        return store.state.workspaces.flatMap { $0.spaces.flatMap(\.panes) }.map(\.id)
            .filter { id in store.runtimes[id]?.isRunning == true && !windows.contains { $0.id == id } }
    }

    var currentProjectID: UUID? {
        focusedID.flatMap { locate($0)?.pane.projectID } ?? board.projectID ?? store?.focusedProjectID ?? store?.state.projects.first?.id
    }

    /// A new pane, kept in the project's own workspace (in a space with room).
    func newPane(_ tool: Tool, projectID: UUID? = nil) {
        guard let store, let pid = projectID ?? currentProjectID, let project = store.project(pid) else { return }
        let home = store.state.workspaces.filter { !$0.agentHost && $0.projectIDs.contains(pid) }
            .max { ($0.lastOpened ?? .distantPast) < ($1.lastOpened ?? .distantPast) }
            ?? store.createWorkspace(name: project.name, projectIDs: [pid])
        var space = home.spaces.first { !$0.isFull }
        if space == nil {
            let s = Space(name: home.nextSpaceName())
            store.updateWorkspace(home.id) { $0.spaces.append(s) }
            space = s
        }
        if let space, let pane = store.addPane(tool: tool, projectID: pid, in: home.id, space: space.id) { add([pane.id]) }
    }

    /// A board that fills itself always has every one of its panes; only closing a pane takes it away.
    func canRemove(_ id: UUID) -> Bool { window(id).map { !(board.mirrors && $0.type == .pane) } ?? false }

    /// Off the board; a pane keeps running. A note or page is gone, so a note with something in it asks first.
    func remove(_ id: UUID) { removeAll([id]) }

    func removeAll(_ ids: [UUID]) {
        let ids = ids.filter(canRemove)
        if ids.isEmpty { return }
        surface?.flush()
        let written = ids.compactMap(window).filter { $0.type == .note && !($0.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if !written.isEmpty, !confirm(written.count == 1 ? "Delete this note?" : "Delete these \(written.count) notes?",
                                      "What's written in \(written.count == 1 ? "it" : "them") is lost.", "Delete") { return }
        if let f = focusedID, ids.contains(f) { focus(nil) }
        selection.subtract(ids)
        if let e = expanded, ids.contains(e.id) { expanded = nil }
        ids.forEach { unload($0); snapshots[$0] = nil }
        edit { b in
            b.windows.removeAll { ids.contains($0.id) }
        }
    }

    private func confirm(_ title: String, _ text: String, _ action: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: action).hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// Ends the pane.
    func closePane(_ id: UUID) {
        guard let store, let (w, pane) = locate(id) else { return }
        if store.runtimes[id]?.isMidTurnNow == true,
           !confirm("Close \(store.paneTitle(pane))?", "It's still working. Closing the pane stops it.", "Close Pane") { return }
        remove(id)
        store.closePane(id, in: w.id)
    }

    /// The panes on this board (web pages and notes aren't panes).
    var paneIDs: [UUID] { windows.filter { $0.type == .pane && locate($0.id) != nil }.map(\.id) }

    /// Ends every pane on this board, after asking.
    func closeAllPanes() {
        let ids = paneIDs
        guard let store, !ids.isEmpty else { return }
        let working = ids.filter { store.runtimes[$0]?.isMidTurnNow == true }.count
        let busy = working == 0 ? "" : " \(working) \(working == 1 ? "is" : "are") still working."
        guard confirm(ids.count == 1 ? "Close 1 pane?" : "Close all \(ids.count) panes?",
                      "Every pane on “\(board.name)” is stopped and removed from its workspace too.\(busy)", "Close All Panes") else { return }
        end(ids)
    }

    func end(_ ids: [UUID]) {
        focus(nil)
        for id in ids { if let (w, _) = locate(id) { store?.closePane(id, in: w.id) } }
        dropClosedPanes()
    }

    // MARK: Expanded window

    /// The windows as they're drawn: the expanded one at its large size.
    var shownWindows: [CanvasWindow] {
        guard let e = expanded else { return windows }
        return windows.map { w in var out = w; if w.id == e.id { out.frame = e.frame }; return out }
    }

    /// Makes a window three times the size of a normal pane (or as much of that as the view holds); again, back.
    func toggleExpand(_ id: UUID) {
        if let e = expanded, e.id == id {
            expanded = nil
            surface?.sync()
            return go(e.back)
        }
        guard let w = window(id) else { return }
        let back = expanded?.back ?? view.camera
        focus(id)
        let frame = CanvasLayout.expanded(w.frame, in: view.viewport, insets: insets)
        expanded = (id, frame, back)
        surface?.sync()
        go(.centred(frame, scale: 1, in: view.viewport, insets: insets))
    }

    /// Answers the question a pane is waiting on; one that isn't a plain yes/no is shown to you instead.
    func answer(_ id: UUID, approve: Bool) {
        if store?.runtimes[id]?.answerPendingPrompt(approve: approve) != true { focus(id); fly(to: id) }
    }

    /// All windows, or just the selected ones.
    func tidy() {
        expanded = nil
        let picked = selection.count > 1 ? selection : Set(windows.map(\.id))
        edit { b in
            let tidied = CanvasLayout.tidy(b.windows.filter { picked.contains($0.id) }) { locate($0)?.pane.projectID }
            let frames = Dictionary(tidied.map { ($0.id, $0.frame) }, uniquingKeysWith: { a, _ in a })
            for i in b.windows.indices { if let f = frames[b.windows[i].id] { b.windows[i].frame = f } }
            b.windows = CanvasLayout.separated(b.windows, first: Set(b.windows.map(\.id)).subtracting(picked))
        }
        if picked.count == windows.count { fitAll() }
    }

    // MARK: Chat boxes

    func toggleChat(_ id: UUID) { update(id) { $0.chatHidden = $0.chatHidden == true ? nil : true } }
    func setChatHeight(_ h: Double, of id: UUID) { update(id) { $0.chat = CanvasLayout.snap(h) } }

    /// This window has a chat box under its terminal (agents only).
    func hasChat(_ w: CanvasWindow) -> Bool {
        chatShown && w.type == .pane && w.chatHidden != true && locate(w.id).map { $0.pane.tool != .terminal } == true
    }

    // MARK: Camera

    var insets: CanvasInsets {
        var i = CanvasInsets()
        if !docksShown { i.left = 24; i.bottom = 24 }
        if !barPinned { i.top = 24 }
        return i
    }

    func go(_ c: CanvasCamera) { surface?.fly(to: c) }

    /// Asked to fit before the view had a size.
    var needsFit = false

    func fitAll() {
        needsFit = view.viewport.width == 0
        if needsFit { return }
        guard let r = CanvasLayout.bounds(windows) else { return go(CanvasCamera()) }
        go(.showing(r, in: view.viewport, insets: insets))
    }

    func zoom(by f: Double) {
        let s = view.camera.scale
        zoom(to: f > 1 ? (s * 10 + 1.001).rounded(.down) / 10 : (s * 10 - 1.001).rounded(.up) / 10)
    }

    func zoom(to s: Double) { go(view.camera.zoomed(to: s, around: CGPoint(x: view.viewport.width / 2, y: view.viewport.height / 2))) }

    /// To a window at full size; again, back to where you were.
    func fly(to id: UUID, toggle: Bool = false) {
        guard let w = shownWindows.first(where: { $0.id == id }) else { return }
        if toggle, let back = cameBackFrom, back.window == id {
            cameBackFrom = nil
            return go(back.camera)
        }
        cameBackFrom = (id, view.camera)
        go(.centred(w.frame, scale: 1, in: view.viewport, insets: insets))
    }

    /// Moves only if the window isn't already in view at a readable size.
    private func reveal(_ id: UUID) {
        guard let w = windows.first(where: { $0.id == id }) else { return }
        if view.camera.scale < 0.6 || !visible.contains(w.frame) { fly(to: id) }
    }

    /// Adds the pane if needed and goes to it.
    func show(_ id: UUID) {
        // Another project's pane isn't put on this project's canvas.
        if window(id) == nil, let p = board.projectID, locate(id)?.pane.projectID != p,
           let all = file.boards.first(where: { $0.all == true }) { switchBoard(all.id) }
        if windows.contains(where: { $0.id == id }) { focus(id); fly(to: id) } else { add([id]) }
    }

    /// ⌘1…⌘8, counted left to right, top to bottom.
    func focusWindow(number n: Int) {
        let sorted = windows.sorted { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }
        if sorted.indices.contains(n - 1) { focus(sorted[n - 1].id); fly(to: sorted[n - 1].id) }
    }

    // MARK: Areas

    func saveArea() {
        edit { b in
            var n = b.areas.count + 1
            while b.areas.contains(where: { $0.name == "Area \(n)" }) { n += 1 }
            b.areas.append(CanvasArea(name: "Area \(n)", camera: view.camera))
        }
    }

    func updateArea(_ id: UUID, _ change: (inout CanvasArea) -> Void) {
        edit { b in if let i = b.areas.firstIndex(where: { $0.id == id }) { change(&b.areas[i]) } }
    }

    func deleteArea(_ id: UUID) { edit { $0.areas.removeAll { $0.id == id } } }

    // MARK: Boards

    func switchBoard(_ id: UUID) {
        guard id != board.id, file.boards.contains(where: { $0.id == id }) else { return }
        surface?.flush()
        focus(nil)
        selection = []
        cameBackFrom = nil
        expanded = nil
        let camera = view.camera
        edit { $0.camera = camera }
        file.current = id
        surface?.boardChanged()
        syncPanes()
    }

    func newBoard() {
        var n = file.boards.count + 1
        while file.boards.contains(where: { $0.name == "Canvas \(n)" }) { n += 1 }
        var b = CanvasBoard()
        b.name = "Canvas \(n)"
        // A board of your own starts empty.
        file.boards.append(b)
        switchBoard(b.id)
    }

    func renameBoard(_ id: UUID, to name: String) {
        if !name.isEmpty, let i = file.boards.firstIndex(where: { $0.id == id }) { file.boards[i].name = name }
    }

    /// The panes on it keep running; its notes and pages go with it. There's always one board.
    func deleteBoard(_ id: UUID) {
        guard file.boards.count > 1, let i = file.boards.firstIndex(where: { $0.id == id }), file.boards[i].all != true else { return }
        let b = file.boards[i]
        if !b.windows.isEmpty, !confirm("Delete \(b.name)?", "Its panes keep running. Its notes and web pages are deleted.", "Delete") { return }
        if id == board.id { switchBoard(file.boards[i == 0 ? 1 : i - 1].id) }
        b.windows.forEach { unload($0.id); snapshots[$0.id] = nil }
        file.boards.removeAll { $0.id == id }
    }

    // MARK: Control panels

    /// `nil` puts it back where it was.
    func placePanel(_ panel: CanvasPanel, at fraction: CGPoint?) {
        var places = file.panels ?? [:]
        places[panel.rawValue] = fraction
        file.panels = places.isEmpty ? nil : places
    }

    func resetPanels() { file.panels = nil }

    // MARK: Background

    func setBackground(_ change: (inout CanvasBackground) -> Void) {
        let old = file.background.file
        change(&file.background)
        if let old, old != file.background.file { try? FileManager.default.removeItem(at: CanvasBackgroundFiles.dir.appendingPathComponent(old)) }
        if !backgroundCanBeUsed { useBackground(false) }
        surface?.applyBackground()
    }

    /// Only something that plays or answers: not a picture or a colour.
    var backgroundCanBeUsed: Bool {
        switch file.background.kind {
        case .video: return file.background.file != nil
        case .url: return file.background.url != nil
        default: return false
        }
    }

    func toggleBackgroundPause() {
        let paused = !backgroundPaused
        backgroundPaused = paused
        surface?.pauseBackground(paused)
    }

    func useBackground(_ on: Bool) {
        let on = on && backgroundCanBeUsed && surface != nil
        guard on != usingBackground else { return }
        if on { focus(nil); selection = [] }
        usingBackground = on
        surface?.useBackground(on)
    }

    /// A video or stream from the network: nothing is downloaded or kept.
    func setBackgroundAddress(_ text: String) -> Bool {
        guard CanvasStream.of(text) != nil else { return false }
        setBackground { $0.kind = .url; $0.url = text.trimmingCharacters(in: .whitespacesAndNewlines); $0.file = nil }
        return true
    }

    func askBackgroundAddress() {
        let alert = NSAlert()
        alert.messageText = "Video from a URL"
        alert.informativeText = "A YouTube, Vimeo or Twitch link, a video or stream address (MP4, HLS .m3u8), or any web page. It plays from the internet; nothing is downloaded."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
        field.placeholderString = "https://www.youtube.com/watch?v=…"
        let copied = NSPasteboard.general.string(forType: .string) ?? ""
        if file.background.kind == .url { field.stringValue = file.background.url ?? "" }
        else if copied.hasPrefix("http"), CanvasStream.of(copied) != nil { field.stringValue = copied }
        alert.accessoryView = field
        alert.addButton(withTitle: "Use as Background")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if !setBackgroundAddress(field.stringValue) {
            let bad = NSAlert()
            bad.messageText = "That isn't a web address that can be played"
            bad.informativeText = "Use an address starting with http or https."
            bad.runModal()
        }
    }

    func pickBackground() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image, .movie]
        panel.message = "Choose an image, GIF or video for the canvas background"
        guard panel.runModal() == .OK, let picked = panel.url else { return }
        Task {
            do {
                let (kind, file) = try await CanvasBackgroundFiles.importFile(picked)
                setBackground { $0.kind = kind; $0.file = file }
            } catch {
                let alert = NSAlert()
                alert.messageText = "That file can't be used as a background"
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
    }
}

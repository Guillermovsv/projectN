import AppKit
import Combine
import SwiftUI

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
    /// Panes whose terminal is live right now.
    @Published private(set) var liveIDs: Set<UUID> = []
    @Published var renaming: UUID?
    /// Project folder → the branch it's on.
    @Published var branches: [String: String] = [:]
    @Published var barPinned = UserDefaults.standard.object(forKey: "canvasBarPinned") as? Bool ?? true {
        didSet { UserDefaults.standard.set(barPinned, forKey: "canvasBarPinned") }
    }
    @Published var docksShown = true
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
        view.camera = file.boards[0].camera
    }

    var board: CanvasBoard { file.boards[0] }
    var windows: [CanvasWindow] { board.windows }
    private func edit(_ change: (inout CanvasBoard) -> Void) { change(&file.boards[0]); surface?.sync() }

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
    }

    /// `stillCanvas`: Settings covers the board, but it's still the chosen view.
    func left(stillCanvas: Bool) {
        focus(nil)
        liveIDs = []
        cameBackFrom = nil
        store?.canvasPaneIDs = stillCanvas ? [] : nil
        saveNow()
    }

    func setLive(_ ids: Set<UUID>) {
        guard ids != liveIDs else { return }
        liveIDs = ids
        store?.canvasPaneIDs = ids
    }

    func cameraSettled(_ c: CanvasCamera) { if board.camera != c { file.boards[0].camera = c } }

    /// Panes closed anywhere leave the board.
    func dropClosedPanes() {
        guard let store else { return }
        let all = Set(store.state.workspaces.flatMap { $0.spaces.flatMap { $0.panes.map(\.id) } })
        guard windows.contains(where: { !all.contains($0.id) }) else { return }
        if let f = focusedID, !all.contains(f) { focus(nil) }
        edit { $0.windows.removeAll { !all.contains($0.id) } }
    }

    // MARK: Panes

    func locate(_ id: UUID) -> (workspace: Workspace, pane: Pane)? {
        guard let store else { return nil }
        for w in store.state.workspaces { if let (_, p) = store.pane(id, in: w.id) { return (w, p) } }
        return nil
    }

    /// Focusing a window also wakes its pane: the only way the board ever starts one.
    func focus(_ id: UUID?, typing: Bool = true) {
        guard let id, let (w, pane) = locate(id) else {
            guard let old = focusedID else { return }
            focusedID = nil
            // Another view may have taken over already.
            if store?.focusOverride?.paneID == old { store?.focusOverride = nil }
            surface?.sync()
            return
        }
        store?.ensureStarted(id, in: w.id)
        if focusedID != id {
            focusedID = id
            store?.focusOverride = (id, pane.projectID)
        }
        edit { b in
            if let i = b.windows.firstIndex(where: { $0.id == id }), i != b.windows.count - 1 { b.windows.append(b.windows.remove(at: i)) }
        }
        if typing { surface?.typeInto(id) }
    }

    func move(_ id: UUID, to frame: CGRect) {
        edit { b in if let i = b.windows.firstIndex(where: { $0.id == id }) { b.windows[i].frame = CanvasLayout.snap(frame) } }
    }

    func add(_ ids: [UUID], show: Bool = true) {
        let new = ids.filter { id in !windows.contains { $0.id == id } }
        edit { b in
            for id in new {
                let center = CGPoint(x: visible.midX, y: visible.midY)
                b.windows.append(CanvasWindow(paneID: id, frame: CanvasLayout.freeSpot(CanvasLayout.defaultSize, near: center, avoiding: b.windows.map(\.frame))))
            }
        }
        guard show else { return }
        if ids.count == 1 { focus(ids[0]); reveal(ids[0]) } else { fitAll() }
    }

    func branch(of pane: Pane) -> String? { branches[pane.directory ?? store?.project(pane.projectID)?.path ?? ""] }

    private var visible: CGRect { view.camera.visible(view.viewport) }

    /// Every running pane that isn't on the board yet.
    var runningElsewhere: [UUID] {
        guard let store else { return [] }
        return store.state.workspaces.flatMap { $0.spaces.flatMap(\.panes) }.map(\.id)
            .filter { id in store.runtimes[id]?.isRunning == true && !windows.contains { $0.id == id } }
    }

    var currentProjectID: UUID? {
        focusedID.flatMap { locate($0)?.pane.projectID } ?? store?.focusedProjectID ?? store?.state.projects.first?.id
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

    /// Off the board; the pane keeps running.
    func remove(_ id: UUID) {
        if focusedID == id { focus(nil) }
        edit { $0.windows.removeAll { $0.id == id } }
    }

    /// Ends the pane.
    func closePane(_ id: UUID) {
        guard let store, let (w, pane) = locate(id) else { return }
        if store.runtimes[id]?.isMidTurnNow == true {
            let alert = NSAlert()
            alert.messageText = "Close \(store.paneTitle(pane))?"
            alert.informativeText = "It's still working. Closing the pane stops it. To only take it off the canvas, use ✕ instead."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Close Pane").hasDestructiveAction = true
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        remove(id)
        store.closePane(id, in: w.id)
    }

    /// Answers the question a pane is waiting on; one that isn't a plain yes/no is shown to you instead.
    func answer(_ id: UUID, approve: Bool) {
        if store?.runtimes[id]?.answerPendingPrompt(approve: approve) != true { focus(id); fly(to: id) }
    }

    func tidy() {
        edit { $0.windows = CanvasLayout.tidy($0.windows) { locate($0)?.pane.projectID } }
        fitAll()
    }

    // MARK: Camera

    var insets: CanvasInsets {
        var i = CanvasInsets()
        if !docksShown { i.left = 24; i.bottom = 24 }
        if !barPinned { i.top = 24 }
        if chatVisible { i.bottom += 150 }
        return i
    }

    /// The chat box shows for a focused agent.
    var chatVisible: Bool { docksShown && chatShown && focusedID.flatMap { locate($0)?.pane.tool }.map { $0 != .terminal } == true }

    func go(_ c: CanvasCamera) { surface?.fly(to: c) }

    func fitAll() {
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
        guard let w = windows.first(where: { $0.id == id }) else { return }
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
        if windows.contains(where: { $0.id == id }) { focus(id); fly(to: id) } else { add([id]) }
    }

    /// False when the project has no windows here.
    @discardableResult
    func fly(toProject pid: UUID) -> Bool {
        let mine = windows.filter { locate($0.id)?.pane.projectID == pid }
        guard let r = CanvasLayout.bounds(mine) else { return false }
        if mine.count == 1 { focus(mine[0].id); fly(to: mine[0].id) } else { go(.showing(r, in: view.viewport, insets: insets)) }
        return true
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

    // MARK: Background

    func setBackground(_ change: (inout CanvasBackground) -> Void) {
        let old = file.background.file
        change(&file.background)
        if let old, old != file.background.file { try? FileManager.default.removeItem(at: CanvasBackgroundFiles.dir.appendingPathComponent(old)) }
        surface?.applyBackground()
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

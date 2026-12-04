import AppKit
import SwiftUI

/// The Canvas view: the board with its bars on top. Exists only while it's shown.
struct CanvasView: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var nav: NavigationModel
    @EnvironmentObject var assistant: AssistantController
    @ObservedObject private var canvas = CanvasController.shared

    var body: some View {
        ZStack {
            CanvasSurface(store: store)
            CanvasHUD(canvas: canvas)
        }
        .onAppear {
            NVoiceController.shared.dictationShownInApp = { [weak nav] in
                let canvas = CanvasController.shared
                return NSApp.isActive && nav?.onCanvas == true && !canvas.usingBackground && canvas.surface?.window?.isVisible == true
            }
            refreshWidget()
        }
        .onChange(of: nav.onCanvas) { refreshWidget() }
        .onChange(of: canvas.usingBackground) { refreshWidget() }
        .onDisappear {
            refreshWidget()
            canvas.left(stillCanvas: nav.mode == .canvas, toWorkspaces: nav.mode == .workspaces)
            assistant.leftCanvas()
        }
        .sheet(item: Binding(get: { canvas.renamingBoard.map(Renamed.init) }, set: { canvas.renamingBoard = $0?.id })) { r in
            RenameSheet(title: "Rename Board", initial: canvas.file.boards.first { $0.id == r.id }?.name ?? "") { canvas.renameBoard(r.id, to: $0) }
        }
        .sheet(item: Binding(get: { canvas.renaming.map(Renamed.init) }, set: { canvas.renaming = $0?.id })) { r in
            if let (w, p) = canvas.locate(r.id) {
                RenameSheet(title: "Rename Pane", initial: store.paneTitle(p)) { store.renamePane(r.id, in: w.id, to: $0) }
            }
        }
    }

    /// Once the view is up (or gone), so the answer is about what's on screen.
    private func refreshWidget() { DispatchQueue.main.async { NVoiceController.shared.refreshWidget() } }

    private struct Renamed: Identifiable { let id: UUID }
}

private struct CanvasSurface: NSViewRepresentable {
    let store: Store

    func makeNSView(context: Context) -> CanvasSurfaceView {
        // Published changes don't belong in the middle of building views.
        let c = CanvasController.shared
        c.adopt(store)
        DispatchQueue.main.async { c.opened(store) }
        return CanvasSurfaceView(controller: c)
    }

    func updateNSView(_ view: CanvasSurfaceView, context: Context) {}
    static func dismantleNSView(_ view: CanvasSurfaceView, coordinator: ()) { view.tearDown() }
}

import AppKit
import SwiftUI

/// The Canvas view: the board with its bars on top. Exists only while it's shown.
struct CanvasView: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var nav: NavigationModel
    @ObservedObject private var canvas = CanvasController.shared

    var body: some View {
        ZStack {
            CanvasSurface(store: store)
            CanvasHUD(canvas: canvas)
        }
        .onDisappear { canvas.left(stillCanvas: nav.mode == .canvas) }
        .sheet(item: Binding(get: { canvas.renaming.map(Renamed.init) }, set: { canvas.renaming = $0?.id })) { r in
            if let (w, p) = canvas.locate(r.id) {
                RenameSheet(title: "Rename Pane", initial: store.paneTitle(p)) { store.renamePane(r.id, in: w.id, to: $0) }
            }
        }
    }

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

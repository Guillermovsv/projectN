import SwiftUI

/// The control panels floating over the board that you can put where you like.
enum CanvasPanel: String, CaseIterable {
    case areas, extras, add, ask, inbox, usage, video, zoom

    static let space = "canvasPanels"
    /// The row along the bottom, left to right.
    static let dock: [CanvasPanel] = [.add, .ask, .inbox, .usage]

    /// A place is kept as a share of the free room, not in points: a panel against an edge stays against it when the
    /// window is resized or the panel changes size, and it can never end up outside.
    static func fraction(of origin: CGPoint, size: CGSize, in area: CGSize) -> CGPoint {
        func share(_ v: Double, _ free: Double) -> Double { free > 0 ? min(max(v / free, 0), 1) : 0 }
        return CGPoint(x: share(origin.x, area.width - size.width), y: share(origin.y, area.height - size.height))
    }

    static func origin(of fraction: CGPoint, size: CGSize, in area: CGSize) -> CGPoint {
        CGPoint(x: min(max(fraction.x, 0), 1) * max(area.width - size.width, 0),
                y: min(max(fraction.y, 0), 1) * max(area.height - size.height, 0))
    }

    /// Where each panel goes until you move it. `nil` is the bar for picked windows, which sits over the dock.
    static func defaults(_ sizes: [CanvasPanel?: CGSize], in area: CGSize) -> [CanvasPanel?: CGPoint] {
        var out: [CanvasPanel?: CGPoint] = [:]
        let row = dock.filter { sizes[$0] != nil }
        let width = row.reduce(0) { $0 + sizes[$1]!.width } + 8 * Double(max(row.count - 1, 0))
        let height = row.map { sizes[$0]!.height }.max() ?? 0
        var x = (area.width - width) / 2
        for p in row {
            out[p] = CGPoint(x: x, y: area.height - 10 - sizes[p]!.height)
            x += sizes[p]!.width + 8
        }
        for (p, s) in sizes {
            switch p {
            case .areas: out[p] = CGPoint(x: 8, y: (area.height - s.height) / 2)
            case .extras: out[p] = CGPoint(x: 12, y: area.height - 16 - s.height)
            case .zoom: out[p] = CGPoint(x: area.width - 12 - s.width, y: area.height - 16 - s.height)
            case .video: out[p] = CGPoint(x: area.width - 12 - s.width, y: 48)
            case nil: out[p] = CGPoint(x: (area.width - s.width) / 2, y: area.height - 18 - height - s.height)
            case .add, .ask, .inbox, .usage: break
            }
        }
        return out
    }
}

private struct CanvasPanelKey: LayoutValueKey { static let defaultValue: CanvasPanel? = nil }

/// Places the panels: where you put them, otherwise where they've always been.
struct CanvasPanelsLayout: Layout {
    /// `CanvasPanel` → its share of the free room.
    var places: [String: CGPoint]

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let byPanel = Dictionary(zip(subviews.map { $0[CanvasPanelKey.self] }, sizes), uniquingKeysWith: { a, _ in a })
        let usual = CanvasPanel.defaults(byPanel, in: bounds.size)
        for (view, size) in zip(subviews, sizes) {
            let panel = view[CanvasPanelKey.self]
            let at = panel.flatMap { places[$0.rawValue] }.map { CanvasPanel.origin(of: $0, size: size, in: bounds.size) }
                ?? usual[panel] ?? .zero
            view.place(at: CGPoint(x: bounds.minX + at.x, y: bounds.minY + at.y), proposal: ProposedViewSize(size))
        }
    }
}

/// While the panels are unlocked, one is dragged instead of used; a double click puts it back.
private struct CanvasMovable: ViewModifier {
    @ObservedObject var canvas: CanvasController
    let panel: CanvasPanel
    let area: CGSize
    @ViewState private var frame = CGRect.zero
    @ViewState private var start: CGPoint?

    func body(content: Content) -> some View {
        content
            .allowsHitTesting(canvas.panelsLocked)
            .overlay { if !canvas.panelsLocked { handle } }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(CanvasPanel.space)) } action: { frame = $0 }
            .layoutValue(key: CanvasPanelKey.self, value: panel)
    }

    private var handle: some View {
        RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(Color.appAccent.opacity(0.14))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Color.appAccent, style: StrokeStyle(lineWidth: 1.5, dash: [5, 3])))
            .overlay { Image(systemName: "arrow.up.and.down.and.arrow.left.and.right").font(.system(size: 14, weight: .bold)).shadow(radius: 3) }
            .contentShape(Rectangle())
            .pointerStyle(start == nil ? .grabIdle : .grabActive)
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named(CanvasPanel.space))
                .onChanged { drag in
                    let from = start ?? frame.origin
                    start = from
                    let to = CGPoint(x: from.x + drag.translation.width, y: from.y + drag.translation.height)
                    canvas.placePanel(panel, at: CanvasPanel.fraction(of: to, size: frame.size, in: area))
                }
                .onEnded { _ in start = nil })
            .onTapGesture(count: 2) { canvas.placePanel(panel, at: nil) }
            .help("Drag to move · double-click to put it back")
    }
}

extension View {
    func canvasPanel(_ panel: CanvasPanel, _ canvas: CanvasController, in area: CGSize) -> some View {
        modifier(CanvasMovable(canvas: canvas, panel: panel, area: area))
    }
}

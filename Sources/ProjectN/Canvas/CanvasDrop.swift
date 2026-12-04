import AppKit

/// What happens when a window is dragged onto another one: they never stack.
enum CanvasDropAction: Equatable { case swap, context }

/// Drawn over the window you're dragging onto: its two halves are the two things you can do.
final class CanvasDropOverlay: NSView {
    var offersContext = false
    var scale = 1.0
    var action = CanvasDropAction.swap { didSet { if action != oldValue { needsDisplay = true } } }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// `x`: where the pointer is, across the window.
    func choose(x: Double) { action = offersContext && x > bounds.width / 2 ? .context : .swap }

    override func draw(_ dirtyRect: NSRect) {
        let t = AppTheme.current
        t.termBackground.withAlphaComponent(0.86).setFill()
        bounds.fill(using: .sourceOver)
        let zones: [(CanvasDropAction, String, String, String)] = offersContext
            ? [(.swap, "arrow.left.arrow.right", "Swap places", "The two windows trade spots"),
               (.context, "text.badge.plus", "Use as context", "Attached to this agent's chat box")]
            : [(.swap, "arrow.left.arrow.right", "Swap places", "The two windows trade spots")]
        let width = bounds.width / Double(zones.count), k = 1 / min(scale, 1)
        for (i, zone) in zones.enumerated() {
            let r = CGRect(x: Double(i) * width, y: 0, width: width, height: bounds.height).insetBy(dx: 10 * k, dy: 10 * k)
            let on = zone.0 == action
            let path = NSBezierPath(roundedRect: r, xRadius: 12, yRadius: 12)
            t.accent.withAlphaComponent(on ? 0.28 : 0.06).setFill()
            path.fill()
            path.lineWidth = (on ? 2.5 : 1) * k
            t.accent.withAlphaComponent(on ? 1 : 0.4).setStroke()
            path.stroke()
            let center = NSMutableParagraphStyle()
            center.alignment = .center
            if let icon = NSImage(systemSymbolName: zone.1, accessibilityDescription: zone.2)?
                .withSymbolConfiguration(.init(pointSize: 24 * k, weight: .semibold).applying(.init(paletteColors: [t.termForeground]))) {
                icon.draw(in: CGRect(x: r.midX - icon.size.width / 2, y: r.midY - 34 * k - icon.size.height / 2, width: icon.size.width, height: icon.size.height),
                          from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
            NSAttributedString(string: zone.2, attributes: [.font: NSFont.systemFont(ofSize: 15 * k, weight: .semibold), .foregroundColor: t.termForeground, .paragraphStyle: center])
                .draw(in: CGRect(x: r.minX, y: r.midY - 4 * k, width: r.width, height: 22 * k))
            NSAttributedString(string: zone.3, attributes: [.font: NSFont.systemFont(ofSize: 11.5 * k), .foregroundColor: t.termForeground.withAlphaComponent(0.65), .paragraphStyle: center])
                .draw(in: CGRect(x: r.minX + 6, y: r.midY + 22 * k, width: r.width - 12, height: 36 * k))
        }
    }
}

/// Where the focused window's chat box sits when the board isn't at full size: over the board, unzoomed, because
/// SwiftUI's buttons and menus miss clicks inside a zoomed view.
final class CanvasChatLayer: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}

import AppKit
import SwiftTerm

/// Draws a picture of a terminal's text, off the main thread. One picture never has more pixels than its window has on
/// screen, so together they can't outgrow the screen.
enum CanvasPreviews {
    struct Colors: @unchecked Sendable {
        let ansi: [CGColor], foreground: CGColor, background: CGColor

        @MainActor init(_ t: AppTheme) {
            func srgb(_ c: NSColor) -> CGColor { (c.usingColorSpace(.sRGB) ?? c).cgColor }
            ansi = t.ansi.map(srgb)
            foreground = srgb(t.termForeground)
            background = srgb(t.termBackground)
        }

        func color(_ c: Attribute.Color, isForeground: Bool) -> CGColor {
            switch c {
            case .defaultColor: return isForeground ? foreground : background
            case .defaultInvertedColor: return background
            case .trueColor(let r, let g, let b): return CGColor(srgbRed: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255, alpha: 1)
            case .ansi256(let code):
                let i = Int(code)
                if i < 16 { return ansi[i] }
                if i >= 232 { let v = Double(8 + (i - 232) * 10) / 255; return CGColor(srgbRed: v, green: v, blue: v, alpha: 1) }
                func level(_ n: Int) -> Double { n == 0 ? 0 : Double(55 + n * 40) / 255 }
                return CGColor(srgbRed: level((i - 16) / 36), green: level((i - 16) / 6 % 6), blue: level((i - 16) % 6), alpha: 1)
            }
        }
    }

    /// SwiftTerm's copying calls are thread-safe; they can wait behind a burst of output, so never from the main thread.
    private struct Reader: @unchecked Sendable { let view: LocalProcessTerminalView }
    private struct Picture: @unchecked Sendable { let image: CGImage? }
    private static let queue = DispatchQueue(label: "dev.projectn.canvas.previews", qos: .utility)

    /// `size`: the terminal area in board points. `pixels`: how many pixels one of those takes on screen.
    @MainActor
    static func render(_ session: TerminalSession, size: CGSize, pixels: Double, fontSize: Double, done: @escaping @MainActor (CGImage?) -> Void) {
        let reader = Reader(view: session.view), colors = Colors(AppTheme.current)
        queue.async {
            let picture = Picture(image: reader.view.terminalContentSnapshot(region: .history(maximumScrollbackRows: -1))
                .flatMap { draw($0, size: size, pixels: pixels, fontSize: fontSize, colors: colors) })
            DispatchQueue.main.async { done(picture.image) }
        }
    }

    static func draw(_ snap: TerminalContentSnapshot, size: CGSize, pixels: Double, fontSize: Double, colors: Colors) -> CGImage? {
        let w = Int((size.width * pixels).rounded()), h = Int((size.height * pixels).rounded())
        guard w > 0, h > 0, let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        c.setFillColor(colors.background)
        c.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular), bold = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .bold)
        let cellW = ("W" as NSString).size(withAttributes: [.font: font]).width, cellH = (font.ascender - font.descender + font.leading).rounded(.up)
        // A terminal last shown wider than this window is shrunk to fit; a taller one shows its bottom rows.
        let fit = min(1, size.width / max(cellW * Double(snap.inputState.dimensions.cols), 1))
        c.scaleBy(x: pixels * fit, y: pixels * fit)
        let height = size.height / fit
        var rows = snap.rows[...]
        while let last = rows.last, rows.count > 1, last.text.isEmpty { rows = rows.dropLast() }
        rows = rows.suffix(max(1, Int(height / cellH)))
        for (i, row) in rows.enumerated() {
            let y = height - Double(i + 1) * cellH
            var col = 0
            while col < row.cells.count {
                let attr = row.cells[col].attribute, start = col
                var text = ""
                while col < row.cells.count, row.cells[col].attribute == attr {
                    let cell = row.cells[col]
                    if cell.width > 0 { text += cell.text.isEmpty || cell.text == "\0" ? " " : cell.text }
                    col += 1
                }
                var fg = colors.color(attr.fg, isForeground: true), bg = colors.color(attr.bg, isForeground: false)
                let inverse = attr.style.contains(.inverse)
                if inverse { swap(&fg, &bg) }
                if inverse || (attr.bg != .defaultInvertedColor && attr.bg != .defaultColor) {
                    c.setFillColor(bg)
                    c.fill(CGRect(x: Double(start) * cellW, y: y, width: Double(col - start) * cellW, height: cellH))
                }
                guard text.contains(where: { $0 != " " }) else { continue }
                if attr.style.contains(.dim) { fg = fg.copy(alpha: 0.6) ?? fg }
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                    .font: attr.style.contains(.bold) ? bold : font, NSAttributedString.Key(kCTForegroundColorAttributeName as String): fg,
                ]))
                c.textPosition = CGPoint(x: Double(start) * cellW, y: y - font.descender)
                CTLineDraw(line, c)
            }
        }
        return c.makeImage()
    }
}

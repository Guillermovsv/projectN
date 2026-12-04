import Foundation

/// Where the board is looked at from: the board point at the view's top-left corner, and the zoom.
struct CanvasCamera: Codable, Equatable {
    var x: Double = 0
    var y: Double = 0
    var scale: Double = 1

    static let scales = 0.1...2.0

    /// The part of the board a view of this size shows.
    func visible(_ viewport: CGSize) -> CGRect {
        CGRect(x: x, y: y, width: viewport.width / scale, height: viewport.height / scale)
    }

    func boardPoint(_ p: CGPoint) -> CGPoint { CGPoint(x: x + p.x / scale, y: y + p.y / scale) }

    /// Zoomed so that the board point under `p` (a view point) stays there.
    func zoomed(to new: Double, around p: CGPoint) -> CanvasCamera {
        let s = min(max(new, Self.scales.lowerBound), Self.scales.upperBound)
        let b = boardPoint(p)
        return CanvasCamera(x: b.x - p.x / s, y: b.y - p.y / s, scale: s)
    }

    func panned(by d: CGSize) -> CanvasCamera { CanvasCamera(x: x - d.width / scale, y: y - d.height / scale, scale: scale) }

    /// Where a zoom comes to rest. Windows sit on a 20-point grid, so in steps of 5 % every edge lands on a whole pixel
    /// and text stays sharp. Far out, where nothing is live, any zoom will do.
    static func restingScale(_ s: Double) -> Double { s < 0.4 ? s : (s * 20).rounded() / 20 }

    /// Aligned to the screen's pixels.
    func aligned(backing: Double) -> CanvasCamera {
        let k = scale * backing
        return CanvasCamera(x: (x * k).rounded() / k, y: (y * k).rounded() / k, scale: scale)
    }

    /// Shows `rect` centred in the part of the view the docks don't cover.
    static func showing(_ rect: CGRect, in viewport: CGSize, insets: CanvasInsets, maxScale: Double = 1) -> CanvasCamera {
        let w = max(viewport.width - insets.left - insets.right, 100), h = max(viewport.height - insets.top - insets.bottom, 100)
        var s = min(w / max(rect.width, 1), h / max(rect.height, 1), maxScale)
        if s >= 0.4 { s = (s * 20 + 1e-9).rounded(.down) / 20 }
        s = max(s, scales.lowerBound)
        return centred(rect, scale: s, in: viewport, insets: insets)
    }

    static func centred(_ rect: CGRect, scale s: Double, in viewport: CGSize, insets: CanvasInsets) -> CanvasCamera {
        let cx = insets.left + (viewport.width - insets.left - insets.right) / 2
        let cy = insets.top + (viewport.height - insets.top - insets.bottom) / 2
        return CanvasCamera(x: rect.midX - cx / s, y: rect.midY - cy / s, scale: s)
    }
}

/// Room taken by the bars floating over the board.
struct CanvasInsets: Equatable { var top = 52.0, left = 66.0, bottom = 88.0, right = 20.0 }

/// A pane on the board. Array order is stacking order (last = in front).
struct CanvasWindow: Codable, Equatable, Identifiable {
    var id: UUID { paneID }
    var paneID: UUID
    var frame: CGRect
}

struct CanvasArea: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var camera: CanvasCamera
}

struct CanvasBackground: Codable, Equatable {
    enum Kind: String, Codable { case engraving, theme, image, video }
    var kind = Kind.engraving
    /// File name in ~/.projectn/backgrounds.
    var file: String?
    /// 0 = as is, 1 = black.
    var dim = 0.4
    /// Video stops while ProjectN isn't the active app.
    var pauseInBackground = true
}

struct CanvasBoard: Codable, Equatable {
    var id = UUID()
    var name = "Canvas"
    var camera = CanvasCamera()
    var windows: [CanvasWindow] = []
    var areas: [CanvasArea] = []
}

/// ~/.projectn/canvas.json. Apart from state.json, so an older build can't drop it. A list of boards, so more than one
/// can be offered later.
struct CanvasFile: Codable, Equatable {
    var boards = [CanvasBoard()]
    var background = CanvasBackground()

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        boards = (try? c.decode([CanvasBoard].self, forKey: .boards)) ?? []
        if boards.isEmpty { boards = [CanvasBoard()] }
        background = (try? c.decode(CanvasBackground.self, forKey: .background)) ?? CanvasBackground()
    }
}

/// How much of a window exists right now. Terminals are cheap to keep but expensive to show while they print, so only
/// a few are ever live; the rest are a picture of their text, or just a title.
enum CanvasDetail: Equatable { case hidden, chip, preview, live }

enum CanvasLayout {
    static let grid = 20.0
    static let gap = 20.0
    static let defaultSize = CGSize(width: 760, height: 520)
    static let minSize = CGSize(width: 360, height: 240)
    static let maxLive = 6
    /// Windows this close to the view (points on screen) are drawn before they come into it.
    static let margin = 200.0
    /// Narrower than this on screen: only a title.
    static let chipWidth = 220.0

    static func snap(_ v: Double) -> Double { (v / grid).rounded() * grid }

    static func snap(_ r: CGRect) -> CGRect {
        CGRect(x: snap(r.minX), y: snap(r.minY), width: max(snap(r.width), minSize.width), height: max(snap(r.height), minSize.height))
    }

    static func bounds(_ windows: [CanvasWindow]) -> CGRect? {
        windows.isEmpty ? nil : windows.dropFirst().reduce(windows[0].frame) { $0.union($1.frame) }
    }

    /// `running`: panes that have a terminal. `current`: the detail each window has now, so one on the edge of a limit
    /// doesn't flip back and forth.
    static func details(_ windows: [CanvasWindow], camera: CanvasCamera, viewport: CGSize, focused: UUID?,
                        running: Set<UUID>, current: [UUID: CanvasDetail], maxLive: Int = maxLive) -> [UUID: CanvasDetail] {
        let view = camera.visible(viewport), near = view.insetBy(dx: -margin / camera.scale, dy: -margin / camera.scale)
        var out: [UUID: CanvasDetail] = [:]
        var candidates: [(id: UUID, rank: Double)] = []
        for (z, w) in windows.enumerated() {
            guard w.frame.intersects(near) else { out[w.id] = .hidden; continue }
            guard w.frame.width * camera.scale >= chipWidth else { out[w.id] = .chip; continue }
            out[w.id] = .preview
            let shown = w.frame.intersection(view)
            guard running.contains(w.id), !shown.isEmpty else { continue }
            let wasLive = current[w.id] == .live
            if w.id == focused {
                if camera.scale >= 0.4 { candidates.append((w.id, .infinity)) }
            } else if camera.scale >= (wasLive ? 0.55 : 0.6) {
                // By area on screen; ones already live, then the ones in front, win a tie.
                candidates.append((w.id, shown.width * shown.height * (wasLive ? 1.15 : 1) + Double(z)))
            }
        }
        for c in candidates.sorted(by: { $0.rank > $1.rank }).prefix(maxLive) { out[c.id] = .live }
        return out
    }

    /// The free place nearest to `center` for a new window: there, or beside one of the others.
    static func freeSpot(_ size: CGSize, near center: CGPoint, avoiding others: [CGRect]) -> CGRect {
        func rect(_ x: Double, _ y: Double) -> CGRect { CGRect(x: snap(x), y: snap(y), width: size.width, height: size.height) }
        func free(_ r: CGRect) -> Bool { !others.contains { $0.insetBy(dx: -gap + 1, dy: -gap + 1).intersects(r) } }
        let wanted = rect(center.x - size.width / 2, center.y - size.height / 2)
        if free(wanted) { return wanted }
        let beside = others.flatMap { o in
            [rect(o.maxX + gap, o.minY), rect(o.minX - gap - size.width, o.minY),
             rect(o.minX, o.maxY + gap), rect(o.minX, o.minY - gap - size.height)]
        }
        func distance(_ r: CGRect) -> Double { hypot(r.midX - center.x, r.midY - center.y) }
        // Something is always free: right of the rightmost window.
        return beside.filter(free).min { distance($0) < distance($1) } ?? rect((others.map(\.maxX).max() ?? 0) + gap, center.y)
    }

    /// Windows in rows, those of one project together, sizes kept.
    static func tidy(_ windows: [CanvasWindow], aspect: Double = 1.7, project: (UUID) -> UUID?) -> [CanvasWindow] {
        var order: [UUID?] = []
        for w in windows where !order.contains(project(w.id)) { order.append(project(w.id)) }
        let sorted = order.flatMap { p in windows.filter { project($0.id) == p } }
        let origin = bounds(windows)?.origin ?? .zero
        func rows(_ rowWidth: Double) -> [CanvasWindow] {
            var x = 0.0, y = 0.0, rowHeight = 0.0
            return sorted.map { w in
                if x > 0, x + w.frame.width > rowWidth { x = 0; y += rowHeight + gap; rowHeight = 0 }
                defer { x += w.frame.width + gap; rowHeight = max(rowHeight, w.frame.height) }
                return CanvasWindow(paneID: w.id, frame: CGRect(x: snap(origin.x) + x, y: snap(origin.y) + y, width: w.frame.width, height: w.frame.height))
            }
        }
        // The row length that lets everything be seen largest.
        func extent(_ ws: [CanvasWindow]) -> Double { bounds(ws).map { max($0.width / aspect, $0.height) } ?? 0 }
        let widest = windows.map(\.frame.width).max() ?? 0
        let best = (1...max(min(windows.count, 12), 1)).map { rows(Double($0) * (widest + gap)) }.min { extent($0) < extent($1) } ?? windows
        let frames = Dictionary(best.map { ($0.id, $0.frame) }, uniquingKeysWith: { a, _ in a })
        return windows.map { CanvasWindow(paneID: $0.paneID, frame: frames[$0.id] ?? $0.frame) }
    }
}

/// The branch a project folder is on, read from its .git (no git process).
enum GitBranch {
    static func of(_ path: String) -> String? {
        var dir = URL(fileURLWithPath: path).appendingPathComponent(".git")
        // A worktree: .git is a file that says where its folder is.
        if let link = try? String(contentsOf: dir, encoding: .utf8), link.hasPrefix("gitdir: ") {
            let target = link.dropFirst(8).trimmingCharacters(in: .whitespacesAndNewlines)
            dir = target.hasPrefix("/") ? URL(fileURLWithPath: target) : URL(fileURLWithPath: path).appendingPathComponent(target)
        }
        guard let head = try? String(contentsOf: dir.appendingPathComponent("HEAD"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return head.hasPrefix("ref: refs/heads/") ? String(head.dropFirst(16)) : String(head.prefix(7))
    }
}

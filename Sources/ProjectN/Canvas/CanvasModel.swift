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

/// A window on the board: a pane, a web page or a note. Array order is stacking order (last = in front).
struct CanvasWindow: Codable, Equatable, Identifiable {
    enum Kind: String, Codable { case pane, browser, note }
    /// The pane's id; a web page or note has one of its own.
    var id: UUID
    var frame: CGRect
    var kind: Kind?
    /// A note's text, or the address a web page is on.
    var text: String?
    /// Height of an agent's chat box (nil = the usual one).
    var chat: Double?
    var chatHidden: Bool?

    var type: Kind { kind ?? .pane }

    enum CodingKeys: String, CodingKey { case id = "paneID", frame, kind, text, chat, chatHidden }
}

struct CanvasArea: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var camera: CanvasCamera
}

struct CanvasBackground: Codable, Equatable {
    enum Kind: String, Codable { case blank, theme, image, video, url }
    var kind = Kind.blank
    /// File name in ~/.projectn/backgrounds.
    var file: String?
    /// 0 = as is, 1 = black.
    var dim = 0.4
    /// The address of a video or stream, played from where it is.
    var url: String?
    var sound: Bool?
    /// 0…1; nil = full. The Mac's own volume still applies on top.
    var volume: Double?
    /// Video stops while ProjectN isn't the active app.
    var pauseInBackground = true
}

struct CanvasBoard: Codable, Equatable, Identifiable {
    var id = UUID()
    var name = "Canvas"
    var camera = CanvasCamera()
    var windows: [CanvasWindow] = []
    var areas: [CanvasArea] = []
    /// Shows every pane of every workspace, on its own.
    var all: Bool?
    /// Shows every pane of one project, on its own.
    var projectID: UUID?

    /// Keeps itself in step with the workspaces (a board of your own holds what you put on it).
    var mirrors: Bool { all == true || projectID != nil }

    static var everything: CanvasBoard { CanvasBoard(name: "All panes", all: true) }
}

/// ~/.projectn/canvas.json. Apart from state.json, so an older build can't drop it. A list of boards, so more than one
/// can be offered later.
struct CanvasFile: Codable, Equatable {
    var boards = [CanvasBoard.everything]
    /// The board on screen.
    var current: UUID?
    var background = CanvasBackground()
    /// Control panels you moved, by `CanvasPanel`.
    var panels: [String: CGPoint]?

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        boards = (try? c.decode([CanvasBoard].self, forKey: .boards)) ?? []
        if boards.isEmpty { boards = [CanvasBoard.everything] }
        // From before boards filled themselves: the first one becomes the board with everything.
        if !boards.contains(where: { $0.all == true }) { boards[0].all = true }
        current = try? c.decode(UUID.self, forKey: .current)
        background = (try? c.decode(CanvasBackground.self, forKey: .background)) ?? CanvasBackground()
        panels = try? c.decode([String: CGPoint].self, forKey: .panels)
    }
}

/// How much of a window exists right now. Terminals are cheap to keep but expensive to show while they print, so only
/// a few are ever live; the rest are a picture of their text, or just a title.
enum CanvasDetail: Equatable { case hidden, chip, preview, live }

enum CanvasLayout {
    static let grid = 20.0
    static let gap = 20.0
    static let defaultSize = CGSize(width: 760, height: 640)
    static let browserSize = CGSize(width: 900, height: 640)
    static let noteSize = CGSize(width: 380, height: 300)
    static let minSize = CGSize(width: 360, height: 240)
    static let chatHeight = 120.0
    static let minChatHeight = 80.0
    /// What a terminal keeps however tall its chat box is made.
    static let minBodyHeight = 80.0
    static let maxLive = 6
    /// A web page costs far more than a terminal.
    static let maxLiveBrowsers = 3
    /// Web pages kept loaded, on screen or not.
    static let maxLoadedBrowsers = 4
    /// Windows this close to the view (points on screen) are drawn before they come into it.
    static let margin = 200.0
    /// Narrower than this on screen: only a title.
    static let chipWidth = 220.0

    static func snap(_ v: Double) -> Double { (v / grid).rounded() * grid }

    /// `frame` grown around its middle to three times the area of a normal pane, no larger than what the view shows
    /// at full size, and never smaller than it already is on a side that fits.
    static func expanded(_ frame: CGRect, in viewport: CGSize, insets: CanvasInsets) -> CGRect {
        let k = 3.0.squareRoot()
        func side(_ own: Double, _ normal: Double, _ room: Double, _ least: Double) -> Double {
            max((min(max(own, normal * k), room) / grid).rounded(.down) * grid, least)
        }
        let w = side(frame.width, defaultSize.width, viewport.width - insets.left - insets.right, minSize.width)
        let h = side(frame.height, defaultSize.height, viewport.height - insets.top - insets.bottom, minSize.height)
        return CGRect(x: snap(frame.midX - w / 2), y: snap(frame.midY - h / 2), width: w, height: h)
    }

    static func snap(_ r: CGRect) -> CGRect {
        CGRect(x: snap(r.minX), y: snap(r.minY), width: max(snap(r.width), minSize.width), height: max(snap(r.height), minSize.height))
    }

    static func bounds(_ windows: [CanvasWindow]) -> CGRect? {
        windows.isEmpty ? nil : windows.dropFirst().reduce(windows[0].frame) { $0.union($1.frame) }
    }

    /// A chat box of `wanted` height in a window with `available` points under its header.
    static func chat(_ wanted: Double?, available: Double) -> Double {
        min(max(wanted ?? chatHeight, minChatHeight), max(available - minBodyHeight, minChatHeight))
    }

    /// `running`: panes that have a terminal. `current`: the detail each window has now, so one on the edge of a limit
    /// doesn't flip back and forth.
    static func details(_ windows: [CanvasWindow], camera: CanvasCamera, viewport: CGSize, focused: UUID?,
                        running: Set<UUID>, current: [UUID: CanvasDetail], maxLive: Int = maxLive) -> [UUID: CanvasDetail] {
        let view = camera.visible(viewport), near = view.insetBy(dx: -margin / camera.scale, dy: -margin / camera.scale)
        var out: [UUID: CanvasDetail] = [:]
        var candidates: [(id: UUID, rank: Double, kind: CanvasWindow.Kind)] = []
        for (z, w) in windows.enumerated() {
            guard w.frame.intersects(near) else { out[w.id] = .hidden; continue }
            guard w.frame.width * camera.scale >= chipWidth else { out[w.id] = .chip; continue }
            // A note is only text: it's always itself.
            if w.type == .note { out[w.id] = .live; continue }
            out[w.id] = .preview
            let shown = w.frame.intersection(view)
            guard w.type == .browser || running.contains(w.id), !shown.isEmpty else { continue }
            let wasLive = current[w.id] == .live
            if w.id == focused {
                if camera.scale >= 0.4 { candidates.append((w.id, .infinity, w.type)) }
            } else if camera.scale >= (wasLive ? 0.55 : 0.6) {
                // By area on screen; ones already live, then the ones in front, win a tie.
                candidates.append((w.id, shown.width * shown.height * (wasLive ? 1.15 : 1) + Double(z), w.type))
            }
        }
        candidates.sort { $0.rank > $1.rank }
        for (kind, limit) in [(CanvasWindow.Kind.pane, maxLive), (.browser, maxLiveBrowsers)] {
            for c in candidates.filter({ $0.kind == kind }).prefix(limit) { out[c.id] = .live }
        }
        return out
    }

    /// A window resized from `old` to `new`, stopped where it would run into another.
    static func clamp(_ new: CGRect, from old: CGRect, avoiding others: [CGRect]) -> CGRect {
        var l = new.minX, r = new.maxX, t = new.minY, b = new.maxY
        for o in others where o.minY < old.maxY && o.maxY > old.minY {
            if o.minX >= old.maxX - 0.5 { r = min(r, o.minX) }
            if o.maxX <= old.minX + 0.5 { l = max(l, o.maxX) }
        }
        for o in others where o.minX < r && o.maxX > l {
            if o.minY >= old.maxY - 0.5 { b = min(b, o.minY) }
            if o.maxY <= old.minY + 0.5 { t = max(t, o.maxY) }
        }
        return CGRect(x: l, y: t, width: r - l, height: b - t)
    }

    /// `frame` if nothing is there, else the free place nearest to it.
    static func settle(_ frame: CGRect, avoiding others: [CGRect]) -> CGRect {
        others.contains { $0.intersects(frame) } ? freeSpot(frame.size, near: CGPoint(x: frame.midX, y: frame.midY), avoiding: others) : frame
    }

    /// No window on top of another. Those in `first` stay where they are; the rest move only if they must.
    static func separated(_ windows: [CanvasWindow], first: Set<UUID> = []) -> [CanvasWindow] {
        var placed: [CGRect] = windows.filter { first.contains($0.id) }.map(\.frame)
        var moved: [UUID: CGRect] = [:]
        for w in windows where !first.contains(w.id) {
            let f = settle(w.frame, avoiding: placed)
            placed.append(f)
            moved[w.id] = f
        }
        return windows.map { w in var out = w; out.frame = moved[w.id] ?? w.frame; return out }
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
                var moved = w
                moved.frame.origin = CGPoint(x: snap(origin.x) + x, y: snap(origin.y) + y)
                return moved
            }
        }
        // The row length that lets everything be seen largest.
        func extent(_ ws: [CanvasWindow]) -> Double { bounds(ws).map { max($0.width / aspect, $0.height) } ?? 0 }
        let widest = windows.map(\.frame.width).max() ?? 0
        let best = (1...max(min(windows.count, 12), 1)).map { rows(Double($0) * (widest + gap)) }.min { extent($0) < extent($1) } ?? windows
        let frames = Dictionary(best.map { ($0.id, $0.frame) }, uniquingKeysWith: { a, _ in a })
        return windows.map { w in var out = w; out.frame = frames[w.id] ?? w.frame; return out }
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

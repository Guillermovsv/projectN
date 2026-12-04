import AppKit
import AVFoundation
import Foundation
import Testing
@testable import ProjectN

@MainActor
struct CanvasTests {
    private let viewport = CGSize(width: 1400, height: 900)

    private func window(_ x: Double, _ y: Double, w: Double = 760, h: Double = 520) -> CanvasWindow {
        CanvasWindow(paneID: UUID(), frame: CGRect(x: x, y: y, width: w, height: h))
    }

    private func details(_ ws: [CanvasWindow], scale: Double = 1, focused: UUID? = nil, running: Set<UUID>? = nil,
                         current: [UUID: CanvasDetail] = [:]) -> [UUID: CanvasDetail] {
        CanvasLayout.details(ws, camera: CanvasCamera(x: 0, y: 0, scale: scale), viewport: viewport, focused: focused,
                             running: running ?? Set(ws.map(\.id)), current: current)
    }

    @Test func zoomKeepsThePointUnderThePointer() {
        let c = CanvasCamera(x: 120, y: -40, scale: 0.8), p = CGPoint(x: 333, y: 222)
        for s in [0.1, 0.55, 1.7] {
            let a = c.boardPoint(p), b = c.zoomed(to: s, around: p).boardPoint(p)
            #expect(abs(a.x - b.x) < 1e-6 && abs(a.y - b.y) < 1e-6)
        }
        #expect(c.zoomed(to: 9, around: p).scale == 2)
        #expect(c.zoomed(to: 0, around: p).scale == 0.1)
    }

    @Test func restingZoomPutsTheGridOnWholePixels() {
        for s in stride(from: 0.4, through: 2, by: 0.0137) {
            let px = CanvasCamera.restingScale(s) * CanvasLayout.grid
            #expect(abs(px - px.rounded()) < 1e-9)
        }
    }

    @Test func fitShowsEverythingBetweenTheDocks() {
        let r = CGRect(x: -500, y: 300, width: 3200, height: 1800), i = CanvasInsets()
        let c = CanvasCamera.showing(r, in: viewport, insets: i)
        #expect((r.minX - c.x) * c.scale >= i.left - 1 && (r.maxX - c.x) * c.scale <= viewport.width - i.right + 1)
        #expect((r.minY - c.y) * c.scale >= i.top - 1 && (r.maxY - c.y) * c.scale <= viewport.height - i.bottom + 1)
        #expect(CanvasCamera.showing(CGRect(x: 0, y: 0, width: 100, height: 100), in: viewport, insets: i).scale == 1)
    }

    @Test func detailFollowsSizeOnScreen() {
        let a = window(0, 0), far = window(9000, 0)
        #expect(details([a, far]) == [a.id: .live, far.id: .hidden])
        #expect(details([a], scale: 0.5)[a.id] == .preview)
        #expect(details([a], scale: 0.2)[a.id] == .chip)
        #expect(details([a], scale: 0.45, focused: a.id)[a.id] == .live)
        // A pane that isn't running is never started by being seen.
        #expect(details([a], running: [])[a.id] == .preview)
    }

    @Test func detailDoesntFlipAtTheLimit() {
        let a = window(0, 0)
        #expect(details([a], scale: 0.57, current: [a.id: .live])[a.id] == .live)
        #expect(details([a], scale: 0.57, current: [a.id: .preview])[a.id] == .preview)
    }

    @Test func onlyAFewAreLiveAndTheFocusedOneAlways() {
        let many = (0..<30).map { window(Double($0 % 6) * 380, Double($0 / 6) * 260, w: 360, h: 240) }
        let d = details(many, scale: 0.65, focused: many[29].id)
        #expect(d.values.filter { $0 == .live }.count == CanvasLayout.maxLive)
        #expect(d[many[29].id] == .live)
    }

    @Test func newWindowsNeverOverlap() {
        var frames: [CGRect] = []
        for _ in 0..<40 {
            let r = CanvasLayout.freeSpot(CanvasLayout.defaultSize, near: CGPoint(x: 700, y: 450), avoiding: frames)
            #expect(!frames.contains { $0.intersects(r) })
            #expect(r.minX.truncatingRemainder(dividingBy: 20) == 0 && r.minY.truncatingRemainder(dividingBy: 20) == 0)
            frames.append(r)
        }
    }

    @Test func tidyKeepsSizesAndNeverOverlaps() {
        var ws: [CanvasWindow] = []
        for i in 0..<9 {
            let w = Double(400 + i % 3 * 200), h = Double(300 + i % 2 * 100)
            ws.append(window(Double(i * 50), Double(i * 30), w: w, h: h))
        }
        let project = [UUID(), UUID()]
        let all = ws
        let out = CanvasLayout.tidy(all) { (id: UUID) -> UUID? in
            let i = all.firstIndex { $0.id == id } ?? 0
            return project[i % 2]
        }
        #expect(out.map(\.id) == ws.map(\.id))
        #expect(out.map(\.frame.size) == ws.map(\.frame.size))
        for a in out {
            for b in out where b.id != a.id { #expect(!a.frame.intersects(b.frame)) }
        }
    }

    @Test func savedBoardComesBack() throws {
        let url = TestHome.url.appendingPathComponent("canvas-\(UUID()).json")
        try FileManager.default.createDirectory(at: TestHome.url, withIntermediateDirectories: true)
        let a = CanvasController(url: url)
        a.saveArea()
        a.setBackground { $0.dim = 0.5 }
        a.saveNow()
        let b = CanvasController(url: url)
        #expect(b.board.areas.map(\.name) == ["Area 1"] && b.file.background.dim == 0.5)
        try Data("{}".utf8).write(to: url)
        #expect(CanvasController(url: url).windows.isEmpty)
    }

    @Test func gifsBecomeVideos() async throws {
        let gif = TestHome.url.appendingPathComponent("a-\(UUID()).gif")
        try FileManager.default.createDirectory(at: TestHome.url, withIntermediateDirectories: true)
        let dest = try #require(CGImageDestinationCreateWithURL(gif as CFURL, "com.compuserve.gif" as CFString, 5, nil))
        for i in 0..<5 {
            let c = try #require(CGContext(data: nil, width: 320, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            c.setFillColor(CGColor(red: Double(i) / 5, green: 0.3, blue: 0.6, alpha: 1))
            c.fill(CGRect(x: 0, y: 0, width: 320, height: 200))
            CGImageDestinationAddImage(dest, try #require(c.makeImage()), [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.2]] as CFDictionary)
        }
        #expect(CGImageDestinationFinalize(dest))
        let (kind, name) = try await CanvasBackgroundFiles.importFile(gif)
        #expect(kind == .video)
        let length = try await AVURLAsset(url: CanvasBackgroundFiles.dir.appendingPathComponent(name)).load(.duration).seconds
        #expect(abs(length - 1) < 0.05)
    }

    @Test func theAskCardSaysWhatItApproves() {
        let screen = ["● Publishing", "", "╭──────╮", "│ Bash command │", "│              │", "│   npm run catalog:publish │", "│   Publish the catalog │", "",
                      "│ Do you want to proceed? │", "│ ❯ 1. Yes │", "│   2. No │", "╰──────╯"]
        #expect(TerminalSession.promptContext(screen, question: "Do you want to proceed?") == "npm run catalog:publish Publish the catalog")
        #expect(TerminalSession.promptContext(["Do you want to proceed?"], question: "Do you want to proceed?") == nil)
    }

    @Test func readsTheBranch() throws {
        let dir = TestHome.projects.appendingPathComponent("branch-\(UUID())")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(".git"), withIntermediateDirectories: true)
        #expect(GitBranch.of(dir.path) == nil)
        try Data("ref: refs/heads/feat/checkout\n".utf8).write(to: dir.appendingPathComponent(".git/HEAD"))
        #expect(GitBranch.of(dir.path) == "feat/checkout")
    }
}

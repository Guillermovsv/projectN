import AppKit
import AVFoundation
import Foundation
import Testing
@testable import ProjectN

@MainActor
struct CanvasTests {
    private let viewport = CGSize(width: 1400, height: 900)

    private func window(_ x: Double, _ y: Double, w: Double = 760, h: Double = 520) -> CanvasWindow {
        CanvasWindow(id: UUID(), frame: CGRect(x: x, y: y, width: w, height: h))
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

    @Test func expandedIsThreeTimesAPaneAndFitsTheView() {
        let own = CGRect(origin: .zero, size: CanvasLayout.defaultSize), i = CanvasInsets()
        let big = CanvasLayout.expanded(own, in: CGSize(width: 2400, height: 1500), insets: i)
        let times = big.width * big.height / (own.width * own.height)
        #expect(times > 2.8 && times < 3.1)
        #expect(abs(big.midX - own.midX) <= CanvasLayout.grid && abs(big.midY - own.midY) <= CanvasLayout.grid)
        let small = CanvasLayout.expanded(own, in: viewport, insets: i)
        #expect(small.width <= viewport.width - i.left - i.right && small.height <= viewport.height - i.top - i.bottom)
        #expect(small.width > own.width)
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

    @Test func startsBlankAlsoForAnOlderFile() throws {
        #expect(CanvasBackground().kind == .blank)
        // A canvas.json from when the app came with a picture, and boards didn't fill themselves.
        let old = #"{"background":{"kind":"engraving","dim":0.4,"pauseInBackground":true},"boards":[{"id":"9D350A87-86DB-4719-8C5A-7FBB2BC3BE89","name":"Canvas","camera":{"x":0,"y":0,"scale":1},"areas":[],"windows":[{"paneID":"DFE8C8F2-3561-40D1-928C-4EA04F8F2035","frame":[[800,-120],[760,520]]}]}]}"#
        let f = try JSONDecoder().decode(CanvasFile.self, from: Data(old.utf8))
        #expect(f.background.kind == .blank)
        #expect(f.boards[0].all == true && f.boards[0].windows.map(\.type) == [.pane])
        #expect(f.boards[0].windows[0].frame == CGRect(x: 800, y: -120, width: 760, height: 520))
    }

    @Test func pagesHaveTheirOwnLimitAndNotesNeedNone() {
        var many = (0..<24).map { window(Double($0 % 6) * 380, Double($0 / 6) * 260, w: 360, h: 240) }
        for i in 0..<8 { many[i].kind = .browser }
        for i in 8..<16 { many[i].kind = .note }
        let d = details(many, scale: 0.65, running: Set(many.map(\.id)))
        func live(_ k: CanvasWindow.Kind) -> Int { many.filter { $0.type == k && d[$0.id] == .live }.count }
        #expect(live(.browser) == CanvasLayout.maxLiveBrowsers)
        #expect(live(.pane) == CanvasLayout.maxLive)
        #expect(live(.note) == 8)
    }

    @Test func theChatBoxAlwaysLeavesRoomForTheTerminal() {
        #expect(CanvasLayout.chat(nil, available: 580) == CanvasLayout.chatHeight)
        #expect(CanvasLayout.chat(900, available: 580) == 580 - CanvasLayout.minBodyHeight)
        #expect(CanvasLayout.chat(10, available: 580) == CanvasLayout.minChatHeight)
        #expect(CanvasLayout.chat(nil, available: 150) == CanvasLayout.minChatHeight)
    }

    @Test func aClosedWindowTakesItsFloatingChatBoxWithIt() async throws {
        let store = Store()
        defer { store.terminateAll() }
        store.settings.claudeCommand = "/usr/bin/true"
        let dir = TestHome.projects.appendingPathComponent("float-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let w = store.createWorkspace(name: "float", projectIDs: [store.addProject(url: dir).id])
        let pane = try #require(store.addPane(tool: .claude, in: w.id, space: w.spaces[0].id))
        for _ in 0..<200 where store.runtimes[pane.id] == nil { try await Task.sleep(for: .milliseconds(50)) }
        let canvas = CanvasController(url: TestHome.url.appendingPathComponent("canvas-\(UUID()).json"))
        canvas.adopt(store)
        canvas.showProject(pane.projectID)
        canvas.syncPanes()
        let frame = try #require(canvas.window(pane.id)).frame
        // Away from 100%, the focused window's chat box floats over the board.
        canvas.cameraSettled(CanvasCamera(x: frame.minX - 100, y: frame.minY - 100, scale: 0.8))
        let surface = CanvasSurfaceView(controller: canvas)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1600, height: 1200), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil }
        canvas.view.viewport = window.frame.size
        window.contentView = surface
        surface.layoutSubtreeIfNeeded()
        canvas.focus(pane.id, typing: false)
        surface.sync()
        surface.sync()
        #expect(surface.chatLayer.subviews.count == 1)
        store.closePane(pane.id, in: w.id)
        canvas.dropClosedPanes()
        surface.sync()
        #expect(surface.chatLayer.subviews.isEmpty)
    }

    @Test func theCanvasShowsTheSamePanesAsTheWorkspaces() throws {
        let store = Store()
        defer { store.terminateAll() }
        func project(_ name: String) throws -> (Project, Workspace) {
            let dir = TestHome.projects.appendingPathComponent("\(name)-\(UUID())")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let p = store.addProject(url: dir)
            return (p, store.createWorkspace(name: name, projectIDs: [p.id]))
        }
        let (a, wa) = try project("alpha"), (b, wb) = try project("beta")
        let one = try #require(store.addPane(tool: .terminal, in: wa.id, space: wa.spaces[0].id))
        let two = try #require(store.addPane(tool: .terminal, in: wb.id, space: wb.spaces[0].id))
        let canvas = CanvasController(url: TestHome.url.appendingPathComponent("canvas-\(UUID()).json"))
        canvas.adopt(store)
        canvas.syncPanes()
        let mine = { Set(canvas.windows.map(\.id)).intersection([one.id, two.id]) }
        #expect(mine() == [one.id, two.id])
        // A new pane appears, and none can be taken off: the counts always match.
        let three = try #require(store.addPane(tool: .terminal, in: wa.id, space: wa.spaces[0].id))
        canvas.syncPanes()
        #expect(canvas.window(three.id) != nil)
        canvas.remove(one.id)
        canvas.syncPanes()
        #expect(canvas.window(one.id) != nil)
        // Expanding is only how it's drawn: the board keeps the window's size.
        canvas.view.viewport = CGSize(width: 2000, height: 1300)
        let kept = try #require(canvas.window(one.id)).frame
        canvas.toggleExpand(one.id)
        let shown = try #require(canvas.shownWindows.first { $0.id == one.id }).frame
        #expect(shown.width * shown.height > kept.width * kept.height && canvas.window(one.id)?.frame == kept)
        canvas.toggleExpand(one.id)
        #expect(canvas.expanded == nil)
        // A project's own canvas has only its panes.
        canvas.showProject(b.id)
        #expect(canvas.windows.map(\.id) == [two.id] && canvas.board.projectID == b.id)
        canvas.showProject(a.id)
        #expect(Set(canvas.windows.map(\.id)) == [one.id, three.id])
        let boards = canvas.file.boards.count
        canvas.showProject(b.id)
        #expect(canvas.file.boards.count == boards)
        // A board of your own holds only what you put there.
        canvas.newBoard()
        canvas.syncPanes()
        #expect(canvas.windows.isEmpty)
        let note = canvas.addNote()
        canvas.setText("buy milk", of: note)
        canvas.saveNow()
        // Closing all of a board's panes ends those and leaves the other projects' alone.
        let own = canvas.board.id
        canvas.showProject(a.id)
        canvas.end(canvas.paneIDs)
        #expect(canvas.windows.isEmpty && canvas.locate(one.id) == nil && canvas.locate(three.id) == nil)
        #expect(canvas.locate(two.id) != nil)
        canvas.switchBoard(own)
        // A closed pane leaves every board.
        store.closePane(two.id, in: wb.id)
        canvas.dropClosedPanes()
        #expect(!canvas.file.boards.contains { $0.windows.contains { $0.id == two.id } })
        #expect(canvas.window(note)?.text == "buy milk")
    }

    @Test func aMovedPanelStaysInsideAndAgainstItsEdge() throws {
        let area = CGSize(width: 1400, height: 900), size = CGSize(width: 200, height: 40)
        let corner = CanvasPanel.fraction(of: CGPoint(x: 5000, y: -80), size: size, in: area)
        #expect(corner == CGPoint(x: 1, y: 0))
        #expect(CanvasPanel.origin(of: corner, size: size, in: CGSize(width: 900, height: 600)) == CGPoint(x: 700, y: 0))
        #expect(CanvasPanel.origin(of: corner, size: size, in: CGSize(width: 100, height: 20)) == .zero)
        let usual = CanvasPanel.defaults([.add: size, .ask: size, .video: size], in: area)
        #expect(usual[.add] == CGPoint(x: 496, y: 850) && usual[.ask] == CGPoint(x: 704, y: 850) && usual[.video] == CGPoint(x: 1188, y: 48))
        let canvas = CanvasController(url: TestHome.url.appendingPathComponent("canvas-\(UUID()).json"))
        canvas.placePanel(.video, at: corner)
        #expect(try JSONDecoder().decode(CanvasFile.self, from: JSONEncoder().encode(canvas.file)).panels == ["video": corner])
        canvas.placePanel(.video, at: nil)
        #expect(canvas.file.panels == nil)
    }

    @Test func onlyAnotherAppListeningAndPlayingIsACall() {
        func p(_ pid: pid_t, _ id: String, _ input: Bool, _ output: Bool) -> AudioProcesses.Process { .init(pid: pid, bundleID: id, input: input, output: output) }
        #expect(AudioProcesses.isCall([p(2, "us.zoom.xos", true, true)], me: 1))
        #expect(!AudioProcesses.isCall([p(1, "dev.projectn.app", true, true)], me: 1))
        #expect(!AudioProcesses.isCall([p(2, "com.apple.Music", false, true), p(3, "com.apple.corespeechd", true, false)], me: 1))
        #expect(!AudioProcesses.isCall([p(4, "com.bearisdriving.BGM.App", true, true)], me: 1))
    }

    /// A real player, unmuted at volume 0 so nothing is heard. Needs the network: PROJECTN_LIVE_VIDEO=1.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PROJECTN_LIVE_VIDEO"] != nil))
    func aSitesPlayerTakesTheSoundSetting() async throws {
        let stream = try #require(CanvasStream.of("https://www.youtube.com/watch?v=G7yik5fiCMY"))
        let video = CanvasWebVideo(stream)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 360), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        video.frame = NSRect(x: 0, y: 0, width: 640, height: 360)
        window.contentView?.addSubview(video)
        window.orderFrontRegardless()
        defer { video.close(); window.close() }
        // Asked before the page has loaded, as the canvas does.
        video.play(true, sound: true, volume: 0)
        func player() async throws -> String {
            try await video.web.evaluateJavaScript("JSON.stringify([window.pnPlayer?.muted, window.pnPlayer?.volume, window.pnPlayer?.playerState])") as? String ?? ""
        }
        var state = ""
        for _ in 0..<30 where state != "[false,0,1]" {
            try await Task.sleep(for: .seconds(1))
            state = (try? await player()) ?? ""
        }
        #expect(state == "[false,0,1]")
    }

    @Test func readsBackgroundAddresses() {
        func embed(_ t: String) -> String? { if case .embed(let u)? = CanvasStream.of(t) { return u.absoluteString }; return nil }
        for t in ["https://www.youtube.com/watch?v=jfKfPfyJRdk", "youtu.be/jfKfPfyJRdk", "https://youtube.com/live/jfKfPfyJRdk?si=x", "https://www.youtube.com/shorts/jfKfPfyJRdk"] {
            #expect(embed(t)?.hasPrefix("https://www.youtube.com/embed/jfKfPfyJRdk?autoplay=1&mute=1") == true || embed(t)?.contains("/embed/jfKfPfyJRdk?enablejsapi=1") == true, "\(t)")
        }
        #expect(embed("https://www.youtube.com/playlist?list=PLabc_1")?.contains("/embed/videoseries?") == true)
        #expect(embed("https://youtu.be/jfKfPfyJRdk?t=90")?.hasSuffix("&start=90") == true)
        #expect(embed("https://vimeo.com/76979871")?.hasPrefix("https://player.vimeo.com/video/76979871?autoplay=1") == true)
        #expect(embed("https://www.twitch.tv/somechannel")?.contains("channel=somechannel") == true)
        // Nothing but an id ever reaches a player's address.
        #expect(embed("https://www.youtube.com/watch?v=a%22%3E%3Cscript") == nil)
        #expect(CanvasStream.of("https://example.com/live/index.m3u8?token=1") == .media(URL(string: "https://example.com/live/index.m3u8?token=1")!))
        #expect(CanvasStream.of("http://192.168.1.5:8000/clip.mp4") == .media(URL(string: "http://192.168.1.5:8000/clip.mp4")!))
        #expect(CanvasStream.of("https://example.com/cam") == .page(URL(string: "https://example.com/cam")!))
        for bad in ["", "hello", "rtsp://cam.local/stream", "file:///etc/passwd", "javascript:alert(1)"] { #expect(CanvasStream.of(bad) == nil, "\(bad)") }
    }

    @Test func windowsNeverStack() {
        let a = window(0, 0), b = window(100, 100), c = window(2000, 0)
        let out = CanvasLayout.separated([a, b, c])
        #expect(out[0].frame == a.frame && out[2].frame == c.frame && !out[1].frame.intersects(a.frame) && !out[1].frame.intersects(c.frame))
        // The ones just moved keep their place; the others make room.
        let pushed = CanvasLayout.separated([a, b], first: [b.id])
        #expect(pushed[1].frame == b.frame && !pushed[0].frame.intersects(b.frame))
        // Resizing stops at the neighbour.
        let left = CGRect(x: 0, y: 0, width: 400, height: 300), right = CGRect(x: 420, y: 0, width: 400, height: 300), below = CGRect(x: 0, y: 340, width: 400, height: 300)
        let grown = CanvasLayout.clamp(CGRect(x: 0, y: 0, width: 700, height: 600), from: left, avoiding: [right, below])
        #expect(grown == CGRect(x: 0, y: 0, width: 420, height: 340))
    }

    @Test func draggingOntoAWindowSwapsOrShares() throws {
        let store = Store()
        defer { store.terminateAll() }
        let dir = TestHome.projects.appendingPathComponent("drop-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let p = store.addProject(url: dir), ws = store.createWorkspace(name: "Drop", projectIDs: [p.id])
        let agent = try #require(store.addPane(tool: .terminal, in: ws.id, space: ws.spaces[0].id))
        store.updatePane(agent.id, in: ws.id) { $0.tool = .claude }
        let canvas = CanvasController(url: TestHome.url.appendingPathComponent("canvas-\(UUID()).json"))
        canvas.adopt(store)
        canvas.newBoard()
        canvas.add([agent.id], show: false)
        let note = canvas.addNote("the checkout is slow")
        let a = try #require(canvas.window(agent.id)).frame, n = try #require(canvas.window(note)).frame
        #expect(!a.intersects(n))
        canvas.swap(agent.id, note)
        #expect(canvas.window(agent.id)?.frame == n && canvas.window(note)?.frame == a)
        #expect(canvas.canShare(note, with: agent.id) && !canvas.canShare(agent.id, with: note))
        canvas.share(note, with: agent.id)
        #expect(store.composer(agent.id).text == "the checkout is slow")
        // Dropped on top of another, a window lands beside it.
        canvas.move(note, to: try #require(canvas.window(agent.id)).frame)
        #expect(!(try #require(canvas.window(note)).frame.intersects(try #require(canvas.window(agent.id)).frame)))
    }
}

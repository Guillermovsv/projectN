import SwiftUI

/// The bars floating over the board.
struct CanvasHUD: View {
    @ObservedObject var canvas: CanvasController
    @ViewState private var barHovered = false
    @ViewState private var hideBar: DispatchWorkItem?
    @ViewState private var size = CGSize(width: 1400, height: 900)
    private var width: Double { size.width }
    @EnvironmentObject var assistant: AssistantController

    var body: some View {
        let barShown = canvas.barPinned || barHovered
        if canvas.usingBackground {
            CanvasBackgroundBar(canvas: canvas)
        } else {
            board(barShown)
        }
    }

    private func board(_ barShown: Bool) -> some View {
        ZStack {
            VStack(spacing: 0) {
                // The project bar stays in the middle; the sides give way in a narrow window.
                ZStack {
                    HStack(spacing: 0) {
                        if width > 1000 { CanvasBreadcrumb(canvas: canvas) }
                        Spacer(minLength: 0)
                        CanvasTools(canvas: canvas, compact: width < 1250)
                    }
                    CanvasProjectBar(canvas: canvas)
                }
                .padding(.horizontal, 4).padding(.top, 3)
                .offset(y: barShown ? 0 : -60)
                .allowsHitTesting(barShown)
                .onHover(perform: hover)
                Spacer(minLength: 0)
            }
            if !canvas.barPinned {
                // The top edge brings the bar back.
                VStack { Color.clear.frame(height: 5).contentShape(Rectangle()).onHover(perform: hover); Spacer(minLength: 0) }
            }
            if canvas.windows.isEmpty { CanvasEmpty(canvas: canvas) }
            if !canvas.docksShown { CanvasFloatingAsk(orb: assistant.orb) }
            if canvas.docksShown { panels }
            if !canvas.panelsLocked { VStack { CanvasUnlockedBar(canvas: canvas).padding(.top, 48); Spacer(minLength: 0) } }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
        .animation(.easeOut(duration: 0.18), value: barShown)
        .animation(.easeOut(duration: 0.18), value: canvas.docksShown)
    }

    /// The control panels, each where you put it.
    private var panels: some View {
        CanvasPanelsLayout(places: canvas.file.panels ?? [:]) {
            CanvasAreas(canvas: canvas).canvasPanel(.areas, canvas, in: size)
            if width > 1500 { extras.canvasPanel(.extras, canvas, in: size) }
            CanvasDock(canvas: canvas, compact: width < 1550, area: size)
            CanvasVideoControls(canvas: canvas).canvasBar().canvasPanel(.video, canvas, in: size)
            if width > 1180 { CanvasZoom(canvas: canvas, view: canvas.view).canvasPanel(.zoom, canvas, in: size) }
            if !canvas.selection.isEmpty { CanvasSelection(canvas: canvas) }
        }
        .coordinateSpace(.named(CanvasPanel.space))
    }

    private var extras: some View {
        CanvasOptions(canvas: canvas) { Label("Extras", systemImage: "ellipsis") }
            .padding(.horizontal, 12).frame(height: 32)
            .canvasBar()
    }

    private func hover(_ inside: Bool) {
        hideBar?.cancel()
        if inside { barHovered = true; return }
        let work = DispatchWorkItem { barHovered = false }
        hideBar = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: work)
    }
}

private extension View {
    func canvasBar(_ radius: CGFloat = 11, border: Color = .primary.opacity(0.1)) -> some View {
        background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Color(nsColor: CanvasStyle.bar)))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(border))
    }
}

private let amber = Color(nsColor: CanvasStyle.amber)

/// All that stays on screen while you use the video: the way back, and another address.
private struct CanvasBackgroundBar: View {
    let canvas: CanvasController

    var body: some View {
        VStack {
            HStack(spacing: 8) {
                Button { canvas.useBackground(false) } label: {
                    Label("Back to Windows (esc)", systemImage: "rectangle.on.rectangle").fontWeight(.medium).fixedSize()
                        .padding(.horizontal, 12).frame(height: 30).contentShape(Rectangle())
                }
                .buttonStyle(.plain).handCursor()
                .canvasBar()
                CanvasAddressBar(canvas: canvas)
            }
            .padding(.top, 6)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
    }
}

/// Top left, around the traffic lights: the project and branch in focus.
private struct CanvasBreadcrumb: View {
    @EnvironmentObject var store: Store
    @ObservedObject var canvas: CanvasController

    var body: some View {
        let focused = canvas.focusedID.flatMap { canvas.locate($0) }
        let project = (canvas.board.projectID ?? focused?.pane.projectID).flatMap { store.project($0) }
        HStack(spacing: 8) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 18, height: 18)
            Text("ProjectN").fontWeight(.semibold)
            // A project's canvas is named by the project.
            if canvas.board.projectID == nil {
                chevron
                Menu { CanvasBoardItems(canvas: canvas) } label: { Text(canvas.board.name).lineLimit(1) }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().help("Boards")
            }
            chevron
            projects(project)
            if let branch = focused.flatMap({ canvas.branch(of: $0.pane) }) {
                chevron
                Image(systemName: "arrow.triangle.branch").font(.caption2.bold()).foregroundStyle(.black)
                    .frame(width: 16, height: 16).background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: CanvasStyle.green)))
                Text(branch).font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle).frame(maxWidth: 150, alignment: .leading).fixedSize()
            }
            if store.needsInputCount > 0 { Text("◆ \(store.needsInputCount)").font(.callout.weight(.semibold)).foregroundStyle(amber) }
        }
        .padding(.leading, Chrome.trafficLightsWidth - 6).padding(.trailing, 12)
        .frame(height: 34)
        .background(WindowDragArea())
        .canvasBar()
    }

    private var chevron: some View { Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(.tertiary) }

    private func projects(_ current: Project?) -> some View {
        HStack(spacing: 6) {
            if let current {
                Text(current.name.prefix(2).uppercased()).font(.system(size: 8, weight: .heavy)).foregroundStyle(.white)
                    .frame(width: 18, height: 16).background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: CanvasStyle.coral)))
            }
            Menu {
                if let all = canvas.file.boards.first(where: { $0.all == true }) { Button("All panes") { canvas.switchBoard(all.id) } }
                Divider()
                ForEach(store.state.projects) { p in Button(p.name) { canvas.showProject(p.id) } }
            } label: { Text(current?.name ?? "All projects").fontWeight(.semibold) }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .help("Go to a project's canvas (⌘K)")
        }
    }
}

/// Top centre: the views, Settings and options.
private struct CanvasProjectBar: View {
    @EnvironmentObject var nav: NavigationModel
    @EnvironmentObject var panel: RightPanelModel
    @ObservedObject var canvas: CanvasController

    var body: some View {
        HStack(spacing: 6) {
            ViewModeSwitch()
            Button { nav.openSettings(.appearance, panel: panel) } label: { Image(systemName: "gearshape") }
                .buttonStyle(ChromeButtonStyle()).help("Settings (⌘,)")
            CanvasOptions(canvas: canvas) { Image(systemName: "ellipsis") }.frame(width: 24)
        }
        .padding(.horizontal, 6)
        .frame(height: 34)
        .background(WindowDragArea())
        .canvasBar()
        .fixedSize()
    }
}

/// Top right.
private struct CanvasTools: View {
    @EnvironmentObject var nav: NavigationModel
    @EnvironmentObject var panel: RightPanelModel
    let canvas: CanvasController
    let compact: Bool

    var body: some View {
        HStack(spacing: 6) {
            if !compact { ActiveCounts() }
            Button { nav.openSwitcher() } label: { Image(systemName: "magnifyingglass") }
                .buttonStyle(ChromeButtonStyle()).help("Go to project (⌘K)")
            UpdatesButton()
            CanvasInbox(canvas: canvas) { n in
                Image(systemName: "bell").overlay(alignment: .topTrailing) { if n > 0 { Circle().fill(amber).frame(width: 6, height: 6).offset(x: 2, y: -2) } }
            }
            Button { panel.toggle() } label: { Image(systemName: "sidebar.right") }
                .buttonStyle(ChromeButtonStyle()).help("Files, Activity, Browser and Assistant (⌥⌘0)")
        }
        .padding(.horizontal, 6)
        .frame(height: 34)
        .background(WindowDragArea())
        .canvasBar()
        .fixedSize()
    }
}

private struct CanvasOptions<L: View>: View {
    @ObservedObject var canvas: CanvasController
    @ViewBuilder let label: () -> L

    var body: some View {
        Menu {
            Section("Background") {
                Button("Blank") { canvas.setBackground { $0.kind = .blank; $0.file = nil } }
                Button("Theme Gradient") { canvas.setBackground { $0.kind = .theme; $0.file = nil } }
                Button("Choose Image, GIF or Video…") { canvas.pickBackground() }
                Button("Video from a URL (YouTube, Stream)…") { canvas.askBackgroundAddress() }
                Button("Interact with the Video (⌥⌘B)") { canvas.useBackground(true) }.disabled(!canvas.backgroundCanBeUsed)
                Picker("Dim", selection: Binding(get: { canvas.file.background.dim }, set: { v in canvas.setBackground { $0.dim = v } })) {
                    ForEach([0, 0.2, 0.4, 0.6, 0.8], id: \.self) { Text("\(Int($0 * 100)) %").tag($0) }
                }
                Toggle("Play the Video's Sound", isOn: Binding(
                    get: { canvas.file.background.sound == true }, set: { v in canvas.setBackground { $0.sound = v ? true : nil } }))
                Toggle("Pause Video When ProjectN Isn't Active", isOn: Binding(
                    get: { canvas.file.background.pauseInBackground }, set: { v in canvas.setBackground { $0.pauseInBackground = v } }))
            }
            Section("Board") { CanvasBoardItems(canvas: canvas) }
            Section {
                Button("New Web Page") { canvas.addBrowser() }
                Button("New Note") { canvas.addNote() }
                Button("Tidy Windows") { canvas.tidy() }
                Button("Fit All Windows (⌘0)") { canvas.fitAll() }
            }
            Section {
                Button("Close All Panes…", role: .destructive) { canvas.closeAllPanes() }.disabled(canvas.paneIDs.isEmpty)
            }
            Section {
                Toggle("Chat Boxes", isOn: $canvas.chatShown)
                Toggle("Keep the Top Bar Visible (⌘B)", isOn: $canvas.barPinned)
                Toggle("Show Docks (⇧⌘B)", isOn: $canvas.docksShown)
                Toggle("Lock Panels", isOn: $canvas.panelsLocked)
                Button("Reset Panel Positions") { canvas.resetPanels() }.disabled(canvas.file.panels == nil)
            }
        } label: { label() }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().handCursor()
        .help("Background, boards, tidy and bars")
    }
}

/// Panes waiting for your answer, wherever they are.
private struct CanvasInbox<L: View>: View {
    @EnvironmentObject var store: Store
    let canvas: CanvasController
    @ViewBuilder let label: (Int) -> L
    @ViewState private var shown = false

    var body: some View {
        let waiting = store.agents.filter { store.needsInputIDs.contains($0.id) }
        Button { shown.toggle() } label: { label(waiting.count).contentShape(Rectangle()) }
            .buttonStyle(.hover)
            .help(waiting.isEmpty ? "Nothing needs you" : "\(waiting.count) waiting for you")
            .popover(isPresented: $shown) {
                ActivityView(open: { e in shown = false; canvas.show(e.pane.id) })
                    .frame(width: 340, height: 460)
            }
    }
}

private struct CanvasPaneRow: View {
    let title: String, detail: String, tool: Tool
    var body: some View {
        HStack(spacing: 8) {
            Image(nsImage: ToolLogo.image(tool, size: 18))
            VStack(alignment: .leading, spacing: 1) {
                Text(title).lineLimit(1)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .contentShape(Rectangle())
    }
}

/// The background video: play or pause, sound and volume, and the player itself.
private struct CanvasVideoControls: View {
    @ObservedObject var canvas: CanvasController

    var body: some View {
        let sound = canvas.file.background.sound == true, volume = canvas.file.background.volume ?? 1
        HStack(spacing: 4) {
            Text("Video").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).padding(.trailing, 2)
            if canvas.backgroundCanBeUsed { playback(sound: sound, volume: volume) }
            CanvasAddress(canvas: canvas, titled: !canvas.backgroundCanBeUsed)
        }
        .padding(.horizontal, 10).frame(height: 36)
        .fixedSize()
    }

    @ViewBuilder private func playback(sound: Bool, volume: Double) -> some View {
        button(canvas.backgroundPaused ? "play.fill" : "pause.fill", canvas.backgroundPaused ? "Play the video" : "Pause the video") {
            canvas.toggleBackgroundPause()
        }
        button(sound && volume > 0 ? "speaker.wave.2.fill" : "speaker.slash.fill", sound && volume > 0 ? "Mute the video" : "Play the video's sound") {
            let on = !(sound && volume > 0)
            canvas.setBackground { $0.sound = on ? true : nil; if on, $0.volume == 0 { $0.volume = nil } }
        }
        // Moving it turns the sound on.
        Slider(value: Binding(get: { sound ? volume : 0 }, set: { v in canvas.setBackground { $0.volume = v; $0.sound = v > 0 ? true : nil } }), in: 0...1)
            .controlSize(.mini).frame(width: 96).help("Video volume")
        button("play.rectangle", "All the player's controls (⌥⌘B)") { canvas.useBackground(true) }
    }

    private func button(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 24, height: 26).contentShape(Rectangle()) }
            .buttonStyle(.plain).hoverHighlight(inset: 0).help(help)
    }
}

/// While you use the video: its address, to type or paste another over it.
private struct CanvasAddressBar: View {
    @ObservedObject var canvas: CanvasController
    @ViewState private var text = ""
    @ViewState private var refused = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: refused ? "exclamationmark.triangle.fill" : "link").foregroundStyle(refused ? Color.orange : .secondary)
            TextField("Type or paste a video address, then Return", text: $text)
                .textFieldStyle(.plain).frame(width: 380)
                .onSubmit(play)
                .onExitCommand { canvas.useBackground(false) }
                .onChange(of: text) { refused = false }
        }
        .padding(.horizontal, 10).frame(height: 30)
        .canvasBar(border: refused ? .orange : .primary.opacity(0.1))
        .help(refused ? "That isn't a web address that can be played. Use one starting with http or https." : "The address of the video behind the windows")
        .onAppear { text = current }
        .onChange(of: current) { text = current }
    }

    private var current: String { canvas.file.background.kind == .url ? canvas.file.background.url ?? "" : "" }

    private func play() {
        guard canvas.setBackgroundAddress(text) else { return refused = true }
        // The keyboard goes back to the board, so esc still leaves the video.
        canvas.surface?.window?.makeFirstResponder(canvas.surface)
    }
}

/// Type or paste the address of the video behind the windows.
private struct CanvasAddress: View {
    @ObservedObject var canvas: CanvasController
    let titled: Bool
    @ViewState private var shown = false

    var body: some View {
        Button { shown.toggle() } label: {
            Group {
                if titled { Label("Add a URL", systemImage: "link") } else { Image(systemName: "link") }
            }
            .fixedSize().padding(.horizontal, titled ? 8 : 0).frame(minWidth: 24, minHeight: 26).contentShape(Rectangle())
        }
        .buttonStyle(.plain).hoverHighlight(inset: 0).help("Video from a URL")
        .popover(isPresented: $shown) { CanvasAddressForm(canvas: canvas) { shown = false } }
    }
}

private struct CanvasAddressForm: View {
    let canvas: CanvasController
    let done: () -> Void
    @ViewState private var text = ""
    @ViewState private var refused = false
    @FocusState private var typing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Video from a URL").fontWeight(.semibold)
            HStack(spacing: 6) {
                TextField("https://www.youtube.com/watch?v=…", text: $text)
                    .textFieldStyle(.roundedBorder).focused($typing).onSubmit(play)
                    .onChange(of: text) { refused = false }
                Button("Play", action: play).disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            Text(refused ? "That isn't a web address that can be played. Use one starting with http or https."
                         : "YouTube, Vimeo, Twitch, MP4, HLS (.m3u8) or any web page. Press Return to play.")
                .font(.caption).foregroundStyle(refused ? Color.orange : .secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(12).frame(width: 400)
        .onAppear {
            text = canvas.file.background.kind == .url ? canvas.file.background.url ?? "" : ""
            DispatchQueue.main.async {
                typing = true
                // Selected, so typing or ⌘V replaces the old address.
                DispatchQueue.main.async { NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil) }
            }
        }
    }

    private func play() {
        if canvas.setBackgroundAddress(text) { done() } else { refused = true }
    }
}

/// Shown while the panels are unlocked.
private struct CanvasUnlockedBar: View {
    @ObservedObject var canvas: CanvasController

    var body: some View {
        HStack(spacing: 10) {
            Text("Drag the panels where you want them").fontWeight(.semibold)
            Button("Reset Positions") { canvas.resetPanels() }.disabled(canvas.file.panels == nil)
            Button { canvas.panelsLocked = true } label: { Label("Lock", systemImage: "lock.fill") }
        }
        .controlSize(.small)
        .padding(.horizontal, 12).frame(height: 36)
        .canvasBar(border: .appAccent.opacity(0.8))
        .fixedSize()
    }
}

/// Bottom centre: add panes, ask the assistant, inbox, and plan usage under them.
private struct CanvasDock: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var panel: RightPanelModel
    @EnvironmentObject var assistant: AssistantController
    @ObservedObject var canvas: CanvasController
    let compact: Bool
    let area: CGSize
    @ViewState private var picking = false

    var body: some View {
        add.fixedSize().canvasPanel(.add, canvas, in: area)
        ask.fixedSize().canvasPanel(.ask, canvas, in: area)
        inbox.fixedSize().canvasPanel(.inbox, canvas, in: area)
        if !tools.isEmpty { CanvasUsage(tools: tools).canvasBar().fixedSize().canvasPanel(.usage, canvas, in: area) }
    }

    private var tools: [Tool] {
        let here = Set(canvas.windows.compactMap { canvas.locate($0.id)?.pane.tool })
        return Tool.allCases.filter { $0.hasUsageMeter && here.contains($0) }
    }

    private var add: some View {
        HStack(spacing: 4) {
            Button { picking.toggle() } label: {
                Label("Add panel", systemImage: "plus").fontWeight(.medium).fixedSize().padding(.horizontal, 8).frame(height: 28)
                    .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.07)))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.1)))
            }
            .buttonStyle(.plain).handCursor()
            .help("Put a pane you already have on the canvas")
            .popover(isPresented: $picking, arrowEdge: .top) { CanvasPanePicker(canvas: canvas) { picking = false } }
            ForEach(Tool.allCases) { t in
                Menu {
                    ForEach(store.state.projects) { p in Button(p.name) { canvas.newPane(t, projectID: p.id) } }
                } label: { Image(nsImage: ToolLogo.image(t, size: 22)) } primaryAction: { canvas.newPane(t) }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().hoverHighlight(inset: 0)
                .help("New \(t.label) in \(canvas.currentProjectID.flatMap { store.project($0)?.name } ?? "a project") · hold to choose the project")
            }
            Divider().frame(height: 18)
            Button { canvas.addBrowser() } label: { Image(systemName: "globe").frame(width: 26, height: 26).contentShape(Rectangle()) }
                .buttonStyle(.plain).hoverHighlight(inset: 0).help("New web page")
            Button { canvas.addNote() } label: { Image(systemName: "note.text").frame(width: 26, height: 26).contentShape(Rectangle()) }
                .buttonStyle(.plain).hoverHighlight(inset: 0).help("New note")
        }
        .padding(.horizontal, 8).frame(height: 42)
        .canvasBar()
    }

    private var ask: some View {
        HStack(spacing: 6) {
            Button { canvas.chatShown.toggle() } label: { Image(systemName: canvas.chatShown ? "text.bubble.fill" : "text.bubble") }
                .buttonStyle(ChromeButtonStyle()).help(canvas.chatShown ? "Hide the chat boxes" : "Show a chat box in every agent window")
                .frame(width: 34, height: 42)
                .canvasBar()
            CanvasAsk(orb: assistant.orb, compact: compact)
        }
    }

    private var inbox: some View {
        let waiting = store.needsInputCount > 0
        return CanvasInbox(canvas: canvas) { _ in CanvasInboxLabel() }
            .padding(.horizontal, 6).frame(height: 42)
            .canvasBar(border: waiting ? amber.opacity(0.7) : .primary.opacity(0.1))
    }
}

private struct CanvasPanePicker: View {
    @EnvironmentObject var store: Store
    let canvas: CanvasController
    let done: () -> Void
    @ViewState private var query = ""

    var body: some View {
        let here = Set(canvas.windows.map(\.id)), q = query.folded
        let rows = store.state.workspaces.flatMap { w in w.spaces.flatMap(\.panes).filter { !here.contains($0.id) }.map { (w, $0) } }
            .map { (pane: $0.1, title: store.paneTitle($0.1), place: "\(store.project($0.1.projectID)?.name ?? "?") · \($0.0.name)") }
            .filter { q.isEmpty || ($0.title + " " + $0.place).folded.contains(q) }
        let running = canvas.runningElsewhere
        VStack(alignment: .leading, spacing: 6) {
            TextField("Search panes", text: $query).textFieldStyle(.roundedBorder)
            if !running.isEmpty { Button("Add all \(running.count) running") { canvas.add(running); done() } }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if rows.isEmpty { Text("No other panes").foregroundStyle(.secondary).padding(8) }
                    ForEach(rows, id: \.pane.id) { r in
                        Button { canvas.add([r.pane.id]); done() } label: { CanvasPaneRow(title: r.title, detail: r.place, tool: r.pane.tool) }
                            .buttonStyle(.plain).hoverHighlight(inset: 0)
                    }
                }
            }
            .frame(height: 280)
        }
        .padding(10).frame(width: 320)
    }
}

/// With the docks hidden, Ask N still appears while you're talking or dictating.
private struct CanvasFloatingAsk: View {
    @ObservedObject var orb: AssistantOrbModel
    @ObservedObject var dictation = NVoiceController.shared.dictation

    var body: some View {
        if orb.phase != .idle || dictation.phase != .idle {
            VStack { Spacer(); CanvasAsk(orb: orb, compact: false).padding(.bottom, 14) }
        }
    }
}

/// Boards to switch between, and what you can do with this one.
private struct CanvasBoardItems: View {
    @ObservedObject var canvas: CanvasController

    var body: some View {
        ForEach(canvas.file.boards) { b in
            Toggle(b.name, isOn: Binding(get: { b.id == canvas.board.id }, set: { _ in canvas.switchBoard(b.id) }))
        }
        Divider()
        Button("New Board") { canvas.newBoard() }
        Button("Rename This Board…") { canvas.renamingBoard = canvas.board.id }
        Button("Delete This Board") { canvas.deleteBoard(canvas.board.id) }.disabled(canvas.file.boards.count < 2 || canvas.board.all == true)
    }
}

/// What to do with the windows you picked.
private struct CanvasSelection: View {
    @ObservedObject var canvas: CanvasController

    var body: some View {
        HStack(spacing: 10) {
            Text("\(canvas.selection.count) selected").fontWeight(.semibold)
            Button("Tidy") { canvas.tidy() }.disabled(canvas.selection.count < 2)
            if canvas.selection.contains(where: canvas.canRemove) { Button("Take Off") { canvas.removeCurrent() } }
            Button("Done") { canvas.select([]) }
        }
        .controlSize(.small)
        .padding(.horizontal, 12).frame(height: 36)
        .canvasBar()
        .fixedSize()
    }
}

/// A small drawing of the windows in a part of the board.
private struct CanvasThumbnail: View {
    @EnvironmentObject var store: Store
    let windows: [CanvasWindow]
    let shows: CGRect
    var focused: UUID?

    var body: some View {
        let waiting = store.needsInputIDs, shows = shows
        Canvas { c, size in
            let k = min(size.width / max(shows.width, 1), size.height / max(shows.height, 1))
            let dx = (size.width - shows.width * k) / 2, dy = (size.height - shows.height * k) / 2
            for w in windows where w.frame.intersects(shows) {
                let r = CGRect(x: (w.frame.minX - shows.minX) * k + dx, y: (w.frame.minY - shows.minY) * k + dy, width: w.frame.width * k, height: w.frame.height * k)
                let color = waiting.contains(w.id) ? amber : w.id == focused ? Color.appAccent : Color(nsColor: CanvasStyle.blue).opacity(0.55)
                c.fill(Path(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 1.5), with: .color(color))
            }
        }
    }
}

/// Left: places on the board you saved.
private struct CanvasAreas: View {
    @EnvironmentObject var store: Store
    @ObservedObject var canvas: CanvasController
    @ViewState private var renaming: CanvasArea?
    @ViewState private var current: UUID?

    var body: some View {
        VStack(spacing: 8) {
            Text("Areas").font(.system(size: 9.5)).foregroundStyle(.secondary)
            ForEach(canvas.board.areas) { a in
                let shows = a.camera.visible(canvas.view.viewport)
                let waiting = canvas.windows.contains { store.needsInputIDs.contains($0.id) && $0.frame.intersects(shows) }
                Button { current = a.id; canvas.go(a.camera) } label: {
                    CanvasThumbnail(windows: canvas.windows, shows: shows)
                        .padding(3).frame(width: 34, height: 28)
                        .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.07)))
                        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(current == a.id ? Color(nsColor: CanvasStyle.coral) : .clear, lineWidth: 1.5))
                        .overlay(alignment: .bottomTrailing) { if waiting { Circle().fill(amber).frame(width: 9, height: 9).offset(x: 3, y: 3) } }
                }
                .buttonStyle(.plain).handCursor()
                .help(a.name)
                .accessibilityLabel(a.name)
                .contextMenu {
                    Button("Rename…") { renaming = a }
                    Button("Use the Current View") { canvas.updateArea(a.id) { $0.camera = canvas.view.camera } }
                    Button("Delete") { canvas.deleteArea(a.id) }
                }
            }
            Button { canvas.saveArea(); current = canvas.board.areas.last?.id } label: { Image(systemName: "plus") }
                .buttonStyle(ChromeButtonStyle()).help("Save this view, to come back to it")
            Divider().frame(width: 22)
            Button { canvas.tidy() } label: { Image(systemName: "square.grid.2x2") }
                .buttonStyle(ChromeButtonStyle()).help("Tidy windows")
            Button { canvas.closeAllPanes() } label: { Image(systemName: "xmark.square") }
                .buttonStyle(ChromeButtonStyle()).help("Close all panes").accessibilityLabel("Close all panes")
                .disabled(canvas.paneIDs.isEmpty)
            Button { canvas.panelsLocked.toggle() } label: { Image(systemName: canvas.panelsLocked ? "lock.fill" : "lock.open.fill") }
                .buttonStyle(ChromeButtonStyle()).help(canvas.panelsLocked ? "Unlock the panels to move them" : "Lock the panels where they are")
            Button { canvas.barPinned.toggle() } label: { Image(systemName: canvas.barPinned ? "pin.fill" : "pin") }
                .buttonStyle(ChromeButtonStyle()).help(canvas.barPinned ? "Hide the top bar until you point at the edge (⌘B)" : "Keep the top bar visible (⌘B)")
        }
        .padding(.vertical, 8).frame(width: 46)
        .canvasBar()
        .sheet(item: $renaming) { a in RenameSheet(title: "Rename Area", initial: a.name) { n in canvas.updateArea(a.id) { $0.name = n } } }
    }
}

/// Bottom right: minimap (grows while you point at it) and zoom.
private struct CanvasZoom: View {
    @ObservedObject var canvas: CanvasController
    @ObservedObject var view: CanvasCameraState
    @ViewState private var large = false

    var body: some View {
        HStack(alignment: .bottom, spacing: 6) {
            map
            HStack(spacing: 0) {
                Button { canvas.zoom(by: 0.9) } label: { Image(systemName: "minus") }.buttonStyle(ChromeButtonStyle()).help("Zoom out (⌘−)")
                Button { canvas.zoom(to: 1) } label: { Text("\(Int((view.camera.scale * 100).rounded()))%").font(.caption.monospacedDigit()).frame(width: 38) }
                    .buttonStyle(.plain).help("Full size")
                Button { canvas.zoom(by: 1.1) } label: { Image(systemName: "plus") }.buttonStyle(ChromeButtonStyle()).help("Zoom in (⌘+)")
                Button { canvas.fitAll() } label: { Image(systemName: "viewfinder") }.buttonStyle(ChromeButtonStyle()).help("Fit all windows (⌘0)")
            }
            .padding(.horizontal, 3).frame(height: 32)
            .canvasBar()
        }
    }

    private var map: some View {
        let size = large ? CGSize(width: 200, height: 124) : CGSize(width: 48, height: 32)
        let seen = view.camera.visible(view.viewport)
        let all = (CanvasLayout.bounds(canvas.windows) ?? seen).union(seen)
        let k = min((size.width - 6) / max(all.width, 1), (size.height - 6) / max(all.height, 1))
        let dx = (size.width - all.width * k) / 2, dy = (size.height - all.height * k) / 2
        return CanvasThumbnail(windows: canvas.windows, shows: all, focused: canvas.focusedID)
            .padding(3)
            .overlay(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 2).strokeBorder(Color.primary.opacity(0.6))
                    .frame(width: seen.width * k, height: seen.height * k)
                    .offset(x: (seen.minX - all.minX) * k + dx, y: (seen.minY - all.minY) * k + dy)
            }
            .frame(width: size.width, height: size.height)
            .canvasBar(8)
            .contentShape(Rectangle())
            .onHover { inside in withAnimation(.easeOut(duration: 0.15)) { large = inside } }
            .onTapGesture { p in
                let target = CGRect(x: (p.x - dx) / k + all.minX, y: (p.y - dy) / k + all.minY, width: 0, height: 0)
                canvas.go(.centred(target, scale: view.camera.scale, in: view.viewport, insets: canvas.insets))
            }
            .help("Click to go there")
    }
}

private struct CanvasEmpty: View {
    @EnvironmentObject var store: Store
    let canvas: CanvasController

    var body: some View {
        let running = canvas.runningElsewhere.count
        VStack(spacing: 12) {
            Text("Your canvas is empty").font(.title2.bold())
            Text("Add panes, web pages and notes from the dock below. Scroll or drag to move around, pinch or ⌘ + scroll to zoom,\n⇧ + drag to pick several windows.").multilineTextAlignment(.center).foregroundStyle(.secondary)
            if running > 0 { Button("Add all \(running) running panes") { canvas.add(canvas.runningElsewhere) } }
        }
        .padding(24)
        .canvasBar(16)
    }
}

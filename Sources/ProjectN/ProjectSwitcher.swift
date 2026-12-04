import AppKit
import SwiftUI

/// ⌘K: the list of projects, the ones you were in or that had activity most recently first. Pick one with ↑↓ (or ⌘K
/// again), a click, or by typing part of its name (⇥ completes it) and ⏎.
enum ProjectSwitcher {
    struct Item: Identifiable, Equatable {
        var id: UUID
        var name: String
        /// Its workspace's name, when it's called something else.
        var workspaceName: String
        /// Where it opens; nil = it has no workspace yet.
        var workspaceID: UUID?
        var last: Date?
        /// A canvas board rather than a project (only offered on the canvas).
        var board = false
    }

    /// `activity`: when something last happened in each project. `left`: when you last left each workspace.
    static func items(projects: [Project], workspaces: [Workspace], current: UUID?, activity: [UUID: Date], left: [UUID: Date]) -> [Item] {
        func used(_ w: Workspace) -> Date { max(w.lastOpened ?? .distantPast, left[w.id] ?? .distantPast) }
        return projects.filter { $0.id != current }.map { p -> Item in
            let home = workspaces.filter { !$0.agentHost && $0.projectIDs.contains(p.id) }.max { used($0) < used($1) }
            let last = max(activity[p.id] ?? .distantPast, home.map(used) ?? .distantPast)
            return Item(id: p.id, name: p.name, workspaceName: home.flatMap { $0.name == p.name ? nil : $0.name } ?? "",
                        workspaceID: home?.id, last: last == .distantPast ? nil : last)
        }
        .sorted { ($0.last ?? .distantPast, $1.name) > ($1.last ?? .distantPast, $0.name) }
    }

    /// The exact name, then names that start with it, names that contain it, workspace names, and last its letters in
    /// order starting a word ("cf" or "clfi" → Client Finder).
    static func filter(_ items: [Item], _ query: String) -> [Item] {
        let q = query.folded.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return items }
        let groups: [(Item) -> Bool] = [{ $0.name.folded == q }, { $0.name.folded.hasPrefix(q) }, { $0.name.folded.contains(q) },
                                        { $0.workspaceName.folded.contains(q) }, { !matched($0.name, q).isEmpty }]
        var out: [Item] = []
        for matches in groups { out += items.filter { i in matches(i) && !out.contains { $0.id == i.id } } }
        return out
    }

    /// What's left to type of `name` when it starts with the query (greyed after the cursor; ⇥ takes it).
    static func completion(_ query: String, _ name: String) -> String? {
        guard !query.isEmpty, name.count > query.count, String(name.prefix(query.count)).folded == query.folded else { return nil }
        return String(name.dropFirst(query.count))
    }

    /// Which characters of `name` the query matched, to light them up: a run of them, else letters in order from the
    /// start of a word. Empty = no match.
    static func matched(_ name: String, _ query: String) -> [Int] {
        let letters = name.map { String($0).folded }
        let q = query.folded.trimmingCharacters(in: .whitespaces).map(String.init)
        guard let first = q.first, q.count <= letters.count else { return [] }
        for start in 0...(letters.count - q.count) where Array(letters[start..<start + q.count]) == q {
            return Array(start..<start + q.count)
        }
        let wanted = q.filter { $0 != " " }
        for start in letters.indices where letters[start] == first && (start == 0 || !(letters[start - 1].first?.isLetter ?? false)) {
            var found: [Int] = []
            for i in start..<letters.count where found.count < wanted.count && letters[i] == wanted[found.count] { found.append(i) }
            if found.count == wanted.count { return found }
        }
        return []
    }

    /// When an agent or a terminal last did something in each project.
    @MainActor static func activity(store: Store, agents: AgentHarness, now: Date = Date()) -> [UUID: Date] {
        var out: [UUID: Date] = [:]
        func note(_ project: UUID, _ date: Date) { out[project] = max(out[project] ?? .distantPast, date) }
        for t in agents.tasks { note(t.projectID, t.status.isActive ? now : t.finishedAt ?? t.createdAt) }
        for p in store.state.workspaces.flatMap(\.spaces).flatMap(\.panes) {
            if let rt = store.runtimes[p.id], rt.isRunning { note(p.projectID, rt.activity == .working ? now : rt.lastOutputAt) }
        }
        return out
    }
}

struct ProjectSwitcherView: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var agents: AgentHarness
    @EnvironmentObject var nav: NavigationModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var all: [ProjectSwitcher.Item] = []
    @ViewState private var query = ""
    @ViewState private var selected = 0
    @ViewState private var shown = false
    @Namespace private var highlight

    private static let rowHeight: CGFloat = 40

    var body: some View {
        let items = ProjectSwitcher.filter(all, query)
        let current = items.indices.contains(selected) ? items[selected] : nil
        let ghost = current.flatMap { ProjectSwitcher.completion(query, $0.name) }
        ZStack(alignment: .top) {
            Color.black.opacity(shown ? 0.35 : 0).contentShape(Rectangle()).onTapGesture { nav.closeSwitcher() }
            VStack(spacing: 0) {
                searchField(ghost: ghost, name: current?.name ?? "")
                Divider()
                if items.isEmpty {
                    Text(all.isEmpty ? "No other projects" : "Nothing matches").foregroundStyle(.secondary).padding(22)
                } else {
                    list(items)
                }
                Divider()
                HStack(spacing: 14) {
                    hint("↑↓", "move")
                    hint("⇥", "complete")
                    hint("⏎", "open")
                    hint("esc", "close")
                    Spacer()
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
            }
            .frame(width: 540)
            .background {
                let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
                shape.fill(.ultraThinMaterial).overlay(shape.fill(Color.appElevated.opacity(0.82)))
            }
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(LinearGradient(colors: [Color.appAccent.opacity(0.7), Color.primary.opacity(0.1)],
                                             startPoint: .top, endPoint: .bottom)))
            .shadow(color: Color.appAccent.opacity(shown ? 0.22 : 0), radius: 30)
            .shadow(color: .black.opacity(0.35), radius: 28, y: 14)
            .scaleEffect(shown || reduceMotion ? 1 : 0.94, anchor: .top)
            .offset(y: shown || reduceMotion ? 0 : -14)
            .opacity(shown ? 1 : 0)
            .padding(.top, 110)
        }
        .onAppear {
            // Ordered once: rows don't move under your finger while agents work. From the Agents or Office view the
            // project you left is a destination too.
            let here = nav.mode == .workspaces && !nav.settingsOpen && store.selectedWorkspace != nil ? store.focusedProjectID : nil
            let canvas = CanvasController.shared
            all = ProjectSwitcher.items(projects: store.state.projects, workspaces: store.state.workspaces,
                                        current: nav.onCanvas ? canvas.board.projectID : here,
                                        activity: ProjectSwitcher.activity(store: store, agents: agents), left: store.leftWorkspaceAt)
            // On the canvas: its other boards too (all panes, and the ones you made).
            if nav.onCanvas {
                all += canvas.file.boards.filter { $0.projectID == nil && $0.id != canvas.board.id }
                    .map { ProjectSwitcher.Item(id: $0.id, name: $0.name, workspaceName: "Canvas board", board: true) }
            }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.76)) { shown = true }
        }
        .onChange(of: nav.switcherStep) { _, _ in move(1) }
    }

    private func searchField(ghost: String?, name: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").font(.title3).foregroundStyle(Color.appAccent)
            SwitcherField(text: Binding(get: { query }, set: { type($0) }), placeholder: nav.onCanvas ? "Go to a project's canvas…" : "Go to project…",
                          completion: ghost == nil ? nil : name,
                          onMove: { move($0) }, onSubmit: { open(selected) }, onCancel: { nav.closeSwitcher() })
                .frame(height: 24)
                .overlay(alignment: .leading) {
                    if let ghost {
                        Text(ghost).font(Font(SwitcherField.font)).foregroundStyle(.secondary.opacity(0.7)).lineLimit(1)
                            .padding(.leading, SwitcherField.width(of: query) + 2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .clipped()
                            .allowsHitTesting(false)
                    }
                }
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
    }

    private func list(_ items: [ProjectSwitcher.Item]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                        Button { open(i) } label: { SwitcherRow(item: item, query: query, on: i == selected, highlight: highlight) }
                            .buttonStyle(.plain)
                            .frame(height: Self.rowHeight)
                            // Rows drop in one after another as the list opens.
                            .opacity(shown ? 1 : 0)
                            .offset(y: shown || reduceMotion ? 0 : -8)
                            .animation(.spring(response: 0.32, dampingFraction: 0.8).delay(reduceMotion ? 0 : Double(min(i, 9)) * 0.022), value: shown)
                    }
                }
                .padding(6)
            }
            .frame(height: min(CGFloat(items.count) * (Self.rowHeight + 2) + 10, 430))
            .animation(.snappy(duration: 0.18), value: items.map(\.id))
            .onChange(of: selected) { _, i in if items.indices.contains(i) { proxy.scrollTo(items[i].id) } }
            .onChange(of: query) { _, _ in if let first = items.first { proxy.scrollTo(first.id) } }
        }
    }

    private func hint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 5) {
            Text(key).font(.caption2.weight(.semibold))
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.09)))
            Text(label).font(.caption2)
        }
        .foregroundStyle(.secondary)
    }

    /// Selection goes back to the best match in the same step, so a quick ⏎ never opens the previous row.
    private func type(_ text: String) {
        guard text != query else { return }
        query = text
        selected = 0
    }

    private func move(_ step: Int) {
        let count = ProjectSwitcher.filter(all, query).count
        guard count > 0 else { return }
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.16)) { selected = (selected + step + count) % count }
    }

    /// Filtered again here, from what's typed now: ⏎ right after a keystroke can arrive before the list redraws.
    private func open(_ index: Int) {
        let items = ProjectSwitcher.filter(all, query)
        guard items.indices.contains(index) else { return }
        let item = items[index]
        nav.closeSwitcher(cancelled: false)
        // On the canvas: to that project's canvas, or the board.
        if nav.onCanvas {
            if item.board { CanvasController.shared.switchBoard(item.id) } else { CanvasController.shared.showProject(item.id) }
            return
        }
        NSApp.keyWindow?.makeFirstResponder(nil)
        nav.switchMode(.workspaces)
        if let wid = item.workspaceID, let w = store.workspace(wid) {
            // A workspace with several projects opens on this one's pane.
            if w.projectIDs.count > 1, let pane = w.spaces.flatMap(\.panes).last(where: { $0.projectID == item.id }) {
                store.reveal(pane: pane.id, in: wid)
            } else {
                store.selectWorkspace(wid)
            }
        } else if let p = store.project(item.id) {
            store.openProject(p)
        }
        // The pane you land on takes the keyboard, also when it was already the focused one.
        if let s = store.selectedSpace, let pane = s.focusedPaneID ?? s.panes.first?.id { store.runtimes[pane]?.focus() }
    }
}

private struct SwitcherRow: View {
    @EnvironmentObject var store: Store
    let item: ProjectSwitcher.Item
    let query: String
    let on: Bool
    let highlight: Namespace.ID
    @ViewState private var hover = false

    var body: some View {
        let panes = store.state.workspaces.flatMap(\.spaces).flatMap(\.panes).filter { $0.projectID == item.id }.compactMap { store.runtimes[$0.id] }
        let waiting = panes.contains { $0.isRunning && $0.needsInput }
        let working = panes.contains { $0.isRunning && $0.activity == .working }
        HStack(spacing: 10) {
            Image(systemName: item.board ? "macwindow.on.rectangle" : on ? "folder.fill" : "folder")
                .foregroundStyle(on ? Color.appAccent : Color.secondary)
                .frame(width: 18)
            Text(name).lineLimit(1)
            Text(item.workspaceName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 8)
            if waiting {
                status("Waiting for you", .orange)
            } else if working {
                status("Working", .green)
            } else if let d = item.last {
                Text(d.formatted(.relative(presentation: .named))).font(.caption).foregroundStyle(.secondary)
            }
            if on { Image(systemName: "return").font(.caption.weight(.semibold)).foregroundStyle(Color.appAccent) }
        }
        .padding(.horizontal, 12).frame(maxHeight: .infinity)
        .background {
            if on {
                // One highlight that glides from row to row.
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.appAccent.opacity(0.22))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.appAccent.opacity(0.45)))
                    .matchedGeometryEffect(id: "selection", in: highlight)
            } else if hover {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.07))
            }
        }
        .contentShape(Rectangle())
        .onHover { hover = $0 }
    }

    /// The name with what you typed lit up.
    private var name: AttributedString {
        let hits = Set(ProjectSwitcher.matched(item.name, query))
        var out = AttributedString()
        for (i, c) in item.name.enumerated() {
            var piece = AttributedString(String(c))
            piece.font = Font.body.weight(hits.contains(i) ? .bold : .medium)
            if hits.contains(i) { piece.foregroundColor = Color.appAccent }
            out += piece
        }
        return out
    }

    private func status(_ label: String, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(label).font(.caption).foregroundStyle(color)
        }
    }
}

/// The search box, as a real AppKit field: it takes the keyboard from the terminal behind it, and gets
/// ↑↓ ⇥ → ⏎ esc before the text does.
struct SwitcherField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    /// The whole name ⇥ completes to; nil = nothing to complete.
    var completion: String?
    var onMove: (Int) -> Void
    var onSubmit: () -> Void
    var onCancel: () -> Void

    static let font = NSFont.systemFont(ofSize: 17)
    static func width(of text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }

    final class Field: NSTextField {
        private var grabbed = false
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, !grabbed else { return }
            grabbed = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.window?.makeFirstResponder(self)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> Field {
        let f = Field()
        f.isBordered = false
        f.drawsBackground = false
        f.focusRingType = .none
        f.font = Self.font
        f.textColor = .labelColor
        f.placeholderString = placeholder
        f.cell?.usesSingleLineMode = true
        f.cell?.isScrollable = true
        f.delegate = context.coordinator
        f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return f
    }

    func updateNSView(_ f: Field, context: Context) {
        context.coordinator.parent = self
        guard f.stringValue != text else { return }
        f.stringValue = text
        f.currentEditor()?.selectedRange = NSRange(location: (text as NSString).length, length: 0)
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: SwitcherField
        init(_ parent: SwitcherField) { self.parent = parent }

        func controlTextDidChange(_ n: Notification) {
            guard let f = n.object as? NSTextField else { return }
            parent.text = f.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            let end = NSRange(location: (textView.string as NSString).length, length: 0)
            switch command {
            case #selector(NSResponder.moveDown(_:)): parent.onMove(1)
            case #selector(NSResponder.moveUp(_:)): parent.onMove(-1)
            case #selector(NSResponder.insertNewline(_:)): parent.onSubmit()
            case #selector(NSResponder.cancelOperation(_:)): parent.onCancel()
            case #selector(NSResponder.insertBacktab(_:)): parent.onMove(-1)
            case #selector(NSResponder.insertTab(_:)):
                if parent.completion != nil { complete(textView) } else { parent.onMove(1) }
            case #selector(NSResponder.moveRight(_:)):
                guard parent.completion != nil, textView.selectedRange() == end else { return false }
                complete(textView)
            default: return false
            }
            return true
        }

        /// The whole name, so what you typed takes its capitals and accents too.
        private func complete(_ editor: NSTextView) {
            guard let name = parent.completion else { return }
            editor.insertText(name, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
        }
    }
}

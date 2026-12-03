import AppKit
import SwiftUI

/// ⌘K: the list of projects, the ones you were in or that had activity most recently first. Pick one with ↑↓ (or ⌘K
/// again), a click, or by typing part of its name.
enum ProjectSwitcher {
    struct Item: Identifiable, Equatable {
        var id: UUID
        var name: String
        /// Its workspace's name, when it's called something else.
        var workspaceName: String
        /// Where it opens; nil = it has no workspace yet.
        var workspaceID: UUID?
        var last: Date?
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

    /// Names that start with it, then names that contain it, then workspace names.
    static func filter(_ items: [Item], _ query: String) -> [Item] {
        let q = query.folded.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return items }
        let groups: [(Item) -> Bool] = [{ $0.name.folded.hasPrefix(q) }, { $0.name.folded.contains(q) }, { $0.workspaceName.folded.contains(q) }]
        var out: [Item] = []
        for matches in groups { out += items.filter { i in matches(i) && !out.contains { $0.id == i.id } } }
        return out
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
    @ViewState private var all: [ProjectSwitcher.Item] = []
    @ViewState private var query = ""
    @ViewState private var selected = 0
    @FocusState private var focused: Bool

    var body: some View {
        let items = ProjectSwitcher.filter(all, query)
        ZStack(alignment: .top) {
            Color.black.opacity(0.25).contentShape(Rectangle()).onTapGesture { nav.closeSwitcher() }
            VStack(spacing: 0) {
                TextField("Go to project…", text: $query)
                    .textFieldStyle(.plain).font(.title3).padding(14)
                    .focused($focused)
                    .onSubmit { open(items) }
                    .onKeyPress(.downArrow) { move(1, items.count); return .handled }
                    .onKeyPress(.upArrow) { move(-1, items.count); return .handled }
                    .onKeyPress(.escape) { nav.closeSwitcher(); return .handled }
                Divider()
                if items.isEmpty {
                    Text("Nothing matches").foregroundStyle(.secondary).padding(20)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(spacing: 2) {
                                ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                                    Button { selected = i; open(items) } label: { row(item, on: i == selected) }
                                        .buttonStyle(.plain)
                                }
                            }
                            .padding(6)
                        }
                        .frame(height: min(CGFloat(items.count) * 38 + 12, 392))
                        .onChange(of: selected) { _, i in if items.indices.contains(i) { proxy.scrollTo(items[i].id) } }
                    }
                }
            }
            .frame(width: 520)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.appElevated))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.primary.opacity(0.12)))
            .shadow(radius: 24, y: 8)
            .padding(.top, 110)
        }
        .onAppear {
            // Ordered once: rows don't move under your finger while agents work. From the Agents or Office view the
            // project you left is a destination too.
            let here = nav.mode == .workspaces && !nav.settingsOpen && store.selectedWorkspace != nil ? store.focusedProjectID : nil
            all = ProjectSwitcher.items(projects: store.state.projects, workspaces: store.state.workspaces, current: here,
                                        activity: ProjectSwitcher.activity(store: store, agents: agents), left: store.leftWorkspaceAt)
            focused = true
        }
        .onChange(of: query) { _, _ in selected = 0 }
        .onChange(of: nav.switcherStep) { _, _ in move(1, items.count) }
    }

    private func row(_ item: ProjectSwitcher.Item, on: Bool) -> some View {
        let panes = store.state.workspaces.flatMap(\.spaces).flatMap(\.panes).filter { $0.projectID == item.id }.compactMap { store.runtimes[$0.id] }
        let waiting = panes.contains { $0.isRunning && $0.needsInput }
        let working = panes.contains { $0.isRunning && $0.activity == .working }
        return HStack(spacing: 10) {
            Image(systemName: "folder")
            Text(item.name).fontWeight(.medium).lineLimit(1)
            Text(item.workspaceName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 8)
            if waiting {
                Text("Waiting for you").font(.caption).foregroundStyle(.orange)
            } else if working {
                Text("Working").font(.caption).foregroundStyle(.green)
            } else if let d = item.last {
                Text(d.formatted(.relative(presentation: .named))).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10).frame(height: 36)
        .background(RoundedRectangle(cornerRadius: 8).fill(on ? Color.appAccent.opacity(0.3) : .clear))
        .contentShape(Rectangle())
    }

    private func move(_ step: Int, _ count: Int) {
        guard count > 0 else { return }
        selected = (selected + step + count) % count
    }

    private func open(_ items: [ProjectSwitcher.Item]) {
        guard items.indices.contains(selected) else { return }
        let item = items[selected]
        nav.closeSwitcher(cancelled: false)
        NSApp.keyWindow?.makeFirstResponder(nil)   // the pane that appears takes the keyboard
        nav.switchMode(.workspaces)
        guard let wid = item.workspaceID, let w = store.workspace(wid) else {
            if let p = store.project(item.id) { store.openProject(p) }
            return
        }
        // A workspace with several projects opens on this one's pane.
        if w.projectIDs.count > 1, let pane = w.spaces.flatMap(\.panes).last(where: { $0.projectID == item.id }) {
            store.reveal(pane: pane.id, in: wid)
        } else {
            store.selectWorkspace(wid)
        }
    }
}

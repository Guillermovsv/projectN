import AppKit
import SwiftUI

/// ⌘K: jump to another workspace or project. Opens with the one you were in before already picked (⌘K ⏎ goes back
/// and forth); ⌘K again or ↓ moves on, typing filters by workspace or project name.
enum WorkspaceSwitcher {
    enum Target: Hashable { case workspace(UUID), project(UUID) }

    struct Item: Identifiable, Equatable {
        var target: Target
        var name: String
        var detail: String
        var id: Target { target }
    }

    /// Workspaces, most recently visited first (`visited`, then when they were last used), without the one on screen;
    /// then projects that aren't in any workspace.
    static func items(workspaces: [Workspace], projects: [Project], current: UUID?, visited: [UUID], query: String) -> [Item] {
        let names = Dictionary(projects.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        let rank = Dictionary(visited.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        let ordered = workspaces.filter { $0.id != current }.sorted {
            let a = rank[$0.id] ?? .max, b = rank[$1.id] ?? .max
            return a != b ? a < b : ($0.lastOpened ?? .distantPast) > ($1.lastOpened ?? .distantPast)
        }
        let used = Set(workspaces.flatMap(\.projectIDs))
        let all = ordered.map { w in
            Item(target: .workspace(w.id), name: w.name, detail: w.agentHost ? "" : w.projectIDs.compactMap { names[$0] }.filter { $0 != w.name }.joined(separator: ", "))
        } + projects.filter { !used.contains($0.id) }.map { Item(target: .project($0.id), name: $0.name, detail: "Project") }

        let q = query.folded.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return all }
        // Name starts with it, then name contains it, then one of its projects does.
        func score(_ i: Item) -> Int? {
            let n = i.name.folded
            if n.hasPrefix(q) { return 0 }
            if n.contains(q) { return 1 }
            if case .workspace = i.target, i.detail.folded.contains(q) { return 2 }
            return nil
        }
        return all.enumerated().compactMap { n, i in score(i).map { (score: $0, n: n, item: i) } }
            .sorted { ($0.score, $0.n) < ($1.score, $1.n) }.map(\.item)
    }
}

struct WorkspaceSwitcherView: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var nav: NavigationModel
    @ViewState private var query = ""
    @ViewState private var selected = 0
    @FocusState private var focused: Bool

    private var items: [WorkspaceSwitcher.Item] {
        // From the Agents or Office view, the workspace you left is a destination too.
        WorkspaceSwitcher.items(workspaces: store.state.workspaces, projects: store.state.projects,
                                current: nav.mode == .workspaces && !nav.settingsOpen ? store.state.ui.selectedWorkspaceID : nil,
                                visited: store.visitedWorkspaces, query: query)
    }

    var body: some View {
        let items = items
        ZStack(alignment: .top) {
            Color.black.opacity(0.25).contentShape(Rectangle()).onTapGesture { nav.closeSwitcher() }
            VStack(spacing: 0) {
                TextField("Go to workspace or project…", text: $query)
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
                                        .id(i)
                                }
                            }
                            .padding(6)
                        }
                        .frame(height: min(CGFloat(items.count) * 38 + 12, 340))
                        .onChange(of: selected) { _, i in proxy.scrollTo(i) }
                    }
                }
            }
            .frame(width: 480)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.appElevated))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.primary.opacity(0.12)))
            .shadow(radius: 24, y: 8)
            .padding(.top, 110)
        }
        .onAppear { focused = true }
        .onChange(of: query) { _, _ in selected = 0 }
        .onChange(of: nav.switcherStep) { _, _ in move(1, items.count) }
    }

    private func row(_ item: WorkspaceSwitcher.Item, on: Bool) -> some View {
        HStack(spacing: 10) {
            if case .project = item.target { Image(systemName: "folder") } else { Image(systemName: "rectangle.3.group") }
            Text(item.name).fontWeight(.medium).lineLimit(1)
            Text(item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 0)
            if case .workspace(let id) = item.target, let w = store.workspace(id), w.spaces.contains(where: { store.spaceNeedsInput($0) }) {
                Circle().fill(.orange).frame(width: 7, height: 7).help("Waiting for you")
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

    private func open(_ items: [WorkspaceSwitcher.Item]) {
        guard items.indices.contains(selected) else { return }
        let target = items[selected].target
        nav.closeSwitcher(cancelled: false)
        NSApp.keyWindow?.makeFirstResponder(nil)   // the pane that appears takes the keyboard
        nav.switchMode(.workspaces)
        switch target {
        case .workspace(let id): store.selectWorkspace(id)
        case .project(let id): if let p = store.project(id) { store.openProject(p) }
        }
    }
}

import Foundation
import Testing
@testable import ProjectN

struct ProjectSwitcherTests {
    @Test func mostRecentProjectsFirst() {
        func at(_ s: Double) -> Date { Date(timeIntervalSince1970: s) }
        let web = Project(name: "Florina", path: "/p/a"), api = Project(name: "Client Finder", path: "/p/b"),
            loose = Project(name: "Suelto", path: "/p/c"), here = Project(name: "projectN", path: "/p/d")
        var a = Workspace(name: "Florina", projectIDs: [web.id]), b = Workspace(name: "CRM Café", projectIDs: [api.id])
        var old = Workspace(name: "Florina", projectIDs: [web.id]), host = Workspace(name: "Agents", projectIDs: [web.id, loose.id])
        a.lastOpened = at(10); b.lastOpened = at(50); old.lastOpened = at(5); host.agentHost = true; host.lastOpened = at(999)
        func items(activity: [UUID: Date] = [:], left: [UUID: Date] = [:]) -> [ProjectSwitcher.Item] {
            ProjectSwitcher.items(projects: [web, api, loose, here], workspaces: [old, a, b, host], current: here.id, activity: activity, left: left)
        }
        #expect(items().map(\.name) == ["Client Finder", "Florina", "Suelto"])
        // Being there or an agent working there both count.
        #expect(items(left: [a.id: at(60)]).map(\.name) == ["Florina", "Client Finder", "Suelto"])
        #expect(items(activity: [loose.id: at(70)], left: [a.id: at(60)]).map(\.name) == ["Suelto", "Florina", "Client Finder"])
        // Opens its latest workspace (never the agents' one), and is found by that workspace's name too.
        #expect(items().first { $0.id == web.id }?.workspaceID == a.id && items().last?.workspaceID == nil)
        #expect(ProjectSwitcher.filter(items(), "cafe").map(\.name) == ["Client Finder"])
        #expect(ProjectSwitcher.filter(items(), "f").map(\.name) == ["Florina", "Client Finder"])
    }
}

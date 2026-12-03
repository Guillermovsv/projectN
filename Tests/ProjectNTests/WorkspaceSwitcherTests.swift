import Foundation
import Testing
@testable import ProjectN

struct WorkspaceSwitcherTests {
    @Test func previousWorkspaceFirstAndSearchByProject() {
        let web = Project(name: "Florina", path: "/p/a"), api = Project(name: "Café API", path: "/p/b"), loose = Project(name: "Suelto", path: "/p/c")
        var a = Workspace(name: "Clientes", projectIDs: [web.id]), b = Workspace(name: "Backend", projectIDs: [api.id])
        let c = Workspace(name: "Otro", projectIDs: [])
        a.lastOpened = Date(timeIntervalSince1970: 10); b.lastOpened = Date(timeIntervalSince1970: 99)
        func names(_ q: String = "", visited: [UUID] = []) -> [String] {
            WorkspaceSwitcher.items(workspaces: [a, b, c], projects: [web, api, loose], current: c.id, visited: visited, query: q).map(\.name)
        }
        #expect(names() == ["Backend", "Clientes", "Suelto"])
        #expect(names(visited: [c.id, a.id]) == ["Clientes", "Backend", "Suelto"])   // where you just were, whatever the sidebar says
        #expect(names("cafe") == ["Backend"])
        #expect(names("sue") == ["Suelto"])
        #expect(names("zzz").isEmpty)
    }
}

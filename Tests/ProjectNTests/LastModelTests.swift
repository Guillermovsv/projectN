import Foundation
import Testing
@testable import ProjectN

extension AutonomyTests {
    @Test func newPanesUseTheModelLastChosen() async throws {
        let env = try await AgentHarnessTests.makeSharedEnv()
        defer { env.store.terminateAll() }
        let store = env.store
        store.settings.codexCommand = "/usr/bin/true"
        store.settings.cursorCommand = "/usr/bin/true"
        let w = store.createWorkspace(name: "M", projectIDs: [env.project.id])
        func add(_ t: Tool) throws -> Pane { try #require(store.addPane(tool: t, in: w.id, space: w.spaces[0].id)) }
        for (tool, model) in [(Tool.claude, "claude-haiku-5-5"), (.codex, "gpt-x"), (.cursor, "cur-x")] {
            let first = try add(tool)
            var o = first.launchOptions
            let permission = o.permission
            o.model = model
            store.setLaunchOptions(o, pane: first.id, in: w.id)
            let next = try add(tool)
            #expect(next.model == model && next.permission == permission, "\(tool)")
        }
        // Changed with /model inside a session: Claude saves it in its settings.
        let file = SessionDiscovery.claudeConfigDir(store.settings).appendingPathComponent("settings.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: file) }
        try #"{"model":"claude-fable-5-2"}"#.write(to: file, atomically: true, encoding: .utf8)
        #expect(try add(.claude).model == "claude-fable-5-2")
    }
}

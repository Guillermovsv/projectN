import Foundation
import Testing
@testable import ProjectN

/// Project notes that find the right fact and can be corrected, coordinators that find the agent they mean, and an
/// Assistant session that isn't told the same thing twice.
@MainActor
struct MemoryAndDelegationTests {
    // MARK: Notes

    @Test func searchPutsTheTellingWordsFirst() {
        let id = UUID()
        AgentStore.addProjectNote(id, "Carpeta de Drive con los logos: https://drive.example/logos", by: "Dev")
        for i in 0..<8 { AgentStore.addProjectNote(id, "Convención \(i) que se usa para los textos de la página, que son para el blog", by: "Dev") }
        // "dónde", "está", "la", "para", "los" say nothing; one note has "drive".
        let found = AgentStore.searchProjectNotes(id, query: "¿dónde está la carpeta de drive para los textos?")
        #expect(found.notes.first?.contains("drive.example") == true)
        // Plurals and singulars find each other; words inside other words count for less.
        AgentStore.addProjectNote(id, "Formato de anuncio: 1080×1350", by: "Dev")
        AgentStore.addProjectNote(id, "Los preanuncios van por correo", by: "Dev")
        #expect(AgentStore.searchProjectNotes(id, query: "anuncios").notes.first?.contains("1080") == true)
        // Only common words: still searched, not taken for "no query".
        #expect(AgentStore.searchProjectNotes(id, query: "para").notes.count == 8)
    }

    @Test func similarNotesAreFoundAndOneCanBeReplaced() throws {
        let id = UUID()
        AgentStore.addProjectNote(id, "El tablero de tareas está en Notion: https://notion.example/viejo", by: "PM")
        AgentStore.addProjectNote(id, "Fuente del sitio: Inter, títulos en 600", by: "Dev")
        let new = "El tablero de tareas está en Notion: https://notion.example/nuevo"
        #expect(AgentStore.similarProjectNotes(id, to: new).count == 1)
        #expect(AgentStore.similarProjectNotes(id, to: "El hosting es Hostinger, plan Business").isEmpty)

        let old = try #require(AgentStore.projectNotes(id, quoting: "tablero de tareas está en notion").first)
        #expect(AgentStore.noteText(old) == "El tablero de tareas está en Notion: https://notion.example/viejo")
        // Quoting the whole line, as project_notes returned it, works too.
        #expect(AgentStore.projectNotes(id, quoting: old) == [old])
        #expect(AgentStore.addProjectNote(id, new, by: "PM"))
        AgentStore.removeProjectNote(id, line: old)
        let left = AgentStore.projectNoteList(id)
        #expect(left.count == 2 && left[0].contains("Inter") && left[1].contains("nuevo"))
        // Too short to be a quote.
        #expect(AgentStore.projectNotes(id, quoting: "Inter").isEmpty)
    }

    // MARK: Delegation

    @Test func coordinatorsFindTheAgentTheyMean() {
        func a(_ name: String, _ role: String) -> AgentProfile { AgentProfile(name: name, role: role, model: "m", instructions: "") }
        let team = [a("Developer", "Developer"), a("Ana", "SEO"), a("QA", "QA"), a("Luis", "Diseño"), a("Eva", "Diseño")]
        #expect(AgentHarness.agent(named: "developer", in: team)?.name == "Developer")
        #expect(AgentHarness.agent(named: "Dev", in: team)?.name == "Developer")
        #expect(AgentHarness.agent(named: "programador", in: team)?.name == "Developer")
        #expect(AgentHarness.agent(named: "tester", in: team)?.name == "QA")
        #expect(AgentHarness.agent(named: "seo", in: team)?.name == "Ana")
        #expect(AgentHarness.agent(named: team[3].id.uuidString, in: team)?.name == "Luis")
        // Two could be meant, or none: it's told so, never guessed.
        #expect(AgentHarness.agent(named: "diseño", in: team) == nil)
        #expect(AgentHarness.agent(named: "legal", in: team) == nil && AgentHarness.agent(named: " ", in: team) == nil)
        // Your own agent called like that wins over the alias.
        #expect(AgentHarness.agent(named: "dev", in: team + [a("Dev", "Backend")])?.role == "Backend")
    }

    @Test func claudeConfigIsReadAgainOnlyWhenItChanges() throws {
        let home = TestHome.url.appendingPathComponent("home-\(UUID())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let file = home.appendingPathComponent(".claude.json")
        func servers() -> [String] { AgentHarness.claudeCodeMCPServers(projectPath: "/none", home: home.path).keys.sorted() }
        #expect(servers().isEmpty)
        try Data(#"{"mcpServers": {"a": {"command": "x"}}}"#.utf8).write(to: file, options: .atomic)
        #expect(servers() == ["a"])
        #expect(servers() == ["a"])
        try Data(#"{"mcpServers": {"b": {"command": "x"}}}"#.utf8).write(to: file, options: .atomic)
        #expect(servers() == ["b"])
    }

    // MARK: Assistant session

    /// A CLI that answers each question with the number of its session's launch and what it was sent.
    @Test func assistantSessionGetsTheStateOnceAndIsReplacedBeforeYouAsk() async throws {
        let dir = TestHome.url.appendingPathComponent("brain-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let script = dir.appendingPathComponent("claude.sh")
        try """
        #!/bin/sh
        echo x >> "\(dir.path)/launches"
        while read -r line; do
          printf '%s\\n' "$line" >> "\(dir.path)/questions"
          printf '{"type":"result","is_error":false,"result":"ok"}\\n'
        done
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        func lines(_ name: String) -> [String] {
            ((try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        let brain = AssistantBrain()
        brain.locate = { script.path }
        defer { brain.shutdown() }
        func ask(_ q: String, _ state: String) async throws {
            #expect(try await brain.ask(q, state: state, model: "m", system: "s", timeout: 20, onText: { _ in }) == "ok")
        }
        try await ask("one", "STATE-A"); try await ask("two", "STATE-A"); try await ask("three", "STATE-B")
        let sent = lines("questions")
        #expect(sent.count == 3 && sent[0].contains("STATE-A") && !sent[1].contains("STATE-A") && sent[1].contains("nothing changed"))
        #expect(sent[2].contains("STATE-B") && lines("launches").count == 1)

        for i in 3..<AssistantBrain.maxTurns { try await ask("q\(i)", "STATE-B") }
        // Its last question: the next session is already starting, without waiting for another one.
        for _ in 0..<100 where lines("launches").count < 2 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(lines("launches").count == 2)
        try await ask("after", "STATE-B")
        #expect(lines("questions").last?.contains("STATE-B") == true && lines("launches").count == 2)   // a new session is told everything
    }
}

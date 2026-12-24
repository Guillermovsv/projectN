import Foundation
import Testing
@testable import ProjectN

/// Your agents are never lost: only deleting one takes it out of agents.json.
@MainActor
struct AgentProfileStoreTests {
    private let store = TestHome.profileStore()
    private var fm: FileManager { .default }

    private func agent(_ name: String) -> AgentProfile {
        AgentProfile(name: name, role: "SEO", model: "claude-opus-5-5", instructions: "mine: \(name)")
    }
    private func harness() -> AgentHarness { AgentHarness(catalog: ModelCatalog(), profileStore: store) }
    private func onDisk() throws -> [String] {
        try JSONDecoder.app.decode(AgentProfileStore.File.self, from: Data(contentsOf: store.file)).agents.map(\.name)
    }

    @Test func missingFileComesBackFromTheBackup() throws {
        let first = harness()
        first.saveProfile(agent("SEO")); first.saveProfile(agent("Diseño"))
        try fm.removeItem(at: store.file)

        let next = harness()
        #expect(next.profiles.map(\.name) == ["SEO", "Diseño"])
        #expect(next.recoveryNotice?.contains("missing") == true)
        #expect(try onDisk() == ["SEO", "Diseño"])
        #expect(harness().recoveryNotice == nil)
    }

    @Test func unreadableFileIsKeptAsideAndRecovered() throws {
        harness().saveProfile(agent("SEO"))
        try Data("{ not json".utf8).write(to: store.file)
        #expect(harness().profiles.map(\.name) == ["SEO"])
        let aside = try fm.contentsOfDirectory(atPath: store.backupsDir.path).filter { $0.hasPrefix("damaged-") }
        #expect(aside.count == 1)
    }

    @Test func fileEmptiedBySomethingElseIsRecovered() throws {
        harness().saveProfile(agent("SEO"))
        // What earlier versions wrote when they took a launch for a fresh install.
        try Data(#"{"version": 1, "agents": []}"#.utf8).write(to: store.file)
        #expect(harness().profiles.map(\.name) == ["SEO"])
    }

    @Test func oneDamagedAgentDoesntTakeTheOthers() throws {
        let h = harness()
        h.saveProfile(agent("SEO")); h.saveProfile(agent("Diseño"))
        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: store.file)) as? [String: Any])
        var list = try #require(json["agents"] as? [[String: Any]])
        list[0]["id"] = "not a uuid"
        json["agents"] = list
        try JSONSerialization.data(withJSONObject: json).write(to: store.file)
        #expect(Set(harness().profiles.map(\.name)) == ["SEO", "Diseño"])
    }

    @Test func deletingIsRespectedAndCanBeUndone() throws {
        let h = harness()
        h.saveProfile(agent("SEO")); h.saveProfile(agent("Diseño"))
        let seo = try #require(h.profiles.first)
        h.deleteProfile(seo.id)
        #expect(try onDisk() == ["Diseño"])
        h.deleteProfile(try #require(h.profiles.first).id)
        // Deleting every one of them is your decision too: they don't come back on their own.
        let next = harness()
        #expect(next.profiles.isEmpty && next.recoveryNotice == nil)

        #expect(Set(next.restorableAgents().map(\.agent.name)) == ["SEO", "Diseño"])
        next.restoreAgent(seo)
        #expect(next.profiles == [seo])
        #expect(try onDisk() == ["SEO"])
        #expect(next.restorableAgents().map(\.agent.name) == ["Diseño"])
    }

    @Test func anotherCopyOfProjectNDoesntDropAgentsItDoesntKnow() throws {
        let a = harness()
        a.saveProfile(agent("SEO"))
        let b = harness()
        b.saveProfile(agent("Diseño"))
        // `a` still has the old list in memory.
        a.saveProfile(try #require(a.profiles.first))
        #expect(try onDisk() == ["SEO", "Diseño"])
        #expect(a.profiles.count == 2)
    }

    @Test func copiesMadeByHandCanBeRestoredFrom() throws {
        let h = harness()
        h.saveProfile(agent("SEO"))
        let old = AgentProfileStore.File(agents: [agent("Antiguo")], policy: nil)
        try JSONEncoder.app.encode(old).write(to: store.file.appendingPathExtension("bak-2026-11-15"))
        #expect(h.restorableAgents().map(\.agent.name) == ["Antiguo"])
    }

    @Test func backupsArePruned() throws {
        let h = harness()
        for i in 0..<(AgentProfileStore.maxBackups + 8) { h.saveProfile(agent("A\(i)")) }
        let kept = try fm.contentsOfDirectory(atPath: store.backupsDir.path)
        #expect(kept.count == AgentProfileStore.maxBackups)
        #expect(h.profiles.count == AgentProfileStore.maxBackups + 8)
    }

    /// The update to this version: the file is the previous one's, and there are no backups yet.
    @Test func updatingFromAVersionWithoutBackupsKeepsEveryAgent() throws {
        var seo = agent("SEO")
        seo.schedules = []; seo.workZone = ["docs"]; seo.mcpServers = ["notion"]; seo.autoMode = true; seo.slackChannelID = "C9"
        var policy = AgentPolicy()
        policy.perProjectSessionsMigrated = true; policy.autonomyMigrated = true; policy.copiesMigrated = true
        policy.maxTasksPerRequest = 7
        struct Old: Encodable { var version = 1; var agents: [AgentProfile]; var policy: AgentPolicy }
        try fm.createDirectory(at: store.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder.app.encode(Old(agents: [seo, agent("Diseño")], policy: policy)).write(to: store.file)
        let before = try Data(contentsOf: store.file)

        let updated = harness()
        #expect(updated.profiles.map(\.name) == ["SEO", "Diseño"] && updated.policy.maxTasksPerRequest == 7)
        let kept = try #require(updated.profiles.first)
        #expect(kept.id == seo.id && kept.workZone == ["docs"] && kept.mcpServers == ["notion"] && kept.autoMode && kept.slackChannelID == "C9")
        #expect(try Data(contentsOf: store.file) == before)   // opening it changes nothing

        // Opening it was enough to be protected, without having edited any agent since.
        try fm.removeItem(at: store.file)
        #expect(harness().profiles.map(\.name) == ["SEO", "Diseño"])
    }

    @Test func aNewVersionBacksUpYourFilesFirst() throws {
        let root = TestHome.url.appendingPathComponent("versions-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("one".utf8).write(to: root.appendingPathComponent("agents.json"))
        try Data("key".utf8).write(to: root.appendingPathComponent("secrets.json"))
        let dir = root.appendingPathComponent("backups/versions")
        func copies() throws -> [String] { try fm.contentsOfDirectory(atPath: dir.path).filter { $0 != "last-version" }.sorted() }

        VersionBackup.run(root: root, version: "1-aaa", now: Date(timeIntervalSince1970: 1_000_000))
        VersionBackup.run(root: root, version: "1-aaa", now: Date(timeIntervalSince1970: 1_000_100))
        #expect(try copies().count == 1)
        VersionBackup.run(root: root, version: "2-bbb", now: Date(timeIntervalSince1970: 1_000_200))
        let all = try copies()
        #expect(all.count == 2 && all.last?.hasSuffix("1-aaa") == true)
        #expect(try fm.contentsOfDirectory(atPath: dir.appendingPathComponent(all[1]).path) == ["agents.json"])
    }
}

import Foundation
import Testing
@testable import ProjectN

/// Several tasks of one agent in one project, switching CLI, one Slack channel.
extension AutonomyTests {
    private func wait(_ seconds: Double = 20, line: Int = #line, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(condition(), "waited at line \(line)")
    }

    private func developer(_ env: AgentHarnessTests.Env, _ change: (inout AgentProfile) -> Void = { _ in }) -> AgentProfile {
        var dev = AgentProfile(name: "Developer", role: "Developer", model: "claude-opus-5-5", instructions: "Code.")
        dev.permission = .editProject
        dev.allProjects = true
        dev.concurrencyLimit = 4
        dev.copiesPerProject = 2
        dev.sessionPolicy = .perProject
        change(&dev)
        env.harness.saveProfile(dev)
        return dev
    }

    private func makeRepo(_ path: String) async {
        try? FileManager.default.createDirectory(atPath: path + "/node_modules/x", withIntermediateDirectories: true)
        try? "node_modules\n.env\n".write(toFile: path + "/.gitignore", atomically: true, encoding: .utf8)
        try? "A=1".write(toFile: path + "/.env", atomically: true, encoding: .utf8)
        for a in [["init", "-q"], ["add", "-A"], ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "first"]] {
            let (ok, out) = await AgentHarness.runGit(a, in: path)
            #expect(ok, "\(out)")
        }
    }

    @Test func independentTasksInOneProjectRunAtOnceInTheirOwnCopy() async throws {
        let env = try await AgentHarnessTests.makeSharedEnv()
        defer { env.store.terminateAll() }
        env.harness.memoryIsShort = { false }
        await makeRepo(env.project.path)
        let dev = developer(env)
        func run(_ text: String, parallel: Bool = true, project: Project? = nil, resume: UUID? = nil) throws -> AgentTask {
            var r = AgentTaskRequest(agentID: dev.id, projectID: (project ?? env.project).id, instruction: text, origin: .local, resumeTaskID: resume)
            r.parallel = parallel
            return try env.harness.submit(r).get()
        }
        let first = try run("SLOW uno")
        try await wait { env.harness.task(first.id)?.status.isActive == true }
        #expect(env.harness.task(first.id)?.worktree == nil)   // the project was free

        // The Mac is short on memory: no second one until it isn't.
        env.harness.memoryIsShort = { true }
        let second = try run("SLOW dos")
        #expect(env.harness.task(second.id)?.status == .queued && env.harness.task(second.id)?.copy == nil)
        env.harness.memoryIsShort = { false }
        env.harness.pump()
        try await wait { env.harness.task(second.id)?.status.isActive == true }
        let copy = try #require(env.harness.task(second.id))
        let path = try #require(copy.worktree)
        #expect(copy.copy == 2 && copy.displayName == "Developer #2")
        #expect(path.hasPrefix(env.project.path + "/.worktrees/"))
        // What git doesn't track came along, and the copies' folder doesn't show up as a change.
        #expect(FileManager.default.fileExists(atPath: path + "/node_modules/x") && FileManager.default.fileExists(atPath: path + "/.env"))
        #expect(await AgentHarness.runGit(["status", "--porcelain"], in: env.project.path).1 == "")
        let pane = copy.workspaceID.flatMap { w in copy.paneID.flatMap { env.store.pane($0, in: w) } }?.1
        #expect(pane?.directory == path)
        let args = TestHome.url.appendingPathComponent("fake/args-\(copy.sessionID ?? "")-new")
        try await wait { (try? String(contentsOf: args, encoding: .utf8))?.contains("You work in your own copy") == true }

        // Two at once is the limit; a project without git can't be copied. Both wait, neither fails.
        let third = try run("tres")
        #expect(env.harness.task(third.id)?.status == .queued)
        let other = try run("SLOW", project: env.other), waits = try run("x", project: env.other)
        #expect(env.harness.task(other.id)?.status.isActive == true || env.harness.task(other.id)?.status == .queued)
        #expect(env.harness.task(waits.id)?.copy == nil)

        // Continuing that task goes back to its copy.
        env.harness.cancel(second.id)
        env.harness.cancel(third.id)
        let more = try run("corrige", parallel: false, resume: second.id)
        #expect(more.worktree == path && more.copy == 2)
        for t in env.harness.tasks where !t.status.isFinished { env.harness.cancel(t.id) }

        // Merged and clean → removed. Work that isn't merged is never removed.
        let place = ProjectCopy.Place(path: path, branch: copy.branch ?? "")
        try "new".write(toFile: path + "/b.txt", atomically: true, encoding: .utf8)
        #expect(await ProjectCopy.removeIfMerged(project: env.project.path, place: place) == false)
        for a in [["add", "-A"], ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "work"]] { _ = await AgentHarness.runGit(a, in: path) }
        #expect(await ProjectCopy.removeIfMerged(project: env.project.path, place: place) == false)
        _ = await AgentHarness.runGit(["merge", "-q", place.branch], in: env.project.path)
        #expect(await ProjectCopy.removeIfMerged(project: env.project.path, place: place) == true)
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test func usageLimitContinuesTheSameTaskOnTheOtherCLI() async throws {
        let env = try await AgentHarnessTests.makeSharedEnv()
        defer { env.store.terminateAll() }
        let script = TestHome.url.appendingPathComponent("fake-cursor.sh")
        try """
        #!/bin/sh
        printf '%s\\n' "$@" > "$PROJECTN_HOME/fake/cursor-args"
        echo "Hecho con Cursor"
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        env.store.settings.cursorCommand = script.path
        var dev = developer(env) { $0.fallbackRuntime = .cursorCLI; $0.autonomy = .full }
        let t = try env.harness.submit(AgentTaskRequest(agentID: dev.id, projectID: env.project.id, instruction: "USAGELIMIT arregla", origin: .local)).get()
        try await wait(30) { env.harness.task(t.id)?.status.isFinished == true }
        let done = try #require(env.harness.task(t.id))
        #expect(done.status == .completed && done.result == "Hecho con Cursor", "\(done.error ?? "")")
        #expect(done.runtime == .cursorCLI && done.restarts == 1)
        let args = (try? String(contentsOf: TestHome.url.appendingPathComponent("fake/cursor-args"), encoding: .utf8)) ?? ""
        #expect(args.contains("--force") && args.contains("-p") && args.contains("This task was already started"))

        // Without Full access Cursor can't edit (nothing could ask you): refused up front, not stuck.
        dev.autonomy = .high
        env.harness.saveProfile(dev)
        var r = AgentTaskRequest(agentID: dev.id, projectID: env.project.id, instruction: "x", origin: .local)
        r.runtime = .cursorCLI
        if case .success = env.harness.submit(r) { Issue.record("Cursor without Full access must be refused") }
    }

    @Test func oneSlackChannelArchivesTheOthers() async throws {
        let env = try await AgentHarnessTests.makeSharedEnv()
        defer { env.store.terminateAll() }
        var calls: [(String, String)] = []
        env.slack.apiCaller = { method, p in
            calls.append((method, p["channel"] as? String ?? p["name"] as? String ?? ""))
            return ["ok": true, "channel": ["id": "G-\(p["name"] ?? "")", "name": p["name"] ?? ""]]
        }
        var daily = AgentSchedule(); daily.frequency = .daily
        var hourly = AgentSchedule(); hourly.frequency = .hourly
        var dev = developer(env) { $0.ownSlackChannel = true; $0.schedules = [daily, hourly] }
        dev.slackChannelID = "G-dev"; dev.slackChannelName = "developer"
        env.harness.replaceProfileQuietly(dev)
        env.slack.useOneChannel()
        env.slack.syncAgentChannels()
        try await wait { env.harness.profile(dev.id)?.slackChannelID == nil }
        #expect(calls.contains { $0 == ("conversations.archive", "G-dev") })
        #expect(env.harness.profile(dev.id)?.schedules.map(\.slackTarget) == ["main", ""])
        #expect(env.harness.profiles.filter(\.ownSlackChannel).map(\.name) == ["Project Manager"])
        #expect(!calls.contains { $0 == ("conversations.create", "developer") })
    }

    @Test func statusMessageTellsCopiesApart() {
        func task(_ name: String, _ status: AgentTaskStatus, copy: Int? = nil, kind: TaskOrigin.Kind = .agent, agent: UUID) -> AgentTask {
            var t = AgentTask(agentID: agent, agentName: name, projectID: UUID(), projectName: "Demo", instruction: "Haz algo", origin: TaskOrigin(kind: kind),
                              runtime: .claudeCode, model: "m", permission: .editProject)
            t.status = status; t.copy = copy
            return t
        }
        let dev = UUID()
        let running = task("Dev", .running, copy: 2, agent: dev)
        let text = SlackStatusBoard.text([task("PM", .completed, kind: .slack, agent: UUID()), task("Dev", .completed, agent: dev), running,
                                          task("QA", .queued, agent: UUID())], progress: [running.id: "Ajustando el formulario"])
        #expect(text.hasPrefix("*Haz algo* · Demo\n"))
        #expect(text.contains("✅ *Dev #1*: terminado") && text.contains("🔄 *Dev #2*: Ajustando el formulario") && text.contains("⏳ *QA*: en espera"))
        #expect(!text.contains("*PM*"))
    }
}

struct FullAccessTests {
    private func decide(_ c: String, _ a: AgentAutonomy = .full, _ p: AgentPermission = .editProject, cwd: String? = nil) -> ApprovalTier {
        let ctx = ApprovalPolicy.Context(permission: p, projectPath: NSHomeDirectory() + "/Documents/demo", cwd: cwd, autonomy: a, autoMode: true)
        return ApprovalPolicy.decide(tool: "Bash", input: ["command": c], ctx)
    }

    @Test func neverAsks() {
        for c in ["rm -rf build", "git push -f", "kill $PID", "npm publish", "curl -X POST https://x.dev", "wp post delete 3", "rm -rf /tmp/x",
                  "S=/private/tmp/a; rm -rf \"$S/models\"", "rm -rf /dev/null 2>/dev/null", "find . -name '*.log' -delete", "echo x > ~/notes.txt"] {
            #expect(decide(c) == .allow, "\(c) → \(decide(c))")
        }
        // Refused, not asked: what nobody could undo.
        for c in ["rm -rf ~", "rm -rf ~/Documents", "rm -rf /", "cd .. && rm -rf *", "rm -rf .", "rm -rf .git", "sudo rm x", "bash -c 'rm -rf ~/Desktop'",
                  "rm -rf \"$DIR/\"", "rm -rf $HOME/Documents/*", "find ~ -name x -delete", "echo $(rm -rf ~/Music)", "diskutil eraseDisk JHFS+ x disk2"] {
            if case .deny = decide(c) {} else { Issue.record("\(c) → \(decide(c))") }
        }
        // It doesn't widen what the agent may do.
        if case .deny = decide("npm install", .full, .readOnly) {} else { Issue.record("read-only agents stay read-only") }
    }

    /// Commands that were sent to Slack for approval although they touched nothing outside the project.
    @Test func falseAlarms() {
        let tmp = "/private/tmp/claude-501/s/1/scratchpad"
        for c in ["grep -o '<link[^>]*hreflang[^>]*>' index.html", "node -e 'x.then(a => { ws.close() })'", "cd \(tmp) && cat > an.py <<'EOF'\nprint(1)\nEOF",
                  "SC=\(tmp); npm run build > $SC/fe.log 2>&1", "chmod +x scripts/run.sh", "cd web && npm test > ../api.log"] {
            #expect(decide(c, .high) == .allow, "\(c) → \(decide(c, .high))")
        }
        // Still what it was.
        for c in ["chmod -R 777 .", "echo x > /etc/hosts", "cat ~/.ssh/id_rsa", "echo k >> ~/.ssh/authorized_keys", "cd ~/.ssh && echo k > config"] {
            if case .user = decide(c, .high) {} else { Issue.record("\(c) → \(decide(c, .high))") }
        }
    }
}

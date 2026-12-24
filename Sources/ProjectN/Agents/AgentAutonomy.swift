import Foundation
import Security

/// Approvals, questions and delegation: what agents reach through `pn-agent` (hook + ProjectN MCP server).
extension AgentHarness {
    // MARK: Launch plumbing

    func depthAllowsDelegation(_ t: AgentTask, _ p: AgentProfile) -> Bool {
        p.canDelegate && t.depth < policy.maxDelegationDepth
    }

    func issueToken(for taskID: UUID) {
        if let old = tokenOfTask[taskID] { tokens.removeValue(forKey: old) }
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        tokens[token] = taskID
        tokenOfTask[taskID] = token
    }

    func revokeToken(for taskID: UUID) {
        if let t = tokenOfTask.removeValue(forKey: taskID) { tokens.removeValue(forKey: t) }
    }

    /// Environment + API keys for an agent pane. A pane restarted after its task ended gets no token,
    /// so its hook falls back to the CLI's own prompts.
    func launchContext(for pane: Pane) -> Store.AgentLaunchContext {
        var ctx = Store.AgentLaunchContext()
        guard let tid = pane.agentTaskID, let t = task(tid) else { return ctx }
        let keys = Set(store?.settings.apiKeyNames ?? [])
        ctx.apiKeyNames = (profile(t.agentID)?.apiKeys ?? []).filter(keys.contains)
        if let port = bridge.port { ctx.env["PROJECTN_AGENT_PORT"] = String(port) }
        if !t.status.isFinished, let token = tokenOfTask[tid] { ctx.env["PROJECTN_AGENT_TOKEN"] = token }
        ctx.env["PROJECTN_AGENT_TASK"] = tid.uuidString
        // Questions and waits can take long: don't let Claude Code give up on ProjectN's tools early.
        ctx.env["MCP_TOOL_TIMEOUT"] = String(max(60, (profile(t.agentID)?.timeoutMinutes ?? 30) * 60) * 1000)
        // Added here rather than saved with the pane, so panes restored from before get it too.
        if profile(t.agentID)?.canDelegate == true, AgentBridge.helperPath != nil {
            ctx.args = Self.noNativeSubagentArgs(t.runtime)
        }
        // Codex: HTTP header values (auth tokens) reach its MCP servers through the environment, not argv.
        if t.runtime == .codexCLI, let p = profile(t.agentID) {
            for (k, v) in MCPConfig.codexOverrides(raw: agentMCPServers(task: t, profile: p)).env { ctx.env[k] = v }
        }
        return ctx
    }

    /// Turns off the CLI's own subagents. A coordinator delegates with `delegate_task`, so every agent it starts
    /// has its pane and its task; the CLI's subagents run unseen inside the coordinator's session.
    static func noNativeSubagentArgs(_ runtime: AgentRuntime) -> [String] {
        switch runtime {
        // One token: the flag takes a list and would swallow what follows it.
        case .claudeCode: return ["--disallowedTools=Agent,Task,Workflow"]
        // `--disable multi_agent` / `multi_agent_v2` leave spawn_agent in place (checked on Codex 0.173).
        case .codexCLI: return ["-c", "agents.enabled=false"]
        case .cursorCLI: return []
        }
    }

    /// The MCP servers an agent gets in a project, whatever its runtime: Claude Code's (yours, then the
    /// project's ~/.claude.json entry and .mcp.json) that it hasn't turned off, then the ones checked from
    /// ProjectN's library. ProjectN's own server is added separately per runtime.
    func agentMCPServers(task: AgentTask, profile: AgentProfile) -> [String: Any] {
        var servers: [String: Any] = [:]
        if profile.useClaudeMCP, let project = store?.project(task.projectID) {
            for (k, v) in Self.claudeCodeMCPServers(projectPath: project.path) where profile.usesClaudeMCP(k) { servers[k] = v }
        }
        for (k, v) in (MCPConfig.loadRaw()["mcpServers"] as? [String: Any] ?? [:]) where profile.mcpServers.contains(k) { servers[k] = v }
        servers.removeValue(forKey: "projectn")
        return servers
    }

    /// Servers of Codex's own config.toml (name → summary), in the Codex home sessions use.
    func codexOwnMCPServers() -> [String: String] {
        guard let store else { return [:] }
        return MCPConfig.codexConfigServers(codexHome: SessionDiscovery.codexHome(store.settings))
    }

    /// Codex loads all of its config.toml servers unless told otherwise: the ones this agent isn't given are turned
    /// off, so it only has what its settings allow (same on/off list as the Claude Code servers). An agent that
    /// shouldn't touch a site can't, and a coordinator delegates that work instead of doing it.
    func codexMCPOverrides(granted: [String: Any], profile: AgentProfile) -> [String] {
        let off = codexOwnMCPServers().keys.filter { granted[$0] == nil && !profile.usesClaudeMCP($0) }
        return MCPConfig.codexDisableOverrides(off.sorted())
    }

    /// ~/.projectn/agents/run/<task>.json — ProjectN's server + the profile's servers, 0600.
    func writeMCPConfig(task: AgentTask, profile: AgentProfile, helper: String?) -> URL? {
        var servers = agentMCPServers(task: task, profile: profile)
        if let helper { servers["projectn"] = ["command": helper, "args": ["mcp"]] }
        AgentStore.bootstrap()
        let url = AgentStore.runDir.appendingPathComponent("\(task.id.uuidString).mcp.json")
        guard let data = try? JSONSerialization.data(withJSONObject: ["mcpServers": servers], options: [.prettyPrinted, .sortedKeys]) else { return nil }
        FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600])
        return url
    }

    /// MCP servers configured in Claude Code: user-level `mcpServers` in ~/.claude.json plus that file's entry for
    /// the project folder, plus a `.mcp.json` in the project. Later ones win on a name clash.
    nonisolated static func claudeCodeMCPServers(projectPath: String, home: String = NSHomeDirectory()) -> [String: Any] {
        let json = claudeJSON(home: home)
        var out = userClaudeMCPServers(json)
        for (k, v) in projectClaudeMCPServers(projectPath: projectPath, claudeJSON: json) { out[k] = v }
        out.removeValue(forKey: "projectn")
        return out
    }

    nonisolated static func claudeJSON(home: String = NSHomeDirectory()) -> [String: Any] {
        let file = URL(fileURLWithPath: home).appendingPathComponent(".claude.json")
        // Claude Code keeps all its projects' state in it (it can be MBs) and this is read on the main thread for
        // every launch and `list_agents`: parsed again only when it changed.
        let at = try? FileManager.default.attributesOfItem(atPath: file.path)
        let stamp = "\((at?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)-\(at?[.size] ?? 0)-\(at?[.systemFileNumber] ?? 0)"
        if let c = claudeJSONCache.withLock({ $0[file.path] }), c.stamp == stamp { return c.json }
        guard let data = try? Data(contentsOf: file) else { return [:] }
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        claudeJSONCache.withLock { $0[file.path] = (stamp, json) }
        return json
    }

    private nonisolated static let claudeJSONCache = LockedBox<[String: (stamp: String, json: [String: Any])]>([:])

    /// Your own servers in Claude Code (every project).
    nonisolated static func userClaudeMCPServers(_ claudeJSON: [String: Any]) -> [String: Any] {
        claudeJSON["mcpServers"] as? [String: Any] ?? [:]
    }

    /// A project's own servers: its entry in ~/.claude.json, then its `.mcp.json`.
    nonisolated static func projectClaudeMCPServers(projectPath: String, claudeJSON: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        let projects = claudeJSON["projects"] as? [String: Any] ?? [:]
        let entry = (projects[projectPath] ?? projects[PathGuard.canonical(projectPath)]) as? [String: Any]
        for (k, v) in entry?["mcpServers"] as? [String: Any] ?? [:] { out[k] = v }
        let local = URL(fileURLWithPath: projectPath).appendingPathComponent(".mcp.json")
        if let data = try? Data(contentsOf: local), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for (k, v) in json["mcpServers"] as? [String: Any] ?? [:] { out[k] = v }
        }
        return out
    }

    /// Claude Code's MCP servers an agent working in these projects could get, with where each comes from
    /// (shown in the agent editor so each one can be turned off). Claude in Chrome comes first.
    nonisolated static func claudeMCPCatalog(projects: [(name: String, path: String)], codex: [String: String] = [:],
                                             home: String = NSHomeDirectory()) -> [ClaudeMCPEntry] {
        let json = claudeJSON(home: home)
        var entries: [String: ClaudeMCPEntry] = [:]
        for (k, v) in userClaudeMCPServers(json) {
            entries[k] = ClaudeMCPEntry(name: k, summary: (v as? [String: Any]).map { MCPConfig.parse(k, $0).summary } ?? "", scope: [])
        }
        for p in projects {
            for (k, v) in projectClaudeMCPServers(projectPath: p.path, claudeJSON: json) {
                if entries[k] == nil {
                    entries[k] = ClaudeMCPEntry(name: k, summary: (v as? [String: Any]).map { MCPConfig.parse(k, $0).summary } ?? "", scope: [p.name])
                } else if !(entries[k]!.scope.isEmpty) {
                    entries[k]!.scope.append(p.name)
                }
            }
        }
        // Codex's own servers (config.toml): only Codex agents get them.
        for (k, summary) in codex where entries[k] == nil {
            entries[k] = ClaudeMCPEntry(name: k, summary: summary, scope: [], codexOnly: true)
        }
        entries.removeValue(forKey: "projectn")
        let chrome = ClaudeMCPEntry(name: ClaudeMCPEntry.chromeName, summary: "Claude Code's browser integration (screenshots are heavy on tokens)", scope: [])
        return [chrome] + entries.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// `--settings` JSON registering the PreToolUse hook for every tool. ProjectN's policy judges reads outside
    /// the project itself, so Claude Code's own read block (from your ~/.claude/settings.json) is turned off for
    /// agents: it asks again for commands it can't check statically (stdin scripts, computed paths, sed) that
    /// ProjectN already allowed.
    static func hookSettings(helper: String, timeoutSeconds: Int) -> String? {
        let obj: [String: Any] = ["hooks": ["PreToolUse": [["matcher": "*", "hooks": [[
            "type": "command", "command": "\(Shell.quote(helper)) hook", "timeout": max(60, timeoutSeconds),
        ]]]]],
                                  "permissions": ["blockReadsOutsideWorkingDirectories": false]]
        return (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) }
    }

    // MARK: Bridge requests

    func handleBridge(_ req: [String: Any], reply: @escaping AgentBridge.Reply) {
        guard let token = req["token"] as? String, let tid = tokens[token], let t = task(tid), !t.status.isFinished,
              let profile = profile(t.agentID) else {
            reply(["decision": "ask", "reason": "This session isn't an active ProjectN task.", "text": "Not an active ProjectN task.", "isError": true])
            return
        }
        switch req["op"] as? String {
        case "hook":
            handleHook(req["payload"] as? [String: Any] ?? [:], task: t, profile: profile, reply: reply)
        case "tools":
            reply(["tools": AgentTools.definitions(canDelegate: depthAllowsDelegation(t, profile))])
        case "call":
            let name = req["name"] as? String ?? ""
            let args = req["arguments"] as? [String: Any] ?? [:]
            callTool(name, args, task: t, profile: profile) { text, isError in reply(["text": text, "isError": isError]) }
        default:
            reply(["text": "Unknown operation", "isError": true, "decision": "ask"])
        }
    }

    private func handleHook(_ payload: [String: Any], task t: AgentTask, profile: AgentProfile, reply: @escaping AgentBridge.Reply) {
        guard let store, let project = store.project(t.projectID) else { reply(["decision": "ask"]); return }
        let tool = payload["tool_name"] as? String ?? ""
        let input = payload["tool_input"] as? [String: Any] ?? [:]
        let ctx = ApprovalPolicy.Context(permission: profile.permission, projectPath: t.worktree ?? project.path,
                                         cliTools: profile.cliTools, cwd: payload["cwd"] as? String, autonomy: profile.autonomy,
                                         autoMode: profile.autoMode, workZone: profile.workZone,
                                         ownBackground: backgroundCommands[t.id] ?? [],
                                         pushBranches: pushableBranches(for: t))
        let tier = ApprovalPolicy.decide(tool: tool, input: input, ctx)
        let summary = Self.describe(tool: tool, input: input)
        switch tier {
        case .allow:
            if !["Read", "Glob", "Grep", "LS", "TodoWrite"].contains(tool) {
                AuditLog.record("tool.allowed", ["task": t.id.uuidString, "agent": t.agentName, "tool": tool, "call": summary])
            }
            // Allowed only thanks to Auto mode: listed with the delivery's decisions.
            if profile.autoMode, profile.autonomy != .full {
                var asking = ctx
                asking.autoMode = false
                if case .allow = ApprovalPolicy.decide(tool: tool, input: input, asking) {} else {
                    AuditLog.record("tool.auto_approved", ["task": t.id.uuidString, "agent": t.agentName, "call": summary])
                }
            }
            rememberApproved(t.id, input: input, summary: summary)
            lastHookAllowed[t.id] = Date()
            if tool == "Bash", let command = input["command"] as? String {
                noteCommandFacts(command, runInBackground: input["run_in_background"] as? Bool == true,
                                 cwd: payload["cwd"] as? String ?? project.path, task: t)
            }
            noteProgress(t.id, tool == "Bash" ? ApprovalPolicy.clip(summary) : tool)
            reply(["decision": "allow", "reason": "Allowed by ProjectN policy (routine work in the project)."])
        case .deny(let why):
            lastHookAllowed.removeValue(forKey: t.id)
            AuditLog.record("tool.denied", ["task": t.id.uuidString, "agent": t.agentName, "tool": tool, "call": summary, "reason": why])
            reply(["decision": "deny", "reason": "ProjectN: \(why)"])
        case .orchestrator(let why), .user(let why):
            lastHookAllowed.removeValue(forKey: t.id)
            var route = AgentRequest.Route.user
            if case .orchestrator = tier, policy.grayApprover == .orchestrator,
               let parent = t.origin.parentTaskID, task(parent)?.status.isFinished == false {
                route = .orchestrator(parent)
            }
            createRequest(kind: .approval, task: t, summary: summary, reason: why, route: route) { r in
                switch r.status {
                case .approved:
                    self.rememberApproved(t.id, input: input, summary: summary)
                    self.lastHookAllowed[t.id] = Date()
                    if tool == "Bash", let command = input["command"] as? String {
                        self.noteCommandFacts(command, runInBackground: input["run_in_background"] as? Bool == true,
                                              cwd: payload["cwd"] as? String ?? project.path, task: t)
                    }
                    reply(["decision": "allow", "reason": "Approved by \(r.decidedBy ?? "the user")" + (r.answer.map { ": \($0)" } ?? ".")])
                case .expired:
                    reply(["decision": "deny", "reason": "No approval within the time limit, so ProjectN blocked it. Don't retry; report that it needs approval."])
                default:
                    reply(["decision": "deny", "reason": "Denied by \(r.decidedBy ?? "the user")" + (r.answer.map { ": \($0)" } ?? ".") + " Don't try another way to do it."])
                }
            }
        }
    }

    func rememberApproved(_ taskID: UUID, input: [String: Any], summary: String) {
        let text = (input["command"] as? String) ?? (input["file_path"] as? String) ?? summary
        var list = (recentlyApproved[taskID] ?? []).filter { Date().timeIntervalSince($0.at) < 180 }
        list.append((text, Date()))
        recentlyApproved[taskID] = Array(list.suffix(20))
    }

    static func describe(tool: String, input: [String: Any]) -> String {
        if let c = input["command"] as? String { return ApprovalPolicy.clip(c) }
        if let p = (input["file_path"] ?? input["path"]) as? String { return "\(tool) \(p)" }
        if let u = input["url"] as? String { return "\(tool) \(u)" }
        let args = (try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        return ApprovalPolicy.clip("\(tool) \(args)")
    }

    // MARK: Requests

    func createRequest(kind: AgentRequest.Kind, task t: AgentTask, summary: String, reason: String,
                       route: AgentRequest.Route, terminalPrompt: Bool = false, completion: @escaping (AgentRequest) -> Void) {
        var r = AgentRequest(taskID: t.id, agentName: t.displayName, kind: kind, summary: Redactor.redact(summary),
                             reason: Redactor.redact(reason), route: route)
        if terminalPrompt { r.terminalPrompt = true }
        requests.append(r)
        requestWaiters[r.id, default: []].append(completion)
        // A question doesn't stop the agent's turn (it ends it itself); approvals hold the tool call.
        if kind == .approval { setStatus(t.id, .needsApproval) }
        AuditLog.record("request.created", ["request": r.id.uuidString, "task": t.id.uuidString, "agent": t.agentName,
                                            "kind": kind.rawValue, "route": Self.routeLabel(route), "summary": summary, "reason": reason])
        if case .orchestrator(let o) = route {
            if orchestratorWaiters[o]?.isEmpty == false {
                wakeOrchestrator(o)
            } else {
                // The coordinator isn't inside wait_for_tasks: tell it in its session.
                let how = kind == .approval ? "answer_request(request_id: \"\(r.id.uuidString)\", decision: approve | deny | escalate)"
                                            : "answer_request(request_id: \"\(r.id.uuidString)\", decision: answer, text: …)"
                queueForSession(o, "## \(t.agentName) needs you (\(kind == .approval ? "approval" : "question"))\n\n\(r.summary)\n\(r.reason)\n\nDecide with \(how), or escalate it to the user.")
            }
        }
        emitEvent(t, .requestCreated(r))
    }

    /// Ends a pending request without a decision (expired, answered in the terminal, …).
    func closeRequest(_ id: UUID, status: AgentRequest.Status, by: String) {
        guard let i = requests.firstIndex(where: { $0.id == id }), requests[i].isPending else { return }
        var r = requests[i]
        r.status = status
        r.decidedBy = by
        r.decidedAt = Date()
        finishRequest(i, r)
    }

    /// Decide a pending request (from Slack, the Tasks screen, or the orchestrator's `answer_request`).
    @discardableResult
    func resolveRequest(_ id: UUID, approve: Bool? = nil, answer: String? = nil, by: String) -> Bool {
        guard let i = requests.firstIndex(where: { $0.id == id }), requests[i].isPending else { return false }
        var r = requests[i]
        switch r.kind {
        case .approval: r.status = (approve ?? false) ? .approved : .denied
        case .question: r.status = .answered
        }
        r.answer = answer.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        r.decidedBy = by
        r.decidedAt = Date()
        finishRequest(i, r)
        return true
    }

    /// Hand a request routed to the orchestrator over to you.
    func escalateRequest(_ id: UUID, note: String?) {
        guard let i = requests.firstIndex(where: { $0.id == id }), requests[i].isPending else { return }
        requests[i].route = .user
        if let note, !note.isEmpty { requests[i].reason += " — orchestrator: \(note)" }
        AuditLog.record("request.escalated", ["request": id.uuidString])
        if let t = task(requests[i].taskID) { emitEvent(t, .requestCreated(requests[i])) }
    }

    private func finishRequest(_ i: Int, _ r: AgentRequest) {
        requests[i] = r
        AuditLog.record("request.\(r.status.rawValue)", ["request": r.id.uuidString, "agent": r.agentName, "by": r.decidedBy ?? "",
                                                         "summary": r.summary, "answer": r.answer ?? ""])
        for w in requestWaiters.removeValue(forKey: r.id) ?? [] { w(r) }
        rememberDecision(r)
        if let t = task(r.taskID) {
            if !t.status.isFinished, !requests.contains(where: { $0.taskID == t.id && $0.isPending }) { setStatus(t.id, .running) }
            emitEvent(task(r.taskID) ?? t, .requestResolved(r))
        }
        // Keep the list short: resolved requests older than a day go away.
        requests.removeAll { !$0.isPending && ($0.decidedAt ?? Date()) < Date().addingTimeInterval(-86400) }
    }

    /// Called every tick and when a task ends: pending requests past the limit (or of ended tasks) expire.
    func expireRequests() {
        let limit = Double(policy.requestTimeoutMinutes * 60)
        for r in requests where r.isPending {
            let ended = task(r.taskID)?.status.isFinished ?? true
            guard ended || Date().timeIntervalSince(r.createdAt) > limit,
                  let i = requests.firstIndex(where: { $0.id == r.id }) else { continue }
            var x = r
            x.status = .expired
            x.decidedBy = ended ? "ProjectN (task ended)" : "ProjectN (no answer in \(policy.requestTimeoutMinutes) min)"
            x.decidedAt = Date()
            finishRequest(i, x)
        }
    }

    static func routeLabel(_ r: AgentRequest.Route) -> String {
        if case .orchestrator(let id) = r { return "orchestrator:\(id.uuidString)" }
        return "user"
    }

    func pendingUserRequests() -> [AgentRequest] {
        requests.filter { $0.isPending && $0.route == .user }
    }

    // MARK: Orchestrator wake-ups

    func wakeOrchestrator(_ id: UUID) {
        for w in orchestratorWaiters.removeValue(forKey: id) ?? [] { w() }
    }

    /// A child changed state: its parent's `wait_for_tasks` should look again.
    func taskChanged(_ t: AgentTask) {
        if let p = t.origin.parentTaskID { wakeOrchestrator(p) }
    }

    // MARK: Tools

    func callTool(_ name: String, _ a: [String: Any], task t: AgentTask, profile: AgentProfile,
                  reply: @escaping (String, Bool) -> Void) {
        let delegator = depthAllowsDelegation(t, profile)
        func needDelegate() -> Bool {
            if !delegator { reply("\(profile.name) can't delegate (not enabled in its profile, or the delegation depth limit is reached).", true) }
            return delegator
        }
        AuditLog.record("tool.projectn", ["task": t.id.uuidString, "agent": t.agentName, "tool": name])
        noteProgress(t.id, name)
        switch name {
        case "ask":
            // Non-blocking: Claude Code moves MCP calls that run over 2 minutes to the background and the agent then
            // ends its turn, so a blocking ask lost every answer that took longer. Now the question is sent, the
            // agent ends its turn, and the answer is typed into the same session when it comes.
            let q = (a["question"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !q.isEmpty else { reply("Missing `question`.", true); return }
            if profile.autoMode {
                AuditLog.record("question.skipped", ["task": t.id.uuidString, "agent": t.agentName, "question": q])
                reply("Auto mode is on: nobody will answer questions. Decide yourself — use the project's files and notes, "
                      + "pick the most reasonable option, state your assumption in one line in your final answer, and continue now.", false)
                return
            }
            if let open = t.awaitingAnswer, requests.contains(where: { $0.id == open && $0.isPending }) {
                reply("You already have a question waiting for an answer. End your turn now; the answer will arrive as your next message.", false)
                return
            }
            var route = AgentRequest.Route.user
            if let parent = t.origin.parentTaskID, task(parent)?.status.isActive == true { route = .orchestrator(parent) }
            let taskID = t.id
            createRequest(kind: .question, task: t, summary: q, reason: "Question from \(t.agentName)", route: route) { [weak self] r in
                guard let self else { return }
                self.update(taskID) { if $0.awaitingAnswer == r.id { $0.awaitingAnswer = nil } }
                guard let cur = self.task(taskID), !cur.status.isFinished else { return }
                self.queueForSession(taskID, PromptComposer.answerMessage(r))
            }
            if let r = requests.last(where: { $0.taskID == t.id && $0.kind == .question }) {
                update(t.id) { $0.awaitingAnswer = r.id }
            }
            let who: String
            if case .orchestrator = route { who = t.origin.delegatedBy ?? "your coordinator" } else { who = "the user" }
            reply("Question sent to \(who). Now end your turn with one short line (don't repeat the question). "
                  + "The answer will arrive as the next message in this session and you'll continue from there.", false)

        case "record_decision":
            let decision = (a["decision"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !decision.isEmpty else { reply("Missing `decision`.", true); return }
            let why = (a["why"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            AuditLog.record("decision.auto", ["task": t.id.uuidString, "agent": t.agentName, "decision": decision, "why": why])
            reply("Recorded in this request's delivery. Continue.", false)

        case "save_project_note":
            let note = (a["note"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard note.count >= 10 else { reply("Missing `note` (one durable fact, with links / IDs).", true); return }
            var target = store?.project(t.projectID)
            if let pname = a["project"] as? String, !pname.isEmpty {
                guard let p = namedProject(pname, for: profile) else { reply("No project named “\(pname)” that you can access.", true); return }
                target = p
            }
            guard let target, target.id != Store.coordinationProjectID else {
                reply("You work outside the projects: pass `project` (the project the fact is about).", true); return
            }
            var outdated: String?
            if let quoted = a["replaces"] as? String, !quoted.trimmingCharacters(in: .whitespaces).isEmpty {
                let found = AgentStore.projectNotes(target.id, quoting: quoted)
                guard found.count == 1 else {
                    reply("Not saved: `replaces` must quote exactly one note, and \(found.count) match. Find it with project_notes and copy its text.", true); return
                }
                outdated = found[0]
            }
            let similar = AgentStore.similarProjectNotes(target.id, to: note).filter { $0 != outdated }
            let added = AgentStore.addProjectNote(target.id, note, by: t.agentName)
            if added, let outdated {
                AgentStore.removeProjectNote(target.id, line: outdated)
                AuditLog.record("project.note_replaced", ["agent": t.agentName, "project": target.name, "old": outdated, "note": note])
            }
            if added { noteDecisionSaved(note, task: t) }
            AuditLog.record("project.note", ["agent": t.agentName, "project": target.name, "note": note])
            var answer = added ? "Saved. Every agent working on \(target.name) gets it from now on." : "Already in the project notes."
            if added, !similar.isEmpty {
                answer += " Similar notes that were already there:\n" + similar.map { PromptComposer.oneLine($0, 300) }.joined(separator: "\n")
                    + "\nIf yours makes one of them outdated, tell the user which in your answer."
            }
            reply(answer, false)

        case "project_info":
            guard needDelegate() else { return }
            let pname = a["project"] as? String ?? ""
            guard let p = namedProject(pname, for: profile) else { reply("No project named “\(pname)” that you can access.", true); return }
            var d: [String: Any] = ["name": p.name, "path": p.path,
                                    "active_tasks": tasks.filter { $0.projectID == p.id && $0.status.isActive }.map(liveStatus)]
            if let readme = ContextLoader.readmeNames.first(where: { FileManager.default.fileExists(atPath: (p.path as NSString).appendingPathComponent($0)) }),
               let text = try? String(contentsOfFile: (p.path as NSString).appendingPathComponent(readme), encoding: .utf8) {
                d["readme_excerpt"] = text.count > 3000 ? String(text.prefix(3000)) + "\n[… read \(readme) for the rest]" : text
            }
            let found = AgentStore.searchProjectNotes(p.id, query: "", limit: 8, maxChars: 3000)
            if !found.notes.isEmpty {
                d["project_notes_newest"] = found.notes
                if found.total > found.notes.count {
                    d["project_notes_total"] = found.total
                    d["note"] = "Only the newest notes: search the rest with project_notes(query, project)."
                }
            }
            reply(Self.json(d), false)

        case "project_notes":
            var target = store?.project(t.projectID)
            if let pname = a["project"] as? String, !pname.isEmpty {
                guard let p = namedProject(pname, for: profile) else { reply("No project named “\(pname)” that you can access.", true); return }
                target = p
            }
            guard let target, target.id != Store.coordinationProjectID else {
                reply("You work outside the projects: pass `project`.", true); return
            }
            let query = (a["query"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let found = AgentStore.searchProjectNotes(target.id, query: query)
            var d: [String: Any] = ["project": target.name, "total_notes": found.total, "notes": found.notes]
            if found.total == 0 { d["note"] = "This project has no notes yet." }
            else if found.notes.isEmpty { d["note"] = "No note matches. Try other keywords, or none for the newest notes." }
            reply(Self.json(d), false)

        case "list_agents":
            guard needDelegate() else { return }
            let projectPath = store?.project(t.projectID)?.path ?? ""
            let inherited = Array(Self.claudeCodeMCPServers(projectPath: projectPath).keys)
            let codexOwn = Array(codexOwnMCPServers().keys)
            let others = availableAgents().filter { $0.id != profile.id }
            // A Codex agent also has the servers of Codex's own config it isn't turned off for.
            let servers = others.map { p in
                Set(p.mcpServers + inherited.filter(p.usesClaudeMCP) + (p.runtime == .codexCLI ? codexOwn.filter(p.usesClaudeMCP) : []))
            }
            // Listed once: repeating them for every agent was most of this answer, and it stays in the conversation.
            let shared = servers.dropFirst().reduce(servers.first ?? []) { $0.intersection($1) }
            let list = zip(others, servers).map { p, own -> [String: Any] in
                return ["name": p.name, "role": p.role, "model": p.model, "access": p.permission.label,
                        "cli": p.runtime.label, "copies_per_project": p.copiesPerProject,
                        "autonomy": p.autonomy == .full ? p.autonomy.label : p.autoMode ? "Auto mode" : p.autonomy.label,
                        "projects": p.allProjects ? "all" : (store?.state.projects.filter { p.mayAccess($0.id) }.map(\.name).joined(separator: ", ") ?? ""),
                        "other_mcp_servers": own.subtracting(shared).sorted(), "cli_tools": p.cliTools, "can_delegate": p.canDelegate,
                        "busy": tasks.contains { $0.agentID == p.id && $0.status.isActive },
                        // Without these a coordinator read "busy" as "taken" and sent dev work to another role.
                        "max_parallel_tasks": max(1, p.concurrencyLimit),
                        "free_slots": max(0, max(1, p.concurrencyLimit) - activeCount(agent: p.id)),
                        "working_on": tasks.filter { $0.agentID == p.id && ($0.status.isActive || $0.status == .queued) }.map(liveStatus)]
            }
            reply(Self.json(["agents": list, "mcp_servers_all_have": shared.sorted(),
                             "note": "working_on shows each agent's live tasks; `blocked_on_user` means it is stopped until the user answers (tell the user). An agent runs up to max_parallel_tasks tasks at once (in different projects; edits in the same project take turns): for several pieces of work for one role, delegate each to that same agent instead of an agent with another role."]), false)

        case "delegate_task":
            guard needDelegate() else { return }
            let agentName = a["agent"] as? String ?? ""
            guard let target = Self.agent(named: agentName, in: availableAgents()) else {
                let names = availableAgents().filter { $0.id != profile.id }.map { "\($0.name) (\($0.role))" }.joined(separator: ", ")
                reply("No enabled agent named “\(agentName)”. You can delegate to: \(names.isEmpty ? "nobody yet" : names).", true); return
            }
            guard target.id != profile.id else { reply("Delegate to another agent, not to yourself.", true); return }
            let bare = (a["instruction"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !bare.isEmpty else { reply("Missing `instruction`.", true); return }
            let context = (a["context"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard context.count >= 30 else {
                reply("Add `context`: the agent doesn't see your conversation. Give the goal in the user's words, where the inputs live (Notion pages / databases with links, URLs, files), what's known or decided, and constraints.", true)
                return
            }
            var instruction = bare + "\n\n## Context from \(t.agentName)\n" + context + delegationBackground(for: t)
            let rootID = t.rootTaskID ?? t.id
            let created = tasks.filter { $0.rootTaskID == rootID && $0.id != rootID }.count
            guard created < policy.maxTasksPerRequest else {
                reply("Limit reached: at most \(policy.maxTasksPerRequest) delegated tasks per request.", true); return
            }
            var projectID = t.projectID
            if let pname = a["project"] as? String, !pname.isEmpty {
                guard let p = namedProject(pname, for: profile) else {
                    reply("No project named “\(pname)” that you can access.", true); return
                }
                projectID = p.id
            } else if projectID == Store.coordinationProjectID {
                reply("Pass `project`: you work outside the projects, so say which one this task is for (exact name from your list).", true); return
            }
            // Slack attachments sit in the delegator's project; the other agent can only read its own.
            if projectID != t.projectID, let from = store?.project(t.projectID), let to = store?.project(projectID) {
                instruction = SlackFiles.carry(instruction, from: from, to: to)
            }
            let deps = (a["depends_on"] as? [String] ?? []).compactMap(UUID.init(uuidString:))
            var origin = t.origin
            origin.kind = .agent
            origin.parentTaskID = t.id
            origin.delegatedBy = t.agentName
            var request = AgentTaskRequest(agentID: target.id, projectID: projectID, instruction: instruction, origin: origin, dependsOn: deps)
            request.parallel = a["parallel"] as? Bool == true
            request.model = a["model"] as? String
            request.effort = a["effort"] as? String
            if let cli = a["cli"] as? String, !cli.isEmpty {
                guard let runtime = AgentRuntime.named(cli) else { reply("Unknown cli “\(cli)”: use claude, codex or cursor.", true); return }
                request.runtime = runtime
            }
            if let c = a["continue_task"] as? String, !c.isEmpty {
                guard let cid = UUID(uuidString: c), let earlier = task(cid), isDelegated(earlier, by: t), earlier.agentID == target.id else {
                    reply("continue_task must be a task you delegated to \(target.name).", true); return
                }
                request.resumeTaskID = cid
                request.projectID = earlier.projectID
                request.parallel = false
            }
            switch submit(request) {
            case .success(let child):
                reply(Self.json(["task_id": child.id.uuidString, "agent": child.agentName, "project": child.projectName,
                                 "status": child.status.rawValue,
                                 "next": "Delegate anything else, then end your turn: the result arrives as a new message. Use wait_for_tasks only if it will finish within a minute or two."]), false)
            case .failure(let e):
                reply("Couldn't delegate: \(e.description)", true)
            }

        case "request_review":
            guard needDelegate() else { return }
            guard let id = (a["task_id"] as? String).flatMap(UUID.init(uuidString:)), let original = task(id),
                  original.origin.parentTaskID == t.id || original.id == t.id else { reply("Unknown task_id (use one of your tasks).", true); return }
            let reviewerName = (a["reviewer_agent"] as? String ?? "").folded
            guard let reviewer = availableAgents().first(where: { $0.name.folded == reviewerName }), reviewer.id != profile.id else {
                reply("No enabled reviewer agent with that name.", true); return
            }
            let body = (a["instruction"] as? String ?? "Review this work and list concrete problems.")
                + "\n\nWork to review — task “\(original.instruction)” by \(original.agentName):\n\(original.result ?? "(not finished yet; wait for it)")"
            var origin = t.origin
            origin.kind = .agent; origin.parentTaskID = t.id; origin.delegatedBy = t.agentName
            switch submit(AgentTaskRequest(agentID: reviewer.id, projectID: original.projectID, instruction: body, origin: origin,
                                           dependsOn: original.status.isFinished ? [] : [original.id])) {
            case .success(let r): reply(Self.json(["task_id": r.id.uuidString, "status": r.status.rawValue]), false)
            case .failure(let e): reply("Couldn't create the review: \(e.description)", true)
            }

        case "get_task":
            guard let id = (a["task_id"] as? String).flatMap(UUID.init(uuidString:)), let c = task(id),
                  isDelegated(c, by: t) else { reply("Unknown task_id (only tasks you delegated; list_agents shows them).", true); return }
            var d = snapshot(c)
            d.merge(liveStatus(c)) { cur, _ in cur }
            reply(Self.json(d), false)

        case "message_task":
            guard needDelegate() else { return }
            guard let id = (a["task_id"] as? String).flatMap(UUID.init(uuidString:)), let c = task(id),
                  isDelegated(c, by: t) else { reply("Unknown task_id (only tasks you delegated; list_agents shows them).", true); return }
            let text = (a["message"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { reply("Missing `message`.", true); return }
            guard c.status.isActive || c.status == .queued else { reply("That task already ended (\(c.status.rawValue)); delegate a new one.", true); return }
            deliverMessage("(from \(t.agentName)) " + text, to: id)
            var out: [String: Any] = ["queued": true]
            if let blocked = liveStatus(c)["blocked_on_user"] {
                out["note"] = "It is stopped waiting for the user, so it reads your message only after that is answered. Tell the user."
                out["blocked_on_user"] = blocked
            }
            reply(Self.json(out), false)

        case "wait_for_tasks":
            guard needDelegate() else { return }
            let mine = tasks.filter { $0.origin.parentTaskID == t.id }.map(\.id)
            let ids = (a["task_ids"] as? [String])?.compactMap(UUID.init(uuidString:)).filter(mine.contains) ?? mine
            // Under Claude Code's 2-minute limit for a tool call (it moves longer calls to the background).
            let timeout = min(90, max(5, (a["timeout_seconds"] as? Double) ?? 90))
            waitForChildren(orchestrator: t.id, ids: ids, deadline: Date().addingTimeInterval(timeout), reply: reply)

        case "answer_request":
            guard let id = (a["request_id"] as? String).flatMap(UUID.init(uuidString:)),
                  let r = requests.first(where: { $0.id == id }), r.isPending, r.route == .orchestrator(t.id) else {
                reply("Unknown or already handled request_id.", true); return
            }
            let decision = (a["decision"] as? String ?? "").lowercased()
            let text = a["text"] as? String
            switch decision {
            case "approve" where r.kind == .approval: resolveRequest(id, approve: true, answer: text, by: t.agentName)
            case "deny" where r.kind == .approval: resolveRequest(id, approve: false, answer: text, by: t.agentName)
            case "answer" where r.kind == .question:
                guard let text, !text.isEmpty else { reply("`answer` needs `text`.", true); return }
                resolveRequest(id, answer: text, by: t.agentName)
            case "escalate": escalateRequest(id, note: text)
            default: reply("decision must be approve / deny (approvals), answer (questions) or escalate.", true); return
            }
            reply("Done.", false)

        case "create_project":
            guard needDelegate() else { return }
            let rawName = a["name"] as? String ?? ""
            guard policy.allowProjectCreation else { reply(ProjectCreationError.disabled.description, true); return }
            guard let path = plannedProjectPath(rawName) else { reply(ProjectCreationError.invalidName(rawName).description, true); return }
            if let existing = store?.state.projects.first(where: { $0.name.folded == rawName.folded }) {
                reply("A project named \(existing.name) already exists; use it.", false); return
            }
            guard !FileManager.default.fileExists(atPath: path) else { reply(ProjectCreationError.exists(path).description, true); return }
            let about = a["description"] as? String
            // Cautious agents ask first; others create it (it's an empty folder + README, nothing is lost).
            if profile.autonomy != .cautious || profile.autoMode {
                switch createProject(name: rawName, description: about, by: t.agentName) {
                case .success(let p):
                    reply(Self.json(["project": p.name, "path": p.path, "next": "Delegate work with delegate_task(project: \"\(p.name)\")."]), false)
                case .failure(let e):
                    reply(e.description, true)
                }
                return
            }
            createRequest(kind: .approval, task: t, summary: "Create project “\(rawName)” at \(path)",
                          reason: "Creates a new project folder", route: .user) { [weak self] r in
                guard let self else { return }
                guard r.status == .approved else {
                    reply("Not created: \(r.status == .expired ? "no answer in time" : "denied by \(r.decidedBy ?? "the user")")\(r.answer.map { " (\($0))" } ?? "").", false)
                    return
                }
                switch self.createProject(name: rawName, description: about, by: t.agentName) {
                case .success(let p):
                    reply(Self.json(["project": p.name, "path": p.path, "next": "Delegate work with delegate_task(project: \"\(p.name)\")."]), false)
                case .failure(let e):
                    reply(e.description, true)
                }
            }

        case _ where Self.deliveryToolNames.contains(name):
            callDeliveryTool(name, a, task: t, profile: profile, reply: reply)

        case "cancel_task":
            guard let id = (a["task_id"] as? String).flatMap(UUID.init(uuidString:)), let c = task(id),
                  c.origin.parentTaskID == t.id else { reply("Unknown task_id (only your own delegated tasks).", true); return }
            cancel(id)
            reply("Cancelled.", false)

        default:
            reply("Unknown tool \(name).", true)
        }
    }

    private func waitForChildren(orchestrator: UUID, ids: [UUID], deadline: Date, reply: @escaping (String, Bool) -> Void) {
        let pending = requests.filter { $0.isPending && $0.route == .orchestrator(orchestrator) }
        let children = ids.compactMap(task)
        let allDone = children.allSatisfy { $0.status.isFinished }
        let orchestratorGone = task(orchestrator)?.status.isFinished ?? true
        if !pending.isEmpty || allDone || Date() >= deadline || orchestratorGone {
            // A result it already got from an earlier wait isn't sent again: it's in its conversation.
            let given = resultsGiven[orchestrator] ?? []
            var out: [String: Any] = ["tasks": children.map { c -> [String: Any] in
                var d = snapshot(c)
                if given.contains(c.id), d["result"] != nil { d["result"] = "(already sent to you; get_task shows it again)" }
                return d
            }]
            resultsGiven[orchestrator] = given.union(children.filter { $0.status.isFinished && $0.result != nil }.map(\.id))
            if !pending.isEmpty {
                out["requests_for_you"] = pending.map {
                    ["request_id": $0.id.uuidString, "from_agent": $0.agentName, "kind": $0.kind.rawValue,
                     "summary": $0.summary, "reason": $0.reason,
                     "how_to_answer": $0.kind == .approval ? "answer_request(decision: approve|deny|escalate)" : "answer_request(decision: answer, text: …)"]
                }
            }
            out["all_finished"] = allDone
            if children.isEmpty { out["note"] = "You have no delegated tasks." }
            else if !allDone && pending.isEmpty {
                out["note"] = "Still running. End your turn telling the user what is in progress: each result will be sent to you as a new message. Wait again only if it is about to finish."
            }
            reply(Self.json(out), false)
            return
        }
        var fired = false
        let resume = { [weak self] in
            guard !fired else { return }
            fired = true
            self?.waitForChildren(orchestrator: orchestrator, ids: ids, deadline: deadline, reply: reply)
        }
        orchestratorWaiters[orchestrator, default: []].append(resume)
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.1, deadline.timeIntervalSinceNow)) { resume() }
    }

    /// What a delegated task gets besides the coordinator's own context: the user's words that led to it.
    func delegationBackground(for t: AgentTask) -> String {
        var asks: [String] = recentConversation(for: t, limit: 3).map(\.instruction)
        if t.origin.automatic != true { asks.append(t.instruction) }
        asks += (t.followUps ?? []).filter { $0.hasPrefix("## New message") || $0.hasPrefix("## Answer to your question") }
        let lines = asks.suffix(5).map { "- " + PromptComposer.oneLine($0.replacingOccurrences(of: "## New message from the user (sent while you were working)", with: ""), 500) }
        guard !lines.isEmpty else { return "" }
        return "\n\n## What the user asked \(t.agentName) (verbatim, most recent last)\n" + lines.joined(separator: "\n")
    }

    func snapshot(_ c: AgentTask) -> [String: Any] {
        var d: [String: Any] = ["task_id": c.id.uuidString, "agent": c.agentName, "project": c.projectName,
                                "status": c.status.rawValue, "instruction": ApprovalPolicy.clip(c.instruction)]
        if c.status == .queued { d["waiting_for"] = queueReason(c) }
        if let b = c.branch { d["copy"] = c.displayName; d["branch"] = b; d["folder"] = c.worktree }
        if let r = c.result { d["result"] = r.count > 6000 ? String(r.prefix(6000)) + "\n[…truncated]" : r }
        if let e = c.error { d["error"] = e }
        if !c.notes.isEmpty { d["notes"] = c.notes }
        return d
    }

    /// A task this agent delegated, in this or an earlier turn (each Slack message is a new coordinator task).
    func isDelegated(_ c: AgentTask, by t: AgentTask) -> Bool {
        guard let pid = c.origin.parentTaskID else { return false }
        return pid == t.id || task(pid)?.agentID == t.agentID
    }

    /// What a task is doing right now, including anything it's stopped on.
    func liveStatus(_ c: AgentTask) -> [String: Any] {
        var d: [String: Any] = ["task_id": c.id.uuidString, "project": c.projectName, "status": c.status.rawValue,
                                "task": PromptComposer.oneLine(c.instruction, 160)]
        if let s = c.startedAt { d["minutes_since_start"] = Int(Date().timeIntervalSince(s) / 60) }
        if let by = c.origin.delegatedBy { d["delegated_by"] = by }
        if c.copy != nil { d["copy"] = c.displayName; d["branch"] = c.branch }
        if let r = requests.first(where: { $0.taskID == c.id && $0.isPending }) {
            let who: String
            if case .orchestrator = r.route { who = "blocked_on_you" } else { who = "blocked_on_user" }
            d[who] = ["kind": r.kind.rawValue, "request_id": r.id.uuidString, "what": ApprovalPolicy.clip(r.summary),
                      "minutes_waiting": Int(Date().timeIntervalSince(r.createdAt) / 60)]
        } else if let p = c.paneID, let rt = store?.runtimes[p], case .needsInput(let q) = rt.activity {
            d["blocked_on_user"] = ["kind": "terminal prompt", "what": q]
        }
        return d
    }

    /// The agent a coordinator means: its name or id, or else the only one it can be by a usual name of its role
    /// ("dev" → Developer, "tester" → QA) or by its role. Never a guess between two.
    static func agent(named raw: String, in agents: [AgentProfile]) -> AgentProfile? {
        let n = raw.folded.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return nil }
        if let exact = agents.first(where: { $0.name.folded == n || $0.id.uuidString.lowercased() == n }) { return exact }
        var meant: Set<String> = [n]
        for (name, aliases) in AgentStarterPack.aliases where name.folded == n || aliases.contains(n) {
            meant.formUnion(aliases + [name.folded])
        }
        let byName = agents.filter { meant.contains($0.name.folded) }
        let hits = byName.isEmpty ? agents.filter { meant.contains($0.role.folded) } : byName
        return hits.count == 1 ? hits[0] : nil
    }

    /// A project the agent may access, by (folded) name or folder name.
    func namedProject(_ name: String, for profile: AgentProfile) -> Project? {
        let n = name.folded.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return nil }
        return store?.state.projects.first { profile.mayAccess($0.id)
            && ($0.name.folded == n || URL(fileURLWithPath: $0.path).lastPathComponent.folded == n) }
    }

    static func json(_ obj: Any) -> String {
        // Compact: tool output is read by the model, and every byte stays in its context.
        (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }
}

/// A value behind a lock.
final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ v: Value) { value = v }
    func withLock<R>(_ body: (inout Value) -> R) -> R { lock.withLock { body(&value) } }
}

/// MCP tool definitions served to agents (depends on whether the caller may delegate).
enum AgentTools {
    static func definitions(canDelegate: Bool) -> [[String: Any]] {
        func tool(_ name: String, _ desc: String, _ props: [String: Any], _ required: [String]) -> [String: Any] {
            ["name": name, "description": desc,
             "inputSchema": ["type": "object", "properties": props, "required": required, "additionalProperties": false]]
        }
        let str: (String) -> [String: Any] = { ["type": "string", "description": $0] }
        var tools = [tool("project_notes", "Search the project's shared notes (facts other agents and the user saved: where tasks / docs / Sheets / Drive folders live, IDs, URLs, decisions). Use it when the README doesn't answer something. Without a query: the newest notes.",
                          ["query": str("Keywords, e.g. \"sheet drive anuncios\". Notes matching more of them come first."),
                           "project": str("Project name; default: your project.")], []),
                     tool("save_project_note", "Save one durable fact about this project for every agent that works on it: where tasks / docs live (Notion page or database links and IDs), site URLs, MCP server names, conventions, decisions. Not a log of what you did or changed. No secrets.",
                          ["note": str("The fact, self-contained, with links / IDs."),
                           "replaces": str("Text of the existing note this one corrects (copied from project_notes): it's taken out."),
                           "project": str("Project name; default: your project (required for coordinators working outside projects).")], ["note"]),
                     tool("record_decision", "Record one decision you took on your own instead of asking (an ambiguity you resolved, an option you chose, an assumption you built on). The user reads them in the request's delivery. Not a log of work done. No secrets.",
                          ["decision": str("What you decided, self-contained, one or two sentences."),
                           "why": str("Why, and what the alternative was.")], ["decision"]),
                     tool("delivery_status", "This request's acceptance criteria, findings (problems agents passed to each other) and automatic cycle, as ProjectN keeps them.", [:], []),
                     tool("criteria_set", "Set this request's acceptance criteria before doing the work: 1–8 observable results, each with how it is checked. Another agent checks them later. Can be refined until one is checked.",
                          ["criteria": ["type": "array", "description": "The criteria.",
                                        "items": ["type": "object", "additionalProperties": false, "required": ["text", "check"],
                                                  "properties": ["id": str("Optional id (default C1, C2…)."),
                                                                 "text": str("What must hold, observable (not a task)."),
                                                                 "check": str("Exactly how it is checked: command, test, page and viewport, file.")]]]],
                          ["criteria"]),
                     tool("criterion_update", "Record whether a criterion is met, with evidence. Only for agents checking the work, not the one who did it.",
                          ["id": str("Criterion id, e.g. C3."), "status": ["type": "string", "enum": ["met", "unmet"]],
                           "evidence": str("The command / test output / file / screenshot path that shows it.")], ["id", "status", "evidence"]),
                     tool("finding_open", "Report a problem so the agent fixing the work gets it (ProjectN routes it). Anchor it precisely.",
                          ["text": str("What fails and what was expected."),
                           "anchor": str("Where: `file:line`, `page: <selector> · <width×height> · <screenshot path>`, `document: <file> · <page/sheet/cell>` or `criterion Cn`."),
                           "severity": str("Optional, e.g. P1 (worst) … P3."),
                           "id": str("Optional id from a report (e.g. B20); default P1, P2…")], ["text", "anchor"]),
                     tool("finding_update", "Move a finding on: `fixed` (you fixed it: give the commit), `needs_decision` (it can't be solved in the work — the criterion is wrong or it's the user's call: note what to decide), `closed` or `reopened` (you checked someone else's fix or decided it: give a note with the evidence).",
                          ["id": str("Finding id."), "status": ["type": "string", "enum": ["fixed", "needs_decision", "closed", "reopened"]],
                           "commit": str("Commit hash with the fix (for fixed)."), "note": str("What you ran / saw.")], ["id", "status"]),
                     tool("review_lists", "The project's review lists (what to check when certain files change) that apply to this request's changes, or to the paths you give.",
                          ["paths": ["type": "array", "items": ["type": "string"], "description": "Changed files (relative); default: what changed in this request's worktrees."]], []),
                     tool("ask", "Ask whoever gave you this task (the coordinating agent or the user) a question you can't resolve yourself. Returns immediately: then end your turn with one short line. The answer arrives as your next message in this session.",
                          ["question": str("Self-contained. One line of context, then the question(s) as a numbered list (1., 2.…); put choices under each as `- a) …`, `- b) …`.")], ["question"])]
        guard canDelegate else { return tools }
        tools += [
            tool("project_info", "A project's README excerpt, shared project notes and live tasks: use it to pick the right project and give delegated agents the right context.",
                 ["project": str("Project name.")], ["project"]),
            tool("list_agents", "List the agents you can delegate to (role, runtime, access, projects, MCP servers, CLI tools) and what each is working on right now, including tasks stopped waiting for the user's approval or answer.", [:], []),
            tool("delegate_task", "Start a task for another agent. Returns its task_id; its result is sent to you as a new message when it finishes.",
                 ["agent": str("Agent name from list_agents."),
                  "instruction": str("What to do, including what done means."),
                  "context": str("Everything the agent needs that it can't see (it doesn't see your conversation): the goal in the user's words, where the inputs live — e.g. Notion task database / pages with links and IDs, site URLs, files —, what's known or decided, constraints, who to ask."),
                  "project": str("Project name (required when you work outside the projects); default: your project."),
                  "parallel": ["type": "boolean", "description": "Independent of what this agent is already doing in the project: start now, in its own copy of the project if needed."],
                  "continue_task": str("task_id of an earlier task of this agent to correct or continue (same session and copy)."),
                  "cli": ["type": "string", "enum": ["claude", "codex", "cursor"], "description": "Run this task on another CLI. Default: the agent's."],
                  "model": str("Model for this task. Default: the agent's."),
                  "effort": str("Reasoning effort for this task. Default: the agent's."),
                  "depends_on": ["type": "array", "items": ["type": "string"], "description": "task_ids that must complete first."]],
                 ["agent", "instruction", "context"]),
            tool("wait_for_tasks", "Wait (up to 90 s per call) until your delegated tasks finish or one of your agents needs an approval / answer from you. Only for work about to finish: for anything longer end your turn instead (results and requests are sent to you as new messages).",
                 ["task_ids": ["type": "array", "items": ["type": "string"], "description": "Default: all your delegated tasks."],
                  "timeout_seconds": ["type": "number", "description": "Max wait (5–90, default 90)."]], []),
            tool("get_task", "Status, result and anything blocking one of your delegated tasks (also ones from earlier turns; list_agents shows their ids).", ["task_id": str("The task_id.")], ["task_id"]),
            tool("message_task", "Ask one of your running delegated tasks a quick question (e.g. progress, where a file is). It is typed into the agent's live session, mid-task. Never use it to add, change or redo work: that stretches the running task past its time limit and its report is lost. For new or changed instructions call delegate_task for the same agent and project instead — it starts right after the current task, in the same session, with its own result and time limit (cancel_task first if the current work is now wrong).",
                 ["task_id": str("The task_id."), "message": str("The message.")], ["task_id", "message"]),
            tool("answer_request", "Decide an approval or answer a question from one of your agents. Use escalate to pass it to the user.",
                 ["request_id": str("From wait_for_tasks."),
                  "decision": ["type": "string", "enum": ["approve", "deny", "answer", "escalate"]],
                  "text": str("Answer text (for questions) or a short reason.")], ["request_id", "decision"]),
            tool("request_review", "Have another agent review a task's result (runs after it finishes).",
                 ["task_id": str("Task to review."), "reviewer_agent": str("Reviewer agent name."), "instruction": str("What to check.")],
                 ["task_id", "reviewer_agent"]),
            tool("cancel_task", "Cancel one of your delegated tasks.", ["task_id": str("The task_id.")], ["task_id"]),
            tool("start_cycle", "Hand this request to ProjectN's automatic cycle: open findings go to the fixer, fixed ones to the tester, then the verifier checks the criteria; repeats until every criterion is met or the rounds run out. Then you get one message with the outcome. End your turn after starting it.",
                 ["fixer": str("Agent that fixes (e.g. the developer)."), "verifier": str("Agent that checks the criteria (not the fixer)."),
                  "tester": str("Optional agent that retests fixed findings (default: the verifier)."),
                  "project": str("Project name (required when you work outside the projects)."),
                  "max_rounds": ["type": "integer", "description": "Fix rounds before it stops and reports (1–5, default 3)."]],
                 ["fixer", "verifier"]),
            tool("ship_pr", "Hand this request's pull request to an agent until it's ready to merge: ProjectN reads it every 2 min and gives the agent a task whenever checks fail, it conflicts with the base or reviewers comment (it may push to that PR's branch without asking). You get a message when it's ready, merged, closed or stuck. Merging is the user's.",
                 ["pr": str("PR number or URL."), "agent": str("Agent that fixes it (e.g. the developer)."),
                  "project": str("Project name (required when you work outside the projects)."),
                  "max_fixes": ["type": "integer", "description": "Fix tasks before it stops and reports (1–10, default 5)."]],
                 ["pr", "agent"]),
            tool("stop_ship", "Stop taking this request's pull request to merge.", ["reason": str("Why.")], []),
            tool("criterion_amend", "Reword an acceptance criterion when the right solution turned out different from what it says (e.g. the fix moved to another migration). It goes back to pending and the old wording is kept; findings anchored only to it are closed. Ask the user first if it changes what they asked for.",
                 ["id": str("Criterion id, e.g. C5."), "text": str("New wording."), "check": str("New way to check it."),
                  "reason": str("Why it changes.")], ["id", "reason"]),
            tool("create_project", "Create a new, empty project (folder + README) in the user's projects folder. Use it only when the work needs a project that doesn't exist yet.",
                 ["name": str("Project name; becomes the folder name (letters, numbers, spaces, - _ .)."),
                  "description": str("One or two sentences for the README.")], ["name"]),
        ]
        return tools
    }
}

/// A Claude Code MCP server as listed in the agent editor.
struct ClaudeMCPEntry: Identifiable, Hashable {
    /// Pseudo-server for Claude in Chrome (not an `mcpServers` entry: turned off with `--no-chrome`).
    static let chromeName = "claude-in-chrome"
    var id: String { name }
    var name: String
    var summary: String
    /// Projects it belongs to; empty = yours, in every project.
    var scope: [String]
    /// Set up only in Codex (~/.codex/config.toml): Codex agents only.
    var codexOnly = false
    var scopeLabel: String {
        name == Self.chromeName ? "Claude Code" : codexOnly ? "Codex" : scope.isEmpty ? "All projects" : scope.joined(separator: ", ")
    }
}

/// Claude Code asks "Is this a project you trust?" the first time it opens a folder. An agent's session can't
/// answer it (nobody watches the terminal; the stall watch's Esc quits Claude Code), so ProjectN accepts it for
/// the agent's project folder before launch, as you would by hand — the folder is one you added to ProjectN.
enum ClaudeTrust {
    /// The `.claude.json` Claude Code reads for this settings' config dir.
    static func configFile(_ settings: AppSettings) -> URL {
        if settings.isolateClaudeConfig { return AppHome.claudeConfigDir.appendingPathComponent(".claude.json") }
        if let dir = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: (dir as NSString).expandingTildeInPath).appendingPathComponent(".claude.json")
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json")
    }

    /// Marks `path` trusted. Returns true when it changed the file.
    @discardableResult
    static func accept(path: String, settings: AppSettings) -> Bool {
        accept(path: path, file: configFile(settings))
    }

    @discardableResult
    static func accept(path: String, file: URL) -> Bool {
        let key = (path as NSString).standardizingPath
        var json: [String: Any] = [:]
        if let data = try? Data(contentsOf: file) {
            // Never overwrite a file we can't read back (Claude Code keeps your login state there).
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            json = obj
        }
        var projects = json["projects"] as? [String: Any] ?? [:]
        var entry = projects[key] as? [String: Any] ?? [:]
        if entry["hasTrustDialogAccepted"] as? Bool == true { return false }
        entry["hasTrustDialogAccepted"] = true
        projects[key] = entry
        json["projects"] = projects
        guard let out = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .withoutEscapingSlashes]) else { return false }
        let perms = (try? FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions]) as? NSNumber
        do { try out.write(to: file, options: .atomic) } catch { return false }
        try? FileManager.default.setAttributes([.posixPermissions: perms ?? 0o600], ofItemAtPath: file.path)
        AuditLog.record("claude.folder_trusted", ["path": key])
        return true
    }
}

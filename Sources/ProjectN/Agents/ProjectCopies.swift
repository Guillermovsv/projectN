import Darwin
import Foundation

/// A task's own copy of a project: a git worktree with its own branch, so one agent can do several independent tasks
/// in the same project at once. Lives in `<project>/.worktrees/` (kept out of git through the repo's local exclude).
enum ProjectCopy {
    struct Place: Equatable { var path: String; var branch: String }
    struct Failure: Error { var message: String }

    static func possible(_ project: String) -> Bool {
        FileManager.default.fileExists(atPath: (project as NSString).appendingPathComponent(".git"))
    }

    /// Creates the copy from the project's current commit (or again, from `branch`, when its folder was removed).
    static func create(project: String, agent: String, task: UUID, existing: Place? = nil) async -> Result<Place, Failure> {
        // Hooks could run anything (installs, prompts) and hang the start of the task.
        let git = { (args: [String]) in await AgentHarness.runGit(["-c", "core.hooksPath=/dev/null"] + args, in: project) }
        guard await git(["rev-parse", "--verify", "-q", "HEAD"]).0 else { return .failure(Failure(message: "the project has no commits yet")) }
        await exclude(project: project)
        _ = await git(["worktree", "prune"])
        let name = "\(slug(agent))-\(task.uuidString.prefix(6).lowercased())"
        let place = existing ?? Place(path: (project as NSString).appendingPathComponent(".worktrees/\(name)"), branch: "agente/\(name)")
        let known = await git(["show-ref", "--verify", "-q", "refs/heads/\(place.branch)"]).0
        let (ok, out) = await git(["worktree", "add", "-q"] + (known ? [place.path, place.branch] : ["-b", place.branch, place.path, "HEAD"]))
        guard ok else { return .failure(Failure(message: out.isEmpty ? "git worktree add failed" : String(out.suffix(300)))) }
        await Task.detached(priority: .userInitiated) { cloneUntracked(from: project, to: place.path) }.value
        return .success(place)
    }

    /// Removes a copy whose work is already in the project's branch and that has nothing uncommitted. Never forced.
    static func removeIfMerged(project: String, place: Place) async -> Bool {
        let (clean, changes) = await AgentHarness.runGit(["status", "--porcelain"], in: place.path)
        guard clean, changes.isEmpty,
              await AgentHarness.runGit(["merge-base", "--is-ancestor", place.branch, "HEAD"], in: project).0,
              await AgentHarness.runGit(["worktree", "remove", place.path], in: project).0 else { return false }
        _ = await AgentHarness.runGit(["branch", "-d", place.branch], in: project)
        return true
    }

    /// What git doesn't track but the project needs to run. `clonefile` shares the disk blocks (APFS): copying a
    /// node_modules takes no extra space and no reinstall.
    private static func cloneUntracked(from project: String, to copy: String) {
        let fm = FileManager.default
        let heavy: Set<String> = ["node_modules", "vendor", "Pods"]
        func clone(in folder: String) {
            let source = (project as NSString).appendingPathComponent(folder)
            let target = (copy as NSString).appendingPathComponent(folder)
            guard fm.fileExists(atPath: target) else { return }
            for name in (try? fm.contentsOfDirectory(atPath: source)) ?? [] where heavy.contains(name) || name == ".env" || name.hasPrefix(".env.") {
                let to = (target as NSString).appendingPathComponent(name)
                if !fm.fileExists(atPath: to) { _ = clonefile((source as NSString).appendingPathComponent(name), to, 0) }
            }
        }
        clone(in: "")
        // Monorepos keep them one level down (frontend/node_modules).
        for name in (try? fm.contentsOfDirectory(atPath: copy)) ?? [] where !name.hasPrefix(".") && !heavy.contains(name) {
            var dir: ObjCBool = false
            if fm.fileExists(atPath: (copy as NSString).appendingPathComponent(name), isDirectory: &dir), dir.boolValue { clone(in: name) }
        }
    }

    private static func exclude(project: String) async {
        let (ok, dir) = await AgentHarness.runGit(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: project)
        guard ok else { return }
        let url = URL(fileURLWithPath: dir).appendingPathComponent("info/exclude")
        let current = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        guard !current.contains("/.worktrees/") else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? (current + (current.isEmpty || current.hasSuffix("\n") ? "" : "\n") + "/.worktrees/\n").write(to: url, atomically: true, encoding: .utf8)
    }

    static func slug(_ name: String) -> String {
        let s = name.folded.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" }
        return String(String(s).split(separator: "-").joined(separator: "-").prefix(24))
    }
}

/// How short the Mac is on memory, as macOS reports it.
enum MemoryPressure {
    /// 1 normal, 2 warning, 4 critical.
    static var level: Int {
        var v: Int32 = 1
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("kern.memorystatus_vm_pressure_level", &v, &size, nil, 0) == 0 ? Int(v) : 1
    }
    static var isHigh: Bool { level >= 2 }
}

extension AgentHarness {
    // MARK: Copies

    /// The next free copy number for this task's agent in its project; nil = it has to wait.
    func freeCopy(for t: AgentTask, profile: AgentProfile) -> Int? {
        guard profile.copiesPerProject > 1, t.projectID != Store.coordinationProjectID,
              let project = store?.project(t.projectID), ProjectCopy.possible(project.path),
              !memoryIsShort() else { return nil }
        let used = Set(tasks.filter { $0.agentID == t.agentID && $0.projectID == t.projectID && !$0.status.isFinished }.compactMap(\.copy))
        return (2...profile.copiesPerProject).first { !used.contains($0) }
    }

    /// Creates the task's copy off the main thread, then lets it start. If it can't be made, the task simply waits
    /// for the project to be free, as any other.
    func prepareCopy(_ id: UUID, number: Int) {
        guard preparingCopies[id] == nil, let t = task(id), let project = store?.project(t.projectID) else { return }
        preparingCopies[id] = Date()
        update(id) { $0.copy = number }
        let existing = t.worktree.flatMap { w in t.branch.map { ProjectCopy.Place(path: w, branch: $0) } }
        Task { [weak self] in
            let result = await ProjectCopy.create(project: project.path, agent: t.agentName, task: id, existing: existing)
            guard let self else { return }
            let waiting = self.preparingCopies.removeValue(forKey: id) != nil && self.task(id)?.status == .queued
            switch result {
            case .success(let place) where waiting:
                self.update(id) { $0.worktree = place.path; $0.branch = place.branch }
                if let now = self.task(id) {
                    self.mutateDelivery(Delivery.key(now)) { r in if !r.worktrees.contains(place.path) { r.worktrees.append(place.path) } }
                }
                AuditLog.record("copy.created", ["task": id.uuidString, "agent": t.agentName, "path": place.path, "branch": place.branch])
            case .success(let place):
                _ = await ProjectCopy.removeIfMerged(project: project.path, place: place)   // cancelled meanwhile
            case .failure(let e):
                if waiting { self.dropCopy(id, why: e.message) }
            }
            self.pump()
        }
    }

    private func dropCopy(_ id: UUID, why: String) {
        update(id) {
            $0.copy = nil; $0.worktree = nil; $0.branch = nil; $0.parallel = nil
            $0.notes.append("Couldn't make a separate copy of the project (\(why)); it works in the project itself, when it's free.")
        }
        AuditLog.record("copy.failed", ["task": id.uuidString, "error": why])
    }

    /// A copy that takes too long to make doesn't hold its task back.
    func expireCopyPreparations(now: Date = Date()) {
        for (id, since) in preparingCopies where now.timeIntervalSince(since) > 120 {
            preparingCopies.removeValue(forKey: id)
            if task(id)?.status == .queued { dropCopy(id, why: "it took too long") }
        }
    }

    /// Copies already merged, with nothing uncommitted and nobody in them, are removed.
    func tidyCopies(now: Date = Date()) {
        var seen = Set<String>()
        for t in tasks.reversed() {
            guard let path = t.worktree, let branch = t.branch, seen.insert(path).inserted, t.status.isFinished,
                  now.timeIntervalSince(t.finishedAt ?? now) > 3600, FileManager.default.fileExists(atPath: path),
                  !tasks.contains(where: { $0.worktree == path && !$0.status.isFinished }),
                  !tasks.contains(where: { $0.worktree == path && $0.paneID.flatMap { store?.runtimes[$0] }?.isRunning == true }),
                  let project = store?.project(t.projectID) else { continue }
            let key = Delivery.key(t), agent = t.agentName
            Task { [weak self] in
                guard await ProjectCopy.removeIfMerged(project: project.path, place: .init(path: path, branch: branch)) else { return }
                self?.mutateDelivery(key) { $0.worktrees.removeAll { $0 == path } }
                AuditLog.record("copy.removed", ["agent": agent, "path": path, "why": "merged"])
            }
        }
    }

    // MARK: Starting over

    /// Puts an unfinished task back in the queue with a new session: same task, so whoever waits for it (its
    /// coordinator, dependent tasks, a delivery's cycle) keeps waiting for the same thing. At most twice.
    @discardableResult
    func restart(_ id: UUID, why: String, runtime: AgentRuntime? = nil, model: String? = nil) -> Bool {
        guard let t = task(id), t.status.isActive, (t.restarts ?? 0) < 2 else { return false }
        for r in requests where r.taskID == id && r.isPending { closeRequest(r.id, status: .expired, by: "ProjectN (task restarted)") }
        if let pane = t.paneID, let wid = t.workspaceID { store?.closePane(pane, in: wid) }
        forgetRun(id)
        revokeToken(for: id)
        update(id) {
            if let runtime { $0.runtime = runtime; $0.effort = nil }
            if let model { $0.model = model }
            $0.restarts = ($0.restarts ?? 0) + 1
            $0.status = .queued
            $0.startedAt = nil; $0.paneID = nil; $0.workspaceID = nil; $0.sessionID = nil
            $0.resumedFromTaskID = nil; $0.continuedSession = nil; $0.transcriptOffset = 0
            $0.awaitingAnswer = nil; $0.lastApprovalNotice = nil; $0.result = nil
        }
        AuditLog.record("task.restarted", ["task": id.uuidString, "agent": t.agentName, "why": why, "cli": (runtime ?? t.runtime).label])
        if let now = task(id) { emitEvent(now, .restarted(why)) }
        pump()
        return true
    }

    /// The CLI reached the account's usage limit: the task goes on with the agent's other CLI, if it has one.
    func switchCLI(_ id: UUID) -> Bool {
        guard let t = task(id), let p = profile(t.agentID), let other = p.fallbackRuntime, other != t.runtime, (t.restarts ?? 0) == 0,
              cliProblem(adapted(p, runtime: other)) == nil else { return false }
        let model = adapted(p, runtime: other).model
        return restart(id, why: "\(t.runtime.label) llegó a su límite de uso; sigue con \(other.label)", runtime: other, model: model)
    }

    /// The agent as it runs one task: with the CLI, model and effort chosen for it.
    func adapted(_ p: AgentProfile, runtime: AgentRuntime? = nil, model: String? = nil, effort: String? = nil) -> AgentProfile {
        var out = p
        if let runtime, runtime != p.runtime {
            out.runtime = runtime
            out.provider = runtime.providers[0]
            out.effort = nil
            out.model = runtime == p.fallbackRuntime && !p.fallbackModel.isEmpty ? p.fallbackModel : defaultModel(runtime)
        }
        if let model, !model.isEmpty { out.model = model }
        if let effort, !effort.isEmpty { out.effort = effort }
        return out
    }

    func defaultModel(_ runtime: AgentRuntime) -> String {
        switch runtime {
        case .claudeCode: return "claude-sonnet-5-5"
        case .codexCLI: return store.flatMap { catalog.listing(for: .codexCLI, settings: $0.settings).models.first?.id } ?? ""
        case .cursorCLI: return "auto"
        }
    }

    /// Why this agent can't run on its CLI. Cursor runs without ProjectN's approval hook or tools.
    func cliProblem(_ p: AgentProfile) -> String? {
        guard p.runtime.isOneShot else { return nil }
        if p.canDelegate { return "\(p.runtime.label) can't coordinate other agents (it has no ProjectN tools). Use Claude Code or Codex." }
        if p.permission == .editProject, p.autonomy != .full {
            return "\(p.runtime.label) can't ask for permission, so it only edits with Full access (agent editor → Access). Or make the agent read-only."
        }
        if p.permission == .editProject, !p.workZone.isEmpty { return "\(p.runtime.label) can't be kept to a work zone." }
        return nil
    }
}

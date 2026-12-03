import Foundation

/// One message per request that says who is doing what, edited as it changes: following several agents doesn't mean a
/// new message (and a notification) for every step. What needs you — approvals, questions, errors, the answer — is
/// still posted on its own.
struct SlackStatusBoard {
    var channel: String
    var bot: String
    var ts: String?
    /// What's on screen now.
    var shown = ""
    var posting = false
    var scheduled = false
    var touched = Date()

    /// The message's text for one request's tasks.
    @MainActor static func text(_ tasks: [AgentTask], progress: [UUID: String] = [:], limit: Int = 8) -> String {
        guard let first = tasks.first else { return "" }
        let delegated = tasks.filter { $0.origin.kind == .agent && $0.origin.automatic != true || $0.cycleStep != nil }
        // Nobody delegated: the agent itself, in its latest turn.
        let rows = delegated.isEmpty ? tasks.suffix(1) : delegated.suffix(limit)
        // "#1" only when there's a copy to tell it from.
        let split = Set(rows.filter { $0.copy != nil }.map(\.agentID))
        var projects: [String] = []
        for t in rows where !projects.contains(t.projectName) && t.projectID != Store.coordinationProjectID { projects.append(t.projectName) }
        let title = SlackConnector.firstLine(first.instruction)
        var lines = ["*\(title)*" + (projects.count == 1 ? " · \(projects[0])" : "")]
        if delegated.count > limit { lines.append("_(\(delegated.count - limit) anteriores)_") }
        for t in rows {
            let name = t.copy == nil && split.contains(t.agentID) ? "\(t.agentName) #1" : t.displayName
            let place = projects.count > 1 ? " (\(t.projectName))" : ""
            lines.append("\(icon(t)) *\(name)*\(place): \(state(t, progress: progress[t.id]))")
        }
        return lines.joined(separator: "\n")
    }

    private static func icon(_ t: AgentTask) -> String {
        switch t.status {
        case .queued: return "⏳"
        case .starting, .running: return "🔄"
        case .needsApproval: return "🔐"
        case .waitingForUser: return "❓"
        case .completed: return "✅"
        case .cancelled: return "⏹"
        case .failed, .timedOut, .interrupted: return "❌"
        }
    }

    @MainActor private static func state(_ t: AgentTask, progress: String?) -> String {
        let what = PromptComposer.oneLine(SlackConnector.firstLine(t.instruction), 100)
        switch t.status {
        case .queued: return "en espera — \(what)"
        case .starting, .running:
            let since = t.startedAt.map { " _(desde las \(AgentHarness.clock($0)))_" } ?? ""
            return (progress.map { PromptComposer.oneLine(SlackRouter.toSlack($0), 160) } ?? what) + since
        case .needsApproval: return "espera tu aprobación"
        case .waitingForUser: return "espera tu respuesta"
        case .completed: return "terminado — \(what)"
        case .cancelled: return "cancelado"
        case .failed: return "falló"
        case .timedOut: return "se pasó del tiempo"
        case .interrupted: return "interrumpido"
        }
    }
}

extension SlackConnector {
    /// Something moved in this task's request. `open`: post the message if there isn't one yet.
    func refreshBoard(_ t: AgentTask, open: Bool = false) {
        guard settings.notifyOnStart, t.origin.kind == .slack || t.origin.kind == .agent,
              let channel = t.origin.slackChannel, t.origin.slackThreadTS != nil else { return }
        let key = Delivery.key(t)
        if boards[key] == nil {
            guard open, t.origin.automatic != true else { return }
            boards[key] = SlackStatusBoard(channel: channel, bot: botKey(for: t))
            // The ones nobody looks at any more.
            for old in boards.sorted(by: { $0.value.touched > $1.value.touched }).dropFirst(40) { boards.removeValue(forKey: old.key) }
        }
        guard boards[key]?.scheduled == false else { return }
        boards[key]?.scheduled = true
        // Slack allows about one edit per second in a conversation; steps that come together go in one.
        DispatchQueue.main.asyncAfter(deadline: .now() + (boards[key]?.ts == nil ? 0.05 : boardInterval)) { [weak self] in
            self?.drawBoard(key, thread: t.origin.slackThreadTS, agent: t.agentID)
        }
    }

    private func drawBoard(_ key: UUID, thread: String?, agent: UUID) {
        guard var b = boards[key], let harness else { return }
        b.scheduled = false
        let tasks = harness.tasks.filter { Delivery.key($0) == key }
        let text = SlackStatusBoard.text(tasks, progress: boardProgress)
        if b.posting { b.scheduled = false; boards[key] = b; return }   // drawn again once it's posted
        guard !text.isEmpty, text != b.shown else { boards[key] = b; return }
        b.shown = text
        b.touched = Date()
        b.posting = true
        boards[key] = b
        for t in tasks where t.status.isFinished { boardProgress.removeValue(forKey: t.id) }
        Task { [weak self] in
            guard let self else { return }
            if let ts = b.ts {
                await self.update(b.channel, ts, text, bot: b.bot)
            } else {
                let ts = await self.send(b.channel, thread, text, bot: b.bot, as: tasks.first?.agentID ?? agent)
                self.boards[key]?.ts = ts
            }
            self.boards[key]?.posting = false
            // It moved while this was on its way.
            if let t = harness.tasks.last(where: { Delivery.key($0) == key }), self.boards[key]?.ts != nil,
               SlackStatusBoard.text(harness.tasks.filter { Delivery.key($0) == key }, progress: self.boardProgress) != text {
                self.refreshBoard(t)
            }
        }
    }
}

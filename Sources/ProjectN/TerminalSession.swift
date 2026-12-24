import AppKit
import SwiftTerm
import os

/// Only SwiftTerm's nonisolated, lock-protected copying APIs are exposed across
/// queues. AppKit view mutation remains on MainActor.
private struct TerminalScreenReader: @unchecked Sendable {
    let view: LocalProcessTerminalView

    /// The bottom `count` rows of the *live* screen. Not the viewport: when the user scrolls up into history,
    /// the viewport shows old output — an already-answered prompt would read as a new one (a false
    /// "needs input" sound, an auto answer sent to the wrong frame) and the real prompt would be missed.
    func tail(_ count: Int) -> [String] {
        guard let snap = view.terminalContentSnapshot(region: .history(maximumScrollbackRows: -1)) else { return [] }
        return snap.rows.suffix(count).map(\.text)
    }

    func inputBox() -> TerminalSession.InputBox {
        guard let snap = view.terminalContentSnapshot(region: .history(maximumScrollbackRows: -1)) else { return .hidden }
        // In a new session Claude draws at the top of the pane: skip the unused rows below it.
        let end = snap.rows.lastIndex { !$0.text.allSatisfy { $0.isWhitespace || $0 == "\0" } } ?? -1
        let rows = Array(snap.rows.prefix(end + 1).suffix(24))
        return TerminalSession.inputBox(rows: rows.map(\.text)) { i in
            var text = "", afterGlyph = false
            for cell in rows[i].cells {
                if !afterGlyph { if cell.text == "❯" || cell.text == ">" { afterGlyph = true }; continue }
                let style = cell.attribute.style
                if style.contains(.dim) || style.contains(.inverse) || style.contains(.invisible) { continue }
                if TerminalSession.isGray(cell.attribute.fg) { continue }
                // Cells nothing was drawn in hold a NUL, not a space: counted as text, an empty box looked like a draft.
                text += cell.text.isEmpty || cell.text == "\0" ? " " : cell.text
            }
            return text
        }
    }
}

/// A live terminal (pty + view). Kept alive by the Store while you move in and out of workspaces.
@MainActor
final class TerminalSession: NSObject, ObservableObject, LocalProcessTerminalViewDelegate {
    enum Status: Equatable {
        case running
        case exited(Int32?)
    }

    let id: UUID
    let view: LocalProcessTerminalView
    @Published private(set) var status: Status = .running
    @Published private(set) var currentDirectory: String?

    /// Set from SwiftTerm's I/O thread whenever new output arrives; lets screen scans skip idle panes.
    private let outputDirty = OSAllocatedUnfairLock(initialState: true)
    /// Last time the process wrote anything (I/O thread); idle-sleep reads it.
    private let lastOutputLock = OSAllocatedUnfairLock(initialState: Date())
    var lastOutputAt: Date { lastOutputLock.withLock { $0 } }
    private var cachedScreen: [String]?
    /// Latest output time the cached screen is known to include (taken when its read was dispatched).
    private var cachedScreenOutputAt = Date.distantPast
    private var screenReadInFlight = false
    /// Bumped whenever a fresh screen read lands. Activity and Auto answers are pure functions of the screen, so
    /// they're only worked out again for a new one (the activity timer asks every second, Auto every 0.35 s).
    private var screenGeneration = 0
    private var activityGeneration = -1
    private var decisionGeneration = -1
    private var cachedDecision: AutoResponder.Decision?
    private let screenQueue = DispatchQueue(label: "dev.projectn.screen", qos: .utility)
    private var terminated = false
    /// Only the bottom of the screen matters to the prompt/working heuristics.
    private static let scanRows = 30

    /// SwiftTerm's copied-text API is thread-safe, but can wait behind a large output
    /// batch. Never take that lock on the UI thread. Allow only one read per pane.
    private func screenTail(requireCurrent: Bool = false) -> [String]? {
        if !screenReadInFlight {
            let dirty = outputDirty.withLock { d -> Bool in let v = d; d = false; return v }
            if dirty {
                screenReadInFlight = true
                let outputAt = lastOutputAt
                let reader = TerminalScreenReader(view: view)
                let scanRows = Self.scanRows
                screenQueue.async { [weak self] in
                    let screen = reader.tail(scanRows)
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        self.cachedScreen = screen
                        self.cachedScreenOutputAt = outputAt
                        self.screenGeneration &+= 1
                        self.screenReadInFlight = false
                        self.considerAutoAnswer(screen)
                    }
                }
            }
        }
        // Auto mode must never act on a previous frame while a newer one is pending.
        if requireCurrent && screenReadInFlight { return nil }
        return cachedScreen
    }
    let commandLine: String
    var onExit: ((Int32?) -> Void)?

    // MARK: Activity (for the Activity dashboard / yellow highlights)
    enum Activity: Equatable {
        case working
        case idle
        case needsInput(String)
        case exited
    }
    @Published private(set) var activity: Activity = .idle

    var needsInput: Bool { if case .needsInput = activity { return true }; return false }

    /// What the question on screen is about: the text right above it (the command to run, the file to edit).
    var promptContext: String? {
        guard case .needsInput(let question) = activity, let screen = cachedScreen else { return nil }
        return Self.promptContext(screen, question: question)
    }

    nonisolated static func promptContext(_ screen: [String], question: String) -> String? {
        let frame = CharacterSet(charactersIn: "│┃║╭╮╰╯─━═ ").union(.whitespaces)
        let lines = screen.map { $0.trimmingCharacters(in: frame) }
        guard let at = lines.lastIndex(where: { !$0.isEmpty && ($0.contains(question) || question.contains($0)) }) else { return nil }
        // The paragraph above the question.
        let above = lines[..<at].reversed().drop { $0.isEmpty }.prefix { !$0.isEmpty }.reversed().joined(separator: " ")
        return above.isEmpty ? nil : above
    }

    /// Re-reads the screen; publishes only when the state changes. Returns true on change.
    @discardableResult
    func refreshActivity() -> Bool {
        let new: Activity
        if !isRunning {
            new = .exited
        } else {
            guard let screen = screenTail() else { return false }
            // Same screen as last time: same answer.
            guard activityGeneration != screenGeneration else { return false }
            activityGeneration = screenGeneration
            if let q = AutoResponder.pendingPrompt(screen: screen) {
                new = .needsInput(q)
            } else if AutoResponder.isWorking(screen: screen) {
                new = .working
            } else {
                new = .idle
            }
        }
        guard new != activity else { return false }
        activity = new
        return true
    }

    // MARK: Auto mode → Complete
    @Published private(set) var autoComplete = false
    @Published private(set) var autoAnswerCount = 0
    /// Last auto answer, shown briefly in the session header.
    @Published private(set) var lastAutoAnswer: (label: String, at: Date)?
    private var autoTimer: Timer?
    private var pendingFingerprint: String?
    private var pendingSince = Date.distantPast
    private var answeredFingerprint: String?
    /// When the last key of the previous answer went out.
    private var answeredAt = Date.distantPast

    /// Whether the prompt on screen is the one already answered. Consecutive prompts often look identical (two
    /// edits to the same file, the same command twice, Codex's repeated "Allow" for one tool), and the frame
    /// between them is usually too short for a scan to see. So a matching prompt counts as new once the screen
    /// shows output the agent drew after receiving the answer (it always redraws when it takes one).
    private func isAlreadyAnswered(_ fingerprint: String) -> Bool {
        guard fingerprint == answeredFingerprint else { return false }
        let redrawn = cachedScreenOutputAt > answeredAt.addingTimeInterval(0.2)
            && Date().timeIntervalSince(answeredAt) >= 1.0
        if redrawn { answeredFingerprint = nil }
        return !redrawn
    }

    private func recordAnswer(_ d: AutoResponder.Decision) {
        answeredFingerprint = d.fingerprint
        answeredAt = Date().addingTimeInterval(0.06 * Double(max(0, d.keys.count - 1)))
        lastAutoAnswer = (d.label, Date())
        sendKeys(d.keys)
    }

    let startedAt = Date()
    static var background: NSColor { AppTheme.current.termBackground }

    init(id: UUID, plan: Launcher.Plan, fontSize: Double, restoredText: String? = nil, waitFor: [pid_t] = []) {
        self.id = id
        self.commandLine = plan.commandLine
        view = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 500),
                                        font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular),
                                        options: TerminalOptions())
        super.init()
        view.autoresizingMask = [.width, .height]
        applyTheme(AppTheme.current)
        view.optionAsMetaKey = true
        view.processDelegate = self
        view.setProcessOutputHandler { [outputDirty, lastOutputLock] in
            outputDirty.withLock { $0 = true }
            lastOutputLock.withLock { $0 = Date() }
        }
        if let restoredText, !restoredText.isEmpty {
            // Previous output, dimmed, followed by a separator; the new shell starts below it.
            let body = restoredText.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
            view.feed(text: "\u{1b}[2m" + body + "\u{1b}[0m\r\n\u{1b}[2m──── restored · \(Self.stamp()) ────\u{1b}[0m\r\n")
        }
        let launch = { [weak self] in
            guard let self, !self.terminated else { return }
            let view = self.view
            view.startProcess(executable: plan.executable,
                              args: plan.args,
                              environment: plan.environment,
                              execName: nil,
                              currentDirectory: plan.directory)
        }
        // On a restart, wait for the previous agent to exit first: it holds its conversation's
        // writer lock, and a resume started while it's alive asks to "close the other window".
        Self.whenGone(waitFor, deadline: Date().addingTimeInterval(4), then: launch)
    }

    /// Runs `then` once every process group in `groups` has exited (or the deadline passes).
    private static func whenGone(_ groups: [pid_t], deadline: Date, then: @escaping () -> Void) {
        let alive = groups.filter { kill(-$0, 0) == 0 }
        if alive.isEmpty || Date() >= deadline { then(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { whenGone(alive, deadline: deadline, then: then) }
    }

    var isRunning: Bool { status == .running }

    /// A command (not the idle shell) holds the terminal's foreground: a build, a server, a script…
    var isRunningCommand: Bool {
        guard isRunning, !terminated, let process = view.process, process.shellPid > 0 else { return false }
        let fg = tcgetpgrp(process.childfd)
        return fg > 0 && fg != process.shellPid
    }

    /// Whether the agent is mid-turn (working, or stopped on a prompt) judged from the live screen read right now,
    /// not the cached frame the activity timer last saw. For the quit confirmation, where a stale "idle" loses work.
    var isMidTurnNow: Bool {
        guard isRunning, !terminated else { return false }
        if activity == .working || needsInput { return true }
        let screen = TerminalScreenReader(view: view).tail(Self.scanRows)
        return AutoResponder.isWorking(screen: screen) || AutoResponder.pendingPrompt(screen: screen) != nil
    }

    /// AI CLIs we recognize when they're started by hand inside a plain terminal pane.
    static let aiCLINames: Set<String> = ["claude", "codex", "cursor-agent", "gemini"]

    /// The AI CLI (claude, codex, cursor-agent, gemini) holding this terminal's foreground, if any.
    /// Looks at argv, not just the process name, because npm-installed CLIs run as `node …/gemini`.
    var foregroundAICLI: String? {
        guard isRunning, !terminated, let process = view.process, process.shellPid > 0 else { return nil }
        let fg = tcgetpgrp(process.childfd)
        guard fg > 0, fg != process.shellPid else { return nil }
        for arg in Self.arguments(of: fg).prefix(3) {
            let name = (arg as NSString).lastPathComponent
            if Self.aiCLINames.contains(name) { return name }
        }
        return nil
    }

    /// argv of a process (via KERN_PROCARGS2); empty if it can't be read.
    private static func arguments(of pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0 else { return [] }
        let argc = buf.withUnsafeBytes { Int($0.load(as: Int32.self)) }
        var i = MemoryLayout<Int32>.size
        while i < size, buf[i] != 0 { i += 1 }      // executable path
        while i < size, buf[i] == 0 { i += 1 }      // padding
        var args: [String] = []
        while i < size, args.count < argc {
            let start = i
            while i < size, buf[i] != 0 { i += 1 }
            args.append(String(decoding: buf[start..<i], as: UTF8.self))
            i += 1
        }
        return args
    }

    /// Plain text of the normal screen buffer (scrollback + screen), trimmed to the last `maxLines`.
    func scrollbackText(maxLines: Int = 3000, kind: Terminal.BufferKind = .normal) -> String {
        let data = view.getBufferAsData(kind: kind, encoding: .utf8)
        guard let text = String(data: data, encoding: .utf8) else { return "" }
        var lines = text.components(separatedBy: "\n").map { line -> String in
            var l = line
            while let c = l.last, c == " " || c == "\0" { l.removeLast() }
            return l
        }
        while let last = lines.last, last.isEmpty { lines.removeLast() }
        return lines.suffix(maxLines).joined(separator: "\n")
    }

    private static func stamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "MMM d, HH:mm"
        return f.string(from: Date())
    }

    func setAutoComplete(_ on: Bool) {
        guard on != autoComplete else { return }
        autoComplete = on
        autoTimer?.invalidate()
        autoTimer = nil
        pendingFingerprint = nil
        answeredFingerprint = nil
        if on {
            let t = Timer(timeInterval: 0.35, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.autoScan() }
            }
            RunLoop.main.add(t, forMode: .common)
            autoTimer = t
        }
    }

    /// Reads the bottom of the screen; answers a prompt once it has been stable for two scans.
    private func autoScan() {
        guard autoComplete, isRunning else { return }
        guard let screen = screenTail(requireCurrent: true) else { return }
        considerAutoAnswer(screen)
    }

    /// Also runs when a background read completes. Continuous title/spinner output
    /// must not prevent a stable prompt from receiving its second observation.
    private func considerAutoAnswer(_ screen: [String]) {
        guard autoComplete, isRunning, !terminated, !screen.isEmpty else { return }
        // `screen` is always the latest read (generation `screenGeneration`): decide once per screen.
        if decisionGeneration != screenGeneration {
            decisionGeneration = screenGeneration
            cachedDecision = AutoResponder.decide(screen: screen)
        }
        guard let decision = cachedDecision else {
            pendingFingerprint = nil
            answeredFingerprint = nil
            return
        }
        let now = Date()
        // Already answered this prompt: never answer it twice (it may just be left over in the scrollback).
        if isAlreadyAnswered(decision.fingerprint) { return }
        // Require the same prompt on two consecutive scans so we never act on a half-drawn frame.
        if decision.fingerprint != pendingFingerprint {
            pendingFingerprint = decision.fingerprint
            pendingSince = now
            return
        }
        guard now.timeIntervalSince(pendingSince) >= 0.3 else { return }

        pendingFingerprint = nil
        autoAnswerCount += 1
        recordAnswer(decision)
    }

    /// Agent panes: answers the CLI's own permission prompt with "Yes", but only when that prompt shows one of
    /// `approved` (tool calls ProjectN's policy, an orchestrator or the user already approved). Claude Code still
    /// asks for some commands (e.g. with `$(…)`) after a hook allowed them. Returns the answer given.
    func confirmApprovedPrompt(_ approved: [String]) -> String? {
        guard isRunning, !terminated, let screen = screenTail(requireCurrent: true),
              AutoResponder.pendingPrompt(screen: screen) != nil,
              let d = AutoResponder.decide(screen: screen), !isAlreadyAnswered(d.fingerprint),
              AutoResponder.approves(d.label) else { return nil }
        let squash = { (s: String) in String(s.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) && !"│┃║╭╮╰╯─━".unicodeScalars.contains($0) }.map(Character.init)) }
        let text = squash(screen.joined())
        guard approved.contains(where: { a in let n = squash(a); return n.count >= 2 && text.contains(String(n.prefix(50))) }) else { return nil }
        autoAnswerCount += 1
        recordAnswer(d)
        return d.label
    }

    /// Answers the prompt on screen for the user (approved / denied from Slack or ProjectN): "Yes" when the
    /// prompt's default choice is a yes, Escape to refuse. Returns false if there's no prompt to answer.
    @discardableResult
    func answerPendingPrompt(approve: Bool) -> Bool {
        guard isRunning, !terminated, let screen = screenTail(), AutoResponder.pendingPrompt(screen: screen) != nil else { return false }
        if approve {
            guard let d = AutoResponder.decide(screen: screen), AutoResponder.approves(d.label) else { return false }
            recordAnswer(d)
        } else {
            lastAutoAnswer = ("No", Date())
            sendKeys(["\u{1b}"])
        }
        return true
    }

    /// Keys pressed from the pane's chat box (Return, arrows, Escape) as if typed in the terminal. When a prompt is
    /// waiting, Return/Escape answer it, so Auto · Complete won't answer it again.
    func pressFromChatBox(_ keys: [String]) {
        guard isRunning, !terminated else { return }
        if keys.last == AutoResponder.enter || keys.last == "\u{1b}", let screen = screenTail(),
           AutoResponder.pendingPrompt(screen: screen) != nil {
            noteAnswered(screen, keys: keys.count)
        }
        sendKeys(keys)
    }

    /// Your answer typed in the chat box ("2", "yes", "no"…) given to the prompt on screen with the keys that pick
    /// it. False when nothing is waiting or the text isn't an answer to it (then it's sent as a message).
    func answerFromChatBox(_ reply: String) -> Bool {
        guard isRunning, !terminated, let screen = screenTail(), AutoResponder.pendingPrompt(screen: screen) != nil,
              let keys = AutoResponder.replyKeys(reply, screen: screen) else { return false }
        noteAnswered(screen, keys: keys.count)
        sendKeys(keys)
        return true
    }

    private func noteAnswered(_ screen: [String], keys: Int) {
        guard let d = AutoResponder.decide(screen: screen) else { return }
        answeredFingerprint = d.fingerprint
        answeredAt = Date().addingTimeInterval(0.06 * Double(max(0, keys - 1)))
        pendingFingerprint = nil
    }

    /// Interrupts the agent's current turn (Escape, as you would), e.g. a turn that hung.
    func interrupt() {
        lastAutoAnswer = ("Esc", Date())
        sendKeys(["\u{1b}"])
    }

    /// Sends key presses one at a time with a short gap; TUIs (Ink, ratatui) handle that more reliably than one burst.
    private func sendKeys(_ keys: [String]) {
        for (i, k) in keys.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06 * Double(i)) { [weak self] in
                guard let self, self.isRunning else { return }
                self.view.send(txt: k)
            }
        }
    }

    /// Ends the whole job, not just the wrapper shell. The wrapper is `zsh -i`, which ignores SIGTERM,
    /// and it runs the agent in its own process group — so signalling only the shell left Claude/Codex
    /// running invisibly (still holding its session). Hang up both groups like closing a terminal
    /// window does, SIGKILL whatever is left after 3s, and return the groups so a restart can wait.
    @discardableResult
    func terminate() -> [pid_t] {
        terminated = true
        setAutoComplete(false)
        guard isRunning, let process = view.process else { return [] }
        var groups: [pid_t] = []
        let shell = process.shellPid
        if shell > 0 { groups.append(shell) }                 // the shell leads its own session/group
        let fg = tcgetpgrp(process.childfd)                    // the agent's job group
        if fg > 0, !groups.contains(fg) { groups.append(fg) }
        for g in groups { kill(-g, SIGHUP); kill(-g, SIGCONT) }
        view.terminate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            for g in groups where kill(-g, 0) == 0 { kill(-g, SIGKILL) }
        }
        return groups
    }

    func send(_ text: String) {
        view.send(txt: text)
    }

    /// Slash commands waiting to be typed, in order.
    private var slashQueue: [String] = []
    private var slashTyping = false
    /// Until when "Switch model?" on screen is the answer to a command typed here (you already chose in the menu).
    private var confirmSwitchUntil = Date.distantPast
    private var lastSwitchConfirm = Date.distantPast
    /// A change is held back: the agent asks you something, or there's a draft in its own input box.
    @Published private(set) var slashWaiting = false

    /// Types slash commands (e.g. "/model claude-opus-5-5") into the running agent, one after another. Each step
    /// follows what Claude shows instead of a fixed pause: a command is typed only into its empty input box. After a
    /// draft there, Return would send your draft with the command stuck to its end; over a question, it would answer it.
    func runSlashCommands(_ commands: [String]) {
        // Changing the same setting again replaces the waiting command ("/effort high" then "/effort low").
        for cmd in commands {
            let verb = cmd.split(separator: " ").first.map(String.init) ?? cmd
            slashQueue.removeAll { $0.split(separator: " ").first.map(String.init) == verb }
            slashQueue.append(cmd)
        }
        guard !slashTyping, !slashQueue.isEmpty else { return }
        slashTyping = true
        waitForInputBox(since: Date())
    }

    private func endSlashCommands() {
        slashQueue = []
        slashTyping = false
        if slashWaiting { slashWaiting = false }
    }

    private func waitForInputBox(since: Date) {
        readInput { [weak self] input in
            guard let self else { return }
            let waited = Date().timeIntervalSince(since)
            // A screen this doesn't recognize, with nothing being asked: type anyway after a while.
            guard input == .empty || (input == .hidden && !self.needsInput && waited > 5) else {
                if input == .confirmSwitch { self.confirmSwitch() }
                if waited > 0.8, !self.slashWaiting { self.slashWaiting = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.waitForInputBox(since: since) }
                return
            }
            if self.slashWaiting { self.slashWaiting = false }
            let cmd = self.slashQueue.removeFirst()
            self.view.send(txt: cmd)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self, self.isRunning, !self.terminated else { self?.endSlashCommands(); return }
                self.view.send(txt: "\r")
                self.confirmSwitchUntil = Date().addingTimeInterval(4)
                self.followSlashCommand(cmd, entered: Date(), calm: 0, again: false)
            }
        }
    }

    /// Done when the input box is back, empty and steady; answers "Switch model?" on the way (asked when the
    /// conversation is cached for the current model: the next command used to be typed over it and lost).
    private func followSlashCommand(_ cmd: String, entered: Date, calm: Int, again: Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.readInput { [weak self] input in
                guard let self else { return }
                let since = Date().timeIntervalSince(entered)
                var calm = input == .empty ? calm + 1 : 0
                var again = again
                switch input {
                case .confirmSwitch: self.confirmSwitch()
                // Its Return didn't register (a busy screen).
                case .draft(let text) where text == cmd && since > 1 && !again: again = true; self.view.send(txt: "\r"); calm = 0
                default: break
                }
                guard (calm >= 3 && since > 0.25) || since > 4 else {
                    self.followSlashCommand(cmd, entered: entered, calm: calm, again: again)
                    return
                }
                if self.slashQueue.isEmpty {
                    self.slashTyping = false
                    self.confirmLateSwitch()
                } else {
                    self.waitForInputBox(since: Date())
                }
            }
        }
    }

    /// With a long conversation the question can take a moment to appear.
    private func confirmLateSwitch() {
        guard !slashTyping, Date() < confirmSwitchUntil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, !self.slashTyping, Date() < self.confirmSwitchUntil else { return }
            self.readInput { [weak self] input in
                if input == .confirmSwitch { self?.confirmSwitch() }
                self?.confirmLateSwitch()
            }
        }
    }

    private func confirmSwitch() {
        guard Date() < confirmSwitchUntil, Date().timeIntervalSince(lastSwitchConfirm) > 0.5 else { return }
        lastSwitchConfirm = Date()
        view.send(txt: "\r")
    }

    /// What Claude Code's own input box shows.
    enum InputBox: Equatable {
        case empty
        /// Text you typed there, not its dim placeholder or suggested prompt.
        case draft(String)
        /// "Switch model?" (this conversation is cached for the current one) with its Yes highlighted.
        case confirmSwitch
        /// No box on screen: a question, a menu, still starting.
        case hidden
    }

    /// Reads it off the main thread (the terminal's lock can wait behind a large output batch).
    private func readInput(_ done: @escaping @MainActor (InputBox) -> Void) {
        guard isRunning, !terminated else { endSlashCommands(); return }
        let reader = TerminalScreenReader(view: view)
        screenQueue.async {
            let input = reader.inputBox()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard self.isRunning, !self.terminated else { self.endSlashCommands(); return }
                done(input)
            }
        }
    }

    /// `rows`: the bottom of the screen; `typed`: a row's text without dim, grey or inverse cells.
    nonisolated static func inputBox(rows: [String], typed: (Int) -> String) -> InputBox {
        let lines = rows.map { $0.trimmingCharacters(in: .whitespaces) }
        if lines.contains(where: { $0 == "Switch model?" || $0.contains("is cached for the current") }),
           lines.contains(where: { $0.hasPrefix("❯ 1. Yes") }) { return .confirmSwitch }
        // The input line is the last "❯" line, drawn just under a horizontal rule.
        guard let i = lines.lastIndex(where: { $0.hasPrefix("❯") || $0.hasPrefix(">") }), i > 0, lines[i - 1].contains("──") else { return .hidden }
        let text = typed(i).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? .empty : .draft(text)
    }

    /// Greys used for placeholders and suggestions (bright black, or an r≈g≈b mid grey).
    fileprivate nonisolated static func isGray(_ c: Attribute.Color) -> Bool {
        switch c {
        case .ansi256(let code): return code == 8 || (232...250).contains(code)
        case .trueColor(let r, let g, let b):
            let (lo, hi) = (min(r, g, b), max(r, g, b))
            return hi - lo < 16 && (70...180).contains(Int(hi))
        default: return false
        }
    }

    /// Types a message into the agent's input box (bracketed paste, so newlines don't submit early) and presses Return.
    /// Sent right after choosing a model or effort, it goes in once that change is applied (well under a second), so the
    /// two never mix on one line. A change that's being held back doesn't hold the message.
    func submit(_ text: String) {
        if slashTyping, !slashWaiting {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self, self.isRunning else { return }
                self.submit(text)
            }
            return
        }
        view.pasteText(text)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.isRunning else { return }
            self.view.send(txt: "\r")
        }
    }

    /// Panes running Claude/Codex: Shift+Return inserts a new line instead of submitting.
    var shiftReturnInsertsNewline = false

    func focus() {
        DispatchQueue.main.async { [view] in
            view.window?.makeFirstResponder(view)
        }
    }

    func applyTheme(_ t: AppTheme) {
        view.installColors(t.terminalPalette)
        view.nativeBackgroundColor = t.termBackground
        view.nativeForegroundColor = t.termForeground
        view.caretColor = t.cursor
        view.needsDisplay = true
    }

    func setFontSize(_ size: Double) {
        view.font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    // MARK: LocalProcessTerminalViewDelegate

    nonisolated func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}

    nonisolated func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        // Unused: publishing it redrew the pane on every title update (Claude updates it while working).
    }

    nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        Task { @MainActor in self.currentDirectory = directory }
    }

    nonisolated func processTerminated(source: TerminalView, exitCode: Int32?) {
        Task { @MainActor in
            self.status = .exited(exitCode)
            self.autoTimer?.invalidate()
            self.autoTimer = nil
            self.onExit?(exitCode)
        }
    }
}

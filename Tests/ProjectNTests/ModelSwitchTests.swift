import Foundation
import Testing
@testable import ProjectN

/// Choosing a model or effort in the chat box: applied right away in the running Claude session, never typed over a
/// question or a draft, and never left waiting on "Switch model?".
@MainActor
struct ModelSwitchTests {
    // MARK: Reading Claude's input box

    private func box(_ rows: [String], typed: String = "") -> TerminalSession.InputBox {
        TerminalSession.inputBox(rows: rows) { _ in typed }
    }
    private let rule = "────────────────"

    @Test func readsTheInputBox() {
        #expect(box(["⏺ Done", rule, "❯ ", rule, "  ⏵⏵ auto mode on"]) == .empty)
        #expect(box([rule, "❯ fix the login", rule], typed: " fix the login ") == .draft("fix the login"))
        #expect(box([rule, "❯ Try \"fix lint\"", rule]) == .empty)   // a dim suggestion isn't typed text
        #expect(box(["❯ an earlier message", "⏺ word", rule, "❯", rule]) == .empty)
        #expect(box(["▔▔▔▔", "  Switch model?", "  This conversation is cached for the current model.", "  ❯ 1. Yes, switch to Opus 5.6", "    2. No, go back"]) == .confirmSwitch)
        // "No" highlighted: not ours to confirm.
        #expect(box(["  Switch model?", "    1. Yes, switch to Opus 5.6", "  ❯ 2. No, go back"]) == .hidden)
        #expect(box([" Bash command", "   rm -rf build", " Do you want to proceed?", " ❯ 1. Yes", "   2. No"]) == .hidden)
        #expect(box([]) == .hidden)
    }

}

/// Against a stand-in for Claude Code. With the other terminal tests, one at a time: they measure time.
extension ResponsivenessTests {

    /// Draws the same input box, asks "Switch model?" like it does in a cached conversation, and logs what it receives.
    private static let fakeClaude = #"""
    import os, select, sys, time, tty
    d, start = sys.argv[1], sys.argv[2]
    tty.setraw(0)
    mode, text, pending = start, ("a draft" if start == "draft" else ""), ""
    def log(s): open(d + "/log", "a").write(s + "\n")
    def draw():
        rows = ["-- fake claude --", ""]
        if mode == "question": rows += [" Bash command", "   rm -rf build", " Do you want to proceed?", " ❯ 1. Yes", "   2. No"]
        elif mode == "switch": rows += ["▔" * 30, "  Switch model?", "  This conversation is cached for the current model.", "  ❯ 1. Yes, switch", "    2. No, go back"]
        else: rows += ["─" * 30, "❯ " + text, "─" * 30, "  auto mode on"]
        os.write(1, ("\x1b[2J\x1b[H" + "\r\n".join(rows)).encode())
    draw(); log("ready")
    while True:
        if os.path.exists(d + "/clear") and mode in ("question", "draft"): mode, text = "idle", ""; draw()
        if not select.select([0], [], [], 0.05)[0]: continue
        for ch in os.read(0, 4096).decode(errors="replace"):
            if ch != "\r":
                if mode in ("idle", "draft"): text += ch
                else: log("typed over " + mode)
            elif mode == "question": log("ANSWERED"); mode = "idle"
            elif mode == "switch": log(pending); mode = "idle"
            elif text.startswith("/model"): pending, text, mode = text, "", "opening"; draw(); time.sleep(0.12); mode = "switch"
            elif text: log(text); text = ""
        draw()
    """#

    private func startFakeClaude(_ mode: String) async throws -> (rt: TerminalSession, log: () -> [String], clear: () -> Void) {
        let dir = TestHome.url.appendingPathComponent("switch-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let script = dir.appendingPathComponent("claude.py")
        try Self.fakeClaude.write(to: script, atomically: true, encoding: .utf8)
        let plan = Launcher.Plan(executable: "/usr/bin/python3", args: [script.path, dir.path, mode],
                                 environment: ["TERM=xterm-256color", "PATH=/usr/bin:/bin", "LANG=en_US.UTF-8", "PYTHONUTF8=1"],
                                 directory: dir.path, commandLine: "fake claude")
        let rt = TerminalSession(id: UUID(), plan: plan, fontSize: 13)
        let log = { ((try? String(contentsOf: dir.appendingPathComponent("log"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
        try await until { log().contains("ready") }
        try await Task.sleep(for: .milliseconds(200))
        return (rt, log, { FileManager.default.createFile(atPath: dir.appendingPathComponent("clear").path, contents: nil) })
    }

    private func until(_ seconds: Double = 10, _ ok: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !ok() {
            guard Date() < end else { Issue.record("timed out"); return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test func modelAndEffortAreBothAppliedThroughTheConfirmation() async throws {
        let s = try await startFakeClaude("idle")
        defer { s.rt.terminate() }
        let t0 = Date()
        s.rt.runSlashCommands(["/model claude-opus-5-6", "/effort high"])
        try await until { s.log().count >= 3 }
        #expect(s.log() == ["ready", "/model claude-opus-5-6", "/effort high"])
        #expect(Date().timeIntervalSince(t0) < 2.2)   // was a fixed 2.5 s, and the effort was lost
        #expect(!s.rt.slashWaiting)
    }

    @Test func aMessageSentRightAfterGoesInAfterTheChange() async throws {
        let s = try await startFakeClaude("idle")
        defer { s.rt.terminate() }
        s.rt.runSlashCommands(["/model claude-opus-5-6", "/effort high"])
        s.rt.submit("fix the login")
        try await until { s.log().count >= 4 }
        #expect(s.log().count == 4 && s.log()[1...2] == ["/model claude-opus-5-6", "/effort high"])
        #expect(s.log().last?.contains("fix the login") == true)
    }

    @Test func quickChangesOfTheSameSettingKeepTheLast() async throws {
        let s = try await startFakeClaude("idle")
        defer { s.rt.terminate() }
        for e in ["low", "medium", "high"] { s.rt.runSlashCommands(["/effort \(e)"]) }
        try await until { s.log().contains("/effort high") }
        #expect(s.log() == ["ready", "/effort high"])
    }

    @Test(arguments: ["question", "draft"]) func waitsForAQuestionOrADraft(_ mode: String) async throws {
        let s = try await startFakeClaude(mode)
        defer { s.rt.terminate() }
        s.rt.refreshActivity()
        s.rt.runSlashCommands(["/effort high"])
        try await until { s.rt.slashWaiting }
        try await Task.sleep(for: .milliseconds(700))
        #expect(s.log() == ["ready"])   // nothing typed, nothing answered
        s.clear()
        try await until { s.log().count >= 2 }
        #expect(s.log() == ["ready", "/effort high"])
        #expect(!s.rt.slashWaiting)
    }
}

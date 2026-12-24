import Foundation
import AppKit
import Testing
@testable import ProjectN

@MainActor
struct AssistantCommandsTests {
    init() { _ = TestHome.url }
    let shop = Project(name: "Web Shop", path: "/tmp/web-shop")
    let blog = Project(name: "Blog", path: "/tmp/blog")
    var dev: AgentProfile { var p = AgentProfile(name: "Developer", role: "Developer", model: "claude-opus-5-5", instructions: ""); p.enabled = true; return p }

    func parse(_ s: String) -> AssistantIntent {
        AssistantCommands.parse(s, .init(projects: [shop, blog], workspaces: [], agents: [dev]))
    }

    @Test func openProjects() {
        #expect(parse("abre web shop") == .openProject(shop))
        #expect(parse("Hey ProjectN, go to the blog project") == .openProject(blog))
        #expect(parse("ve al proyecto Blog.") == .openProject(blog))
    }

    @Test func spacesAndPanes() {
        #expect(parse("nuevo espacio") == .newSpace(nil))
        #expect(parse("new space in blog") == .newSpace(blog))
        #expect(parse("espacio dos") == .gotoSpace(2))
        #expect(parse("go to space 3") == .gotoSpace(3))
        #expect(parse("siguiente espacio") == .nextSpace)
        #expect(parse("abre un Claude en web shop") == .newPane(PaneRequest(tool: .claude, project: shop)))
        #expect(parse("nueva terminal") == .newPane(PaneRequest(tool: .terminal)))
    }

    @Test func panesWithModelEffortAndPrompt() {
        #expect(parse("pon un claude en opus low") == .newPane(PaneRequest(tool: .claude, model: "claude-opus-5-6", effort: "low")))
        #expect(parse("abre cinco claude en Opus 5.5 low")
                == .newPane(PaneRequest(tool: .claude, count: 5, model: "claude-opus-5-5", effort: "low")))
        #expect(parse("abre 3 claudes en sonnet con esfuerzo alto en web shop que revisen el Login.")
                == .newPane(PaneRequest(tool: .claude, project: shop, count: 3, model: "claude-sonnet-5-6", effort: "high",
                                        prompt: "revisen el Login.")))
        #expect(parse("abre dos claude en opus cinco punto cinco extra alto")
                == .newPane(PaneRequest(tool: .claude, count: 2, model: "claude-opus-5-5", effort: "xhigh")))
        #expect(parse("open a claude on fable 5.1 max to fix the README")
                == .newPane(PaneRequest(tool: .claude, model: "claude-fable-5-1", effort: "max", prompt: "fix the README")))
        // A prompt that mentions spaces or projects stays part of the prompt.
        #expect(parse("nuevo claude: crea un nuevo espacio de trabajo en blog")
                == .newPane(PaneRequest(tool: .claude, prompt: "crea un nuevo espacio de trabajo en blog")))
        // Terminals only take a clearly introduced command.
        #expect(parse("abre una terminal y ejecuta npm test") == .newPane(PaneRequest(tool: .terminal, prompt: "npm test")))
        #expect(parse("abre una terminal que corra") == .newPane(PaneRequest(tool: .terminal)))
    }

    @Test func promptsToOpenPanes() {
        let ada = Store.PaneRef(workspaceID: UUID(), paneID: UUID())
        let ken = Store.PaneRef(workspaceID: ada.workspaceID, paneID: UUID())
        let ctx = AssistantCommands.Context(projects: [shop], agents: [dev],
                                            panes: [(ada, "Ada"), (ken, "Ken")], lastOpened: [ada, ken])
        #expect(AssistantCommands.parse("dile a Ada que corra los Tests", ctx) == .sendToPanes([ada], names: ["Ada"], prompt: "corra los Tests"))
        #expect(AssistantCommands.parse("tell ken to fix the build", ctx) == .sendToPanes([ken], names: ["Ken"], prompt: "fix the build"))
        #expect(AssistantCommands.parse("diles a todos que hagan commit", ctx) == .sendToPanes([ada, ken], names: ["Ada", "Ken"], prompt: "hagan commit"))
        #expect(AssistantCommands.parse("escríbele al último: revisa el diff", ctx) == .sendToPanes([ken], names: ["Ken"], prompt: "revisa el diff"))
        // Agents keep priority over panes.
        if case .askAgent = AssistantCommands.parse("dile a Developer que revise", ctx) {} else { Issue.record("expected askAgent") }
    }

    @Test func panelAndStatus() {
        #expect(parse("muestra la actividad") == .showPanel(.activity))
        #expect(parse("open files") == .showPanel(.files))
        #expect(parse("¿qué está corriendo?") == .status)
        #expect(parse("what needs my approval") == .pending)
        #expect(parse("silencio") == .stopSpeaking)
        #expect(parse("ayuda") == .help)
    }

    @Test func agents() {
        if case .askAgent(_, let name, let ins) = parse("Developer, arregla el login") {
            #expect(name == "Developer"); #expect(ins == "arregla el login")
        } else { Issue.record("expected askAgent") }
        if case .askAgent(_, _, let ins) = parse("pide a Developer que revise los tests") {
            #expect(ins == "revise los tests")
        } else { Issue.record("expected askAgent") }
        if case .askAgent(_, _, let ins) = parse("tell developer to update the readme") {
            #expect(ins == "update the readme")
        } else { Issue.record("expected askAgent") }
        if case .cancelAgent(_, let name) = parse("detén a Developer") { #expect(name == "Developer") }
        else { Issue.record("expected cancelAgent") }
    }

    @Test func unknownGoesToAI() {
        if case .unknown = parse("how do I connect Slack?") {} else { Issue.record("expected unknown") }
    }

    @Test func spokenStripsMarkdown() {
        let s = AssistantCommands.spoken("## Done\nFixed `login()` in /src/auth.swift. See https://x.y\n```\ncode\n```\n- All tests pass.")
        #expect(!s.contains("`") && !s.contains("http") && !s.contains("/src") && !s.contains("#"))
        #expect(s.contains("Fixed") && s.contains("All tests pass"))
    }

    @Test func language() {
        #expect(AssistantCommands.language("abre el proyecto y crea un espacio nuevo") == .es)
        #expect(AssistantCommands.language("open the project and create a new space") == .en)
        #expect(AssistantCommands.language("x", localeID: "en_US") == .en)
    }
}

struct AssistantAITests {
    @Test func parsesJSONPlan() {
        let raw = """
        ```json
        {"say": "Abriendo Blog y pidiéndole a Developer que lo revise.",
         "actions": [{"do": "open_project", "project": "Blog"},
                     {"do": "ask_agent", "agent": "Developer", "instruction": "Review the blog", "project": "Blog"},
                     {"do": "goto_space", "n": "2"}]}
        ```
        """
        let p = AssistantAI.parse(raw)
        #expect(p.say.hasPrefix("Abriendo Blog"))
        #expect(p.actions.map(\.kind) == ["open_project", "ask_agent", "goto_space"])
        #expect(p.actions[1].instruction == "Review the blog")
        #expect(p.actions[2].n == 2)
    }

    @Test func parsesPaneActions() {
        let p = AssistantAI.parse("""
        Abro cinco Claude y le paso el login a Ada.
        ACTION {"do":"new_pane","tool":"claude","count":"5","model":"Opus 5.5","effort":"Low","prompt":"Review the login"}
        ACTION {"do":"send_to_pane","pane":"Ada","prompt":"Run the tests"}
        """)
        #expect(p.actions.count == 2)
        #expect(p.actions[0].count == 5 && p.actions[0].model == "Opus 5.5" && p.actions[0].effort == "low")
        #expect(p.actions[0].prompt == "Review the login")
        #expect(p.actions[1].pane == "Ada" && p.actions[1].prompt == "Run the tests")
        let said = AssistantCommands.digitize(AssistantCommands.normalize("Opus 5.5"))
        #expect(AssistantCommands.model(in: said, LaunchCatalog.claudeModelChoices)?.0 == "claude-opus-5-5")
    }

    @Test func plainTextBecomesSpeech() {
        let p = AssistantAI.parse("Use **⌥⌘0** to toggle the panel.")
        #expect(p.actions.isEmpty)
        #expect(p.say.contains("toggle the panel"))
    }

    @Test func findsProjectsByLooseName() {
        let all = [Project(name: "Web Shop", path: "/a"), Project(name: "Blog", path: "/b")]
        #expect(AssistantAI.findProject("web shop", all)?.name == "Web Shop")
        #expect(AssistantAI.findProject("the Blog", all)?.name == "Blog")
    }
}

struct AssistantRealtimeTests {
    @Test func splitterSpeaksSentencesAsTheyArrive() {
        var s = AssistantAI.StreamSplitter()
        #expect(s.feed("Claro, abro el pro").isEmpty)
        #expect(s.feed("yecto Blog ahora. Y le pido") == ["Claro, abro el proyecto Blog ahora."])
        #expect(s.feed(" a Developer que lo revise.\nACT").isEmpty == false)
        #expect(s.feed("ION {\"do\":\"open_project\",\"project\":\"Blog\"}\n").isEmpty)
        #expect(s.finish().isEmpty)
        #expect(!s.speakable.contains("ACTION"))
        let plan = AssistantAI.parse(s.full)
        #expect(plan.actions.map(\.kind) == ["open_project"])
        #expect(plan.say.contains("Developer"))
    }

    @Test func splitterHoldsBackAPossibleActionLine() {
        var s = AssistantAI.StreamSplitter()
        _ = s.feed("Hecho, ya está abierto el proyecto.\nAC")
        #expect(!s.speakable.contains("AC"))
        #expect(s.finish().isEmpty)
    }

    @Test func splitterFlushesTheTailAtTheEnd() {
        var s = AssistantAI.StreamSplitter()
        #expect(s.feed("Hay dos terminales corriendo").isEmpty)
        #expect(s.finish() == ["Hay dos terminales corriendo"])
    }

    @Test func splitterNeverSpeaksJSON() {
        var s = AssistantAI.StreamSplitter()
        #expect(s.feed("{\"say\": \"Hola.\", \"actions\": []}").isEmpty)
        #expect(s.finish().isEmpty)
        #expect(AssistantAI.parse(s.full).say == "Hola.")
    }

    @Test func vadEndsAfterAPauseOnceYouSpoke() {
        var v = AssistantVAD()
        let t0 = Date()
        func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }
        for i in 0..<6 { #expect(v.push(0.1, now: at(Double(i) * 0.05)) == .listening) }   // room
        #expect(v.push(0.7, now: at(0.5)) == .listening)                                  // talking
        #expect(v.push(0.65, now: at(1.2)) == .listening)
        #expect(v.push(0.1, now: at(1.8)) == .listening)                                  // short pause
        #expect(v.push(0.1, now: at(2.2)) == .endOfSpeech)
    }

    @Test func vadGivesUpWhenNothingIsSaid() {
        var v = AssistantVAD()
        let t0 = Date()
        #expect(v.push(0.1, now: t0) == .listening)
        #expect(v.push(0.15, now: t0.addingTimeInterval(3)) == .listening)
        #expect(v.push(0.1, now: t0.addingTimeInterval(7.5)) == .nothingSaid)
    }

    @Test func vadHandlesSpeakingRightAway() {
        var v = AssistantVAD()
        let t0 = Date()
        func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }
        // Talking from the first buffer, with the usual dips between syllables.
        for (i, l) in [0.8, 0.15, 0.8, 0.75, 0.2, 0.7].enumerated() { #expect(v.push(Float(l), now: at(Double(i) * 0.06)) == .listening) }
        #expect(v.push(0.7, now: at(0.5)) == .listening)
        #expect(v.push(0.1, now: at(1.0)) == .listening)
        #expect(v.push(0.1, now: at(1.5)) == .endOfSpeech)
    }

    @Test func vadIgnoresAConstantlyNoisyRoom() {
        var v = AssistantVAD()
        let t0 = Date()
        // A loud fan (after the mic's first silent buffer): never speech, so it gives up instead of listening
        // until the 45 s limit.
        for i in 0..<150 {
            let t = 0.03 + Double(i) * 0.05
            let r = v.push(i == 0 ? 0 : 0.55, now: t0.addingTimeInterval(t))
            if i != 140 { #expect(r == (i > 140 ? .nothingSaid : .listening)) }   // 140 is the 7 s mark itself
        }
        // Speaking over it is heard, and going back to just the fan ends the turn.
        var w = AssistantVAD()
        for i in 0..<10 { _ = w.push(0.55, now: t0.addingTimeInterval(Double(i) * 0.05)) }
        #expect(w.push(0.85, now: t0.addingTimeInterval(1.0)) == .listening)
        #expect(w.push(0.85, now: t0.addingTimeInterval(1.05)) == .listening)
        #expect(w.heardSpeech)
        #expect(w.push(0.55, now: t0.addingTimeInterval(1.5)) == .listening)
        #expect(w.push(0.55, now: t0.addingTimeInterval(2.1)) == .endOfSpeech)
    }

    @Test func bargeInIgnoresItsOwnVoiceAndHearsYou() {
        var b = AssistantBargeIn()
        let t0 = Date()
        func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }
        // The answer through the speakers: the mic hears it ~0.15 below what is played, going up and down with the
        // words, for 3 s — never an interruption.
        for i in 0..<60 {
            let ref: Float = i.isMultiple(of: 4) ? 0.55 : 0.7
            let r = b.push(mic: ref - 0.15 + (i.isMultiple(of: 3) ? 0.03 : 0), ref: ref, now: at(Double(i) * 0.05))
            #expect(!r)
        }
        // A cough: loud but short.
        do { let r = b.push(mic: 0.9, ref: 0.7, now: at(3.05)); #expect(!r) }
        do { let r = b.push(mic: 0.55, ref: 0.7, now: at(3.3)); #expect(!r) }
        // You talking over it, with a dip between syllables.
        do { let r = b.push(mic: 0.85, ref: 0.7, now: at(3.5)); #expect(!r) }
        do { let r = b.push(mic: 0.6, ref: 0.7, now: at(3.55)); #expect(!r) }
        do { let r = b.push(mic: 0.83, ref: 0.7, now: at(3.6)); #expect(r) }
    }

    @Test func bargeInFollowsTheAnswersOwnLoudness() {
        // A loud word of the answer is echo, not you: the mic level is compared with what is being played.
        var b = AssistantBargeIn()
        let t0 = Date()
        for i in 0..<30 { _ = b.push(mic: 0.4, ref: 0.55, now: t0.addingTimeInterval(Double(i) * 0.05)) }
        for i in 0..<6 {
            let r = b.push(mic: 0.6, ref: 0.75, now: t0.addingTimeInterval(1.5 + Double(i) * 0.05))
            #expect(!r)
        }
    }

    @Test func bargeInWithHeadphonesHearsAnyVoice() {
        // Nothing of the answer reaches the mic: it learns that, so ordinary speech interrupts.
        var b = AssistantBargeIn()
        let t0 = Date()
        for i in 0..<40 { _ = b.push(mic: 0.05, ref: 0.8, now: t0.addingTimeInterval(Double(i) * 0.05)) }
        var fired = false
        for i in 0..<6 where !fired { fired = b.push(mic: 0.42, ref: 0.8, now: t0.addingTimeInterval(2 + Double(i) * 0.04)) }
        #expect(fired)
    }

    @Test func bargeInWaitsForTheAnswerToStart() {
        var b = AssistantBargeIn()
        let t0 = Date()
        // The tail of your own last sentence right when it starts answering.
        for i in 0..<4 { let r = b.push(mic: 0.9, ref: 0.6, now: t0.addingTimeInterval(Double(i) * 0.05)); #expect(!r) }
    }

    @Test func bargeInRemembersTheRoomBetweenAnswers() {
        var first = AssistantBargeIn()
        let t0 = Date()
        for i in 0..<40 { _ = first.push(mic: 0.5, ref: 0.7, now: t0.addingTimeInterval(Double(i) * 0.05)) }
        let learned = first.coupling ?? 0
        #expect(abs(learned - -0.2) < 0.03)
        // The next answer starts with what the last one taught and still hears you right away.
        var next = AssistantBargeIn(coupling: learned)
        for i in 0..<6 { _ = next.push(mic: 0.5, ref: 0.7, now: t0.addingTimeInterval(Double(i) * 0.05)) }
        var fired = false
        for i in 0..<6 where !fired { fired = next.push(mic: 0.8, ref: 0.7, now: t0.addingTimeInterval(0.4 + Double(i) * 0.04)) }
        #expect(fired)
    }

    @Test func newWordsAreTheOnesTheAnswerDidntSay() {
        let spoken = "Abrí Claude en Opus como Ada. ¿Algo más?"
        #expect(AssistantBargeIn.newWords("como Ada algo más", spoken: spoken) == 0)
        #expect(AssistantBargeIn.newWords("no espera mejor Codex", spoken: spoken) == 4)
        #expect(AssistantBargeIn.newWords("Opus como Ada no espera", spoken: spoken) == 2)
        #expect(AssistantBargeIn.newWords("y a", spoken: "") == 0)
    }

    @Test func turnEndsSoonerAfterAFinishedSentenceAndLaterAfterATrailingWord() {
        #expect(AssistantVAD.endpoint(after: "Abre Codex en Blog.", base: 1) < 0.8)
        #expect(AssistantVAD.endpoint(after: "What is running?", base: 1) < 0.8)
        #expect(AssistantVAD.endpoint(after: "abre Claude y", base: 1) > 1.5)
        #expect(AssistantVAD.endpoint(after: "open the", base: 1) > 1.5)
        #expect(AssistantVAD.endpoint(after: "abre Claude", base: 1) == 1)
        #expect(AssistantVAD.endpoint(after: "", base: 0.9) == 0.9)
        #expect(AssistantVAD.endpoint(after: "ok.", base: 1) == 1)       // one word with a period isn't a sentence yet
    }

    @MainActor @Test func repliesAreSpokenSentenceBySentence() {
        #expect(AssistantController.sentences("Listo, abrí Claude. Ahora está revisando el login. ¿Algo más?")
                == ["Listo, abrí Claude.", "Ahora está revisando el login.", "¿Algo más?"])
        #expect(AssistantController.sentences("Ok. Opened 3.5 panes.") == ["Ok. Opened 3.5 panes."])
        #expect(AssistantController.sentences("") == [])
    }

    @Test func stripEchoDropsTheAnswerFromTheStart() {
        let spoken = "Abrí Claude en Opus como Claude 2. ¿Algo más?"
        #expect(AssistantBargeIn.stripEcho("como Claude 2 no espera ábrelo en Codex", spoken: spoken) == "no espera ábrelo en Codex")
        #expect(AssistantBargeIn.stripEcho("No, ábrelo en Codex", spoken: spoken) == "No, ábrelo en Codex")
        #expect(AssistantBargeIn.stripEcho("algo más", spoken: spoken) == "")
        #expect(AssistantBargeIn.stripEcho("detente", spoken: spoken) == "detente")
    }

    @Test func vadCanStartMidSentence() {
        var v = AssistantVAD()
        let t0 = Date()
        v.startSpeaking(floor: 0.1, now: t0)
        #expect(v.heardSpeech)
        #expect(v.push(0.7, now: t0.addingTimeInterval(0.3)) == .listening)
        #expect(v.push(0.1, now: t0.addingTimeInterval(1.5)) == .endOfSpeech)
    }

    @Test func vadIgnoresASingleClick() {
        var v = AssistantVAD()
        let t0 = Date()
        for i in 0..<10 { _ = v.push(0.05, now: t0.addingTimeInterval(Double(i) * 0.05)) }
        _ = v.push(0.9, now: t0.addingTimeInterval(0.6))        // a key press
        _ = v.push(0.05, now: t0.addingTimeInterval(0.65))
        #expect(!v.heardSpeech)
        #expect(v.push(0.05, now: t0.addingTimeInterval(2)) == .listening)
    }

    @Test func streamDeltaReadsClaudeChunks() {
        let line = #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":" Uno, d"}},"session_id":"x"}"#
        #expect(Enhancer.streamDelta(Substring(line)) == " Uno, d")
        #expect(Enhancer.streamDelta(#"{"type":"assistant","message":{}}"#) == nil)
    }

    @MainActor @Test func endConversationPhrases() {
        let ctx = AssistantCommands.Context(projects: [])
        #expect(AssistantCommands.parse("Gracias", ctx) == .endConversation)
        #expect(AssistantCommands.parse("eso es todo.", ctx) == .endConversation)
        #expect(AssistantCommands.parse("that's all", ctx) == .endConversation)
    }
}

/// The phrases from a real session's log (speech recognition included) that the Assistant didn't understand.
@MainActor
struct AssistantHeardTests {
    init() { _ = TestHome.url }
    let names = ["SEO Core App", "NUEVO 4vmarketing", "NVoice", "Client Finder", "dr-sergio", "Florina", "projectN",
                 "HR-System", "Ralero", "Airedinamica", "Hotel system", "Canal de Youtube", "Solar Devs"]
    var projects: [Project] { names.map { Project(name: $0, path: "/tmp/\($0)") } }
    let crm = (id: UUID(), name: "CRM 4VMarketing")
    let videos = (id: UUID(), name: "Videos")

    func parse(_ s: String) -> AssistantIntent {
        AssistantCommands.parse(s, .init(projects: projects, workspaces: [crm], spaces: [(UUID(), "Space 1"), videos]))
    }
    func opens(_ s: String, _ name: String) -> Bool {
        if case .openProject(let p) = parse(s) { return p.name == name }
        return false
    }

    @Test func projectsSaidLoosely() {
        #expect(opens("Change to SEO app", "SEO Core App"))
        #expect(opens("Change to solar debs", "Solar Devs"))
        #expect(opens("Change to solar devs", "Solar Devs"))
        #expect(opens("Change to Nvoice", "NVoice"))
        #expect(opens("Abre aire dinámica?", "Airedinamica"))
        #expect(opens("Abre el proyecto aire dinámica", "Airedinamica"))
        #expect(opens("Abre el proyecto doctor-Sergio", "dr-sergio"))
        #expect(opens("Hotel system", "Hotel system"))
        #expect(opens("Cambia el proyecto Florina", "Florina"))
        #expect(opens("switch to HR system", "HR-System"))
        #expect(opens("go to the blog project", "") == false)
    }

    @Test func workspacesSpacesAndAgents() {
        #expect(parse("cambia a CRM") == .openWorkspace(id: crm.id, name: crm.name))
        #expect(parse("ve a Videos") == .selectSpace(id: videos.id, name: videos.name))
        #expect(parse("Abre el proyecto Agents?") == .agentsView)
        #expect(parse("Which two agents view") == .agentsView)
    }

    @Test func claudeMisheard() {
        #expect(parse("Launch tree cloud agents") == .newPane(PaneRequest(tool: .claude, count: 3)))
        #expect(parse("Open three clouds in this space") == .newPane(PaneRequest(tool: .claude, count: 3)))
        #expect(parse("Lounge three code terminals in this space") == .newPane(PaneRequest(tool: .claude, count: 3)))
        #expect(parse("Lancha Cloud Code agent") == .newPane(PaneRequest(tool: .claude)))
        #expect(parse("Open three codes in this page") == .newPane(PaneRequest(tool: .codex, count: 3)))
        #expect(parse("abre tres terminales en este espacio") == .newPane(PaneRequest(tool: .terminal, count: 3)))
        // The prompt keeps what was said.
        #expect(parse("abre un claude que revise el cloud setup")
                == .newPane(PaneRequest(tool: .claude, prompt: "revise el cloud setup")))
    }
}

@MainActor
struct AssistantPaneControlTests {
    @Test func recognizesExistingPaneCommandsWithoutOpeningNewPanes() {
        let ctx = AssistantCommands.Context(projects: [])
        let examples: [(String, String, String?)] = [
            ("close Ada", "ada", nil), ("cierra el panel Ada", "el panel ada", nil),
            ("close all Codex panes", "all codex panes", nil),
            ("change Ada to Opus 5.5 low", "ada", "opus 5 5 low"),
            ("set Ada effort to high", "ada", "high"),
            ("change ModelAda to low", "modelada", "low"),
            ("cambia el esfuerzo de Ada a bajo", "ada", "bajo"),
            ("set model to Sonnet", "focused", "sonnet")
        ]
        for (text, target, settings) in examples {
            #expect(AssistantCommands.parse(text, ctx) == .controlPanes(target: target, settings: settings))
        }
        #expect(AssistantCommands.paneControl("change to blog") == nil)
        #expect(AssistantCommands.paneControl("tell ada to close codex") == nil)
    }

    @Test func targetsAreExactAndGroupsStayInCurrentSpace() {
        let wid = UUID()
        let ada = Store.PaneRef(workspaceID: wid, paneID: UUID())
        let ken = Store.PaneRef(workspaceID: wid, paneID: UUID())
        let remote = Store.PaneRef(workspaceID: UUID(), paneID: UUID())
        let panes: [AssistantCommands.ControlPane] = [
            .init(ref: ada, title: "Ada", tool: .codex, inCurrentSpace: true),
            .init(ref: ken, title: "Ken", tool: .codex, inCurrentSpace: true),
            .init(ref: remote, title: "Grace", tool: .codex, inCurrentSpace: false)
        ]
        func targets(_ text: String, list: [AssistantCommands.ControlPane]? = nil) -> [Store.PaneRef] {
            AssistantCommands.controlTargets(text, panes: list ?? panes, focused: ada, last: [ada, ken])
        }
        #expect(targets("Ada") == [ada])
        #expect(targets("Grace") == [remote])
        #expect(targets("focused") == [ada])
        #expect(targets("el último panel") == [ken])
        #expect(targets("all") == [ada, ken])
        #expect(targets("all Codex panes") == [ada, ken])
        #expect(targets("todos los Codex") == [ada, ken])
        #expect(targets("Codex").isEmpty) // Singular target is ambiguous.
        #expect(targets("Ad").isEmpty)
        #expect(targets("Ada and Ken").isEmpty) // Never partially match a compound request.
        #expect(targets("Ada", list: panes + [.init(ref: remote, title: "Ada", tool: .claude, inCurrentSpace: false)]).isEmpty)
        #expect(AssistantCommands.controlTargets("last", panes: [], focused: nil, last: [ada]).isEmpty)
    }

    @Test func settingsValidateTheWholeRequestAndPreservePermissions() {
        let current = LaunchOptions(model: "claude-opus-5-5", effort: "high", permission: "plan")
        func options(_ s: String, efforts: [String] = LaunchCatalog.claudeEfforts) -> LaunchOptions? {
            AssistantCommands.controlOptions(s, choices: LaunchCatalog.claudeModelChoices, efforts: efforts, current: current)
        }
        #expect(options("Sonnet 5.5 low") == .init(model: "claude-sonnet-5-5", effort: "low", permission: "plan"))
        #expect(options("esfuerzo extra alto") == .init(model: current.model, effort: "xhigh", permission: "plan"))
        #expect(options("Opus cinco punto cinco") == current)
        #expect(options("Opus 999") == nil)
        #expect(options("low and delete everything") == nil)
        #expect(options("high; /permissions bypass") == nil)
        #expect(options("max", efforts: ["low", "high"]) == nil)
        #expect(options("") == nil)
        let codex = [LaunchCatalog.Choice(value: "gpt-test", label: "gpt-test")]
        #expect(AssistantCommands.controlOptions("gpt-test medium", choices: codex, efforts: ["medium"], current: current)
                == .init(model: "gpt-test", effort: "medium", permission: "plan"))
    }

    @Test func aiAdvertisesAndParsesExistingPaneActions() {
        let plan = AssistantAI.parse("""
        I'll update Ada and close Ken.
        ACTION {"do":"configure_pane","pane":"Ada","model":"Opus 5.5","effort":"Low"}
        ACTION {"do":"close_pane","pane":"Ken"}
        """)
        #expect(plan.actions.map(\.kind) == ["configure_pane", "close_pane"])
        #expect(plan.actions[0].model == "Opus 5.5" && plan.actions[0].effort == "low")
        #expect(plan.actions[1].pane == "Ken")
        #expect(AssistantAI.systemPrompt().contains("configure_pane"))
        #expect(AssistantAI.systemPrompt().contains("close_pane"))
    }
}

@Suite(.serialized)
@MainActor
struct AssistantPaneExecutionTests {
    @Test func commandsReconfigureAndCloseOnlyTheirTargets() throws {
        _ = TestHome.url
        _ = NSApplication.shared
        let store = Store()
        defer { store.terminateAll() }
        let project = Project(name: "Control fixture", path: TestHome.url.path)
        let ada = Pane(tool: .claude, projectID: project.id, title: "Ada", model: "claude-opus-5-5", effort: "high", permission: "plan")
        let ken = Pane(tool: .codex, projectID: project.id, title: "Ken", model: "gpt-test", effort: "high", permission: "read-only")
        let grace = Pane(tool: .codex, projectID: project.id, title: "Grace", model: "gpt-test", effort: "high", permission: "read-only")
        let managed = Pane(tool: .claude, projectID: project.id, title: "Managed", model: "claude-opus-5-5", effort: "high", permission: "plan", agentTaskID: UUID())
        var workspace = Workspace(name: "Control fixture", projectIDs: [project.id])
        workspace.spaces = [Space(name: "Here", panes: [ada, ken, managed], focusedPaneID: ada.id), Space(name: "Elsewhere", panes: [grace])]
        var state = PersistedState()
        state.projects = [project]
        state.workspaces = [workspace]
        store.state = state
        store.state.ui.selectedWorkspaceID = workspace.id
        store.state.ui.selectedSpaceID = workspace.spaces[0].id
        let harness = AgentHarness(profileStore: TestHome.profileStore())
        let assistant = AssistantController()
        let oldSpeak = assistant.speakReplies, oldHandsFree = assistant.handsFree
        assistant.speakReplies = false
        assistant.handsFree = false
        defer { assistant.speakReplies = oldSpeak; assistant.handsFree = oldHandsFree }
        let panel = RightPanelModel(), nav = NavigationModel()
        assistant.attach(store: store, harness: harness, panel: panel, nav: nav)

        assistant.handle("change Ada to Sonnet low")
        #expect(store.pane(ada.id, in: workspace.id)?.1.launchOptions == .init(model: "claude-sonnet-5-6", effort: "low", permission: "plan"))
        assistant.handle("set Ken effort to medium")
        #expect(store.pane(ken.id, in: workspace.id)?.1.launchOptions == .init(model: "gpt-test", effort: "medium", permission: "read-only"))
        assistant.handle("change Ada to Opus 999")
        #expect(store.pane(ada.id, in: workspace.id)?.1.model == "claude-sonnet-5-6")
        assistant.handle("set Ken effort to max")
        #expect(store.pane(ken.id, in: workspace.id)?.1.effort == "medium")
        #expect(store.runtimes.isEmpty) // Stopped panes stay stopped; no message is sent to a CLI.
        assistant.handle("close Managed")
        #expect(store.pane(managed.id, in: workspace.id) != nil)
        assistant.handle("close all Codex panes")
        #expect(store.pane(ken.id, in: workspace.id) == nil)
        #expect(store.pane(grace.id, in: workspace.id) != nil)
        #expect(store.pane(ada.id, in: workspace.id) != nil)
        assistant.handle("cierra el panel actual")
        #expect(store.pane(ada.id, in: workspace.id) == nil)
        #expect(store.pane(managed.id, in: workspace.id) != nil)
    }
}

/// Real phrases from a session where the AI was off and dictation got the names wrong (2026-11-17 log).
@MainActor
struct AssistantSoundsLikeTests {
    let names = ["SEO Core App", "NUEVO 4vmarketing", "NVoice", "Client Finder", "dr-sergio", "Florina", "projectN",
                 "HR-System", "Ralero", "Airedinamica", "y carpeta", "Hotel system", "Canal de Youtube", "Solar Devs", "Vibevoice"]
    let projects: [Project]
    let crm = (id: UUID(), name: "CRM 4VMarketing")
    let nuevo = UUID()
    let videos = (id: UUID(), name: "Videos")
    let donald = Store.PaneRef(workspaceID: UUID(), paneID: UUID())
    let katherine = Store.PaneRef(workspaceID: UUID(), paneID: UUID())

    init() {
        _ = TestHome.url
        projects = names.map { Project(name: $0, path: "/tmp/\($0)") }
    }

    func ctx(learned: [AssistantAliases.Alias] = []) -> AssistantCommands.Context {
        // projectN is open; Videos lives in NUEVO 4vmarketing.
        AssistantCommands.Context(projects: projects, workspaces: [crm], spaces: [(UUID(), "Space 2")],
                                  otherSpaces: [(UUID(), "Space 1", nuevo), (videos.id, videos.name, nuevo)],
                                  learned: learned, panes: [(donald, "Donald"), (katherine, "Katherine")])
    }
    func parse(_ s: String, learned: [AssistantAliases.Alias] = []) -> AssistantIntent { AssistantCommands.parse(s, ctx(learned: learned)) }
    func project(_ name: String) -> Project { projects.first { $0.name == name }! }
    func options(_ i: AssistantIntent) -> [String] {
        if case .didYouMean(_, let o) = i { return o.compactMap(\.placeName) }
        return []
    }

    @Test func namesThatSoundRightGoStraightThere() {
        #expect(parse("Vamos al espacio de Bible Boys") == .openProject(project("Vibevoice")))
        #expect(parse("ve a vibe voice") == .openProject(project("Vibevoice")))
        #expect(parse("abre el proyecto Ralero") == .openProject(project("Ralero")))
    }

    @Test func namesThatOnlySoundCloseAreAskedFirst() {
        #expect(options(parse("Vamos al espacio de Boys")).contains("Vibevoice"))
        #expect(options(parse("Necesito que vayas al proyecto aseo CAP")).first == "SEO Core App")
        #expect(options(parse("Vamos al espacio de Athens")).contains("Agents"))
        // Nothing like it: say so instead of "not a command".
        #expect(parse("ve a Zanzíbar") == .didYouMean(heard: "zanzibar", options: []))
        // Without "ve a…", random words are never taken for a name.
        #expect(parse("Yeah") == .unknown("Yeah"))
        #expect(parse("Sí") == .unknown("Sí"))
        if case .unknown = parse("how do I connect Slack?") {} else { Issue.record("expected unknown") }
    }

    @Test func confirmedNamesAreLearned() {
        let vibe = project("Vibevoice")
        let learned = [AssistantAliases.Alias(heard: "boys", id: vibe.id, name: vibe.name)]
        #expect(parse("Vamos al espacio de Boys", learned: learned) == .openProject(vibe))
        #expect(parse("boys", learned: learned) == .openProject(vibe))
    }

    @Test func answersToDidYouMean() {
        let vibe = AssistantIntent.openProject(project("Vibevoice")), nv = AssistantIntent.openProject(project("NVoice"))
        #expect(AssistantCommands.pick("Sí", from: [vibe]) == vibe)
        #expect(AssistantCommands.pick("sí, ese", from: [vibe]) == vibe)
        #expect(AssistantCommands.pick("yes", from: [vibe]) == vibe)
        #expect(AssistantCommands.pick("sí", from: [nv, vibe]) == nil)
        #expect(AssistantCommands.pick("el segundo", from: [nv, vibe]) == vibe)
        #expect(AssistantCommands.pick("Vibevoice", from: [nv, vibe]) == vibe)
        #expect(AssistantCommands.pick("vibe voice", from: [nv, vibe]) == vibe)
        #expect(AssistantCommands.pick("no", from: [vibe]) == nil)
        #expect(AssistantCommands.isNo("No, gracias"))
        #expect(!AssistantCommands.isNo("sí"))
    }

    @Test func spacesOfOtherWorkspaces() {
        #expect(parse("ve a Videos") == .selectSpace(id: videos.id, name: "Videos", workspaceID: nuevo))
        #expect(parse("vamos al espacio de vídeos") == .selectSpace(id: videos.id, name: "Videos", workspaceID: nuevo))
    }

    @Test func listsWhatExists() {
        #expect(parse("Lista los espacios") == .list(.spaces))
        #expect(parse("¿Qué proyectos tengo?") == .list(.projects))
        #expect(parse("list the workspaces") == .list(.workspaces))
        #expect(parse("¿cuáles son mis espacios de trabajo?") == .list(.workspaces))
        #expect(parse("qué paneles hay abiertos") == .list(.panes))
        #expect(parse("dime los agentes") == .list(.agents))
        #expect(parse("quiero ver los proyectos") == .list(.projects))
        // A question about them is for the AI.
        if case .list = parse("qué proyectos tienen tests fallando") { Issue.record("not a list request") }
    }

    @Test func askedPolitely() {
        #expect(parse("Necesito que vayas al proyecto Florina") == .openProject(project("Florina")))
        #expect(parse("¿Puedes ir a Solar Devs, por favor?") == .openProject(project("Solar Devs")))
        #expect(parse("quiero ir a Ralero") == .openProject(project("Ralero")))
        #expect(parse("Can you go to Florina please") == .openProject(project("Florina")))
        #expect(parse("¿Me puedes llevar al proyecto Ralero?") == .openProject(project("Ralero")))
        #expect(parse("quiero un Codex") == .newPane(PaneRequest(tool: .codex)))
        #expect(parse("Necesito que abras dos Claude que revisen el login")
                == .newPane(PaneRequest(tool: .claude, count: 2, prompt: "revisen el login")))
        #expect(AssistantCommands.stripPreamble("Oye, quiero que le digas a Ada que corra los Tests") == "dile a Ada que corra los Tests")
    }

    @Test func stopWords() {
        #expect(parse("Alto") == .stopSpeaking)
        #expect(parse("detente") == .stopSpeaking)
    }

    @Test func promptsToPanesSaidOtherWays() {
        #expect(parse("En Donald quiero que le mandes este prompt, crea o modifica las partes de contexto")
                == .sendToPanes([donald], names: ["Donald"], prompt: "crea o modifica las partes de contexto"))
        #expect(parse("mándale a Donald este prompt: revisa el README")
                == .sendToPanes([donald], names: ["Donald"], prompt: "revisa el README"))
        // Sounds the same, spelled differently.
        #expect(parse("dile a Catherine que corra los tests")
                == .sendToPanes([katherine], names: ["Katherine"], prompt: "corra los tests"))
        // A prompt that only starts with an article stays whole.
        #expect(parse("dile a Donald el login falla en Safari")
                == .sendToPanes([donald], names: ["Donald"], prompt: "el login falla en Safari"))
    }

    @Test func soundsLikeKeys() {
        #expect(SoundsLike.key("vibevoice") == SoundsLike.key("vibe voice"))
        #expect(SoundsLike.key("katherine") == SoundsLike.key("catherine"))
        #expect(SoundsLike.similarity("bible boys", "vibevoice") >= 0.75)
        #expect(SoundsLike.similarity("ralero", "florina") < 0.5)
        #expect(SoundsLike.similarity("cap", "app") == 0)
    }

    @Test func spokenFormsOfNames() {
        let words: Set<String> = ["vibe", "voice", "hotel", "system", "client", "finder"]
        func forms(_ n: String) -> [String] { SpokenNames.forms(n, isWord: words.contains) }
        #expect(forms("Vibevoice") == ["Vibe voice"])
        #expect(forms("projectN") == ["project N"])
        #expect(forms("NVoice") == ["N Voice"])
        #expect(forms("HR-System") == ["HR System"])
        #expect(forms("CRM 4VMarketing") == ["CRM 4 V Marketing"])
        #expect(forms("Florina") == [])
        #expect(forms("Hotel system") == [])
    }

    @Test func assistantHintsKeepRoomForNames() {
        let personal = (1...90).map { "term\($0)" }
        let names = (1...50).map { "name\($0)" }
        let hints = ProfileStore.recognitionHints(personal: personal, vocabulary: names, reserve: 60)
        #expect(hints.count == 100)
        #expect(names.allSatisfy(hints.contains))
    }

    @Test func didYouMeanThenYesGoesThereAndLearns() {
        _ = NSApplication.shared
        let store = Store()
        defer { store.terminateAll() }
        let vibe = Project(name: "Vibevoice", path: TestHome.url.path)
        let nvoice = Project(name: "NVoice", path: TestHome.url.path)
        var state = PersistedState()
        state.projects = [vibe, nvoice]
        state.workspaces = [Workspace(name: "Vibevoice", projectIDs: [vibe.id]), Workspace(name: "NVoice", projectIDs: [nvoice.id])]
        store.state = state
        let assistant = AssistantController()
        let old = (assistant.speakReplies, assistant.handsFree, assistant.useAI)
        assistant.speakReplies = false; assistant.handsFree = false; assistant.useAI = false
        defer { assistant.speakReplies = old.0; assistant.handsFree = old.1; assistant.useAI = old.2 }
        let harness = AgentHarness(profileStore: TestHome.profileStore()), panel = RightPanelModel(), nav = NavigationModel()
        assistant.attach(store: store, harness: harness, panel: panel, nav: nav)

        assistant.handle("Vamos al espacio de Boys")
        #expect(assistant.log.last?.text.hasPrefix("¿") == true)
        #expect(store.state.ui.selectedWorkspaceID == nil)
        assistant.handle("Vibevoice")
        #expect(store.selectedWorkspace?.name == "Vibevoice")
        // Learned: next time it goes straight there.
        store.goHome()
        assistant.handle("Vamos al espacio de Boys")
        #expect(store.selectedWorkspace?.name == "Vibevoice")
        assistant.handle("lista los proyectos")
        #expect(assistant.log.last?.text == "Tus 2 proyectos: Vibevoice y NVoice.")
    }
}

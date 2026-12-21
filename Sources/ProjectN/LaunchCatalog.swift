import Foundation

/// The choices offered in a pane's Model / Effort / Permissions menus, and how each maps to CLI flags.
enum LaunchCatalog {
    struct Choice: Identifiable, Hashable {
        var id: String { value }
        let value: String
        let label: String
        var detail: String? = nil
        var dangerous = false
        var older = false
    }

    // MARK: Claude

    /// Known at build time: only used until the account's own list has been read once (see `ModelCatalog`).
    static let builtInClaudeModels: [Choice] = [
        Choice(value: "claude-fable-5-2", label: "Fable 5.2", detail: "Most capable"),
        Choice(value: "claude-opus-5-6", label: "Opus 5.6"),
        Choice(value: "claude-sonnet-5-6", label: "Sonnet 5.6"),
        Choice(value: "claude-haiku-5-5", label: "Haiku 5.5", detail: "Fastest"),
        Choice(value: "claude-opus-5-5", label: "Opus 5.5", older: true),
        Choice(value: "claude-sonnet-5-5", label: "Sonnet 5.5", older: true),
        Choice(value: "claude-fable-5-1", label: "Fable 5.1", older: true),
        Choice(value: "claude-fable-5", label: "Fable 5", older: true),
        Choice(value: "claude-opus-5", label: "Opus 5", older: true),
        Choice(value: "claude-sonnet-5", label: "Sonnet 5", older: true),
        Choice(value: "claude-opus-4-8", label: "Opus 4.8", older: true),
        Choice(value: "claude-opus-4-7", label: "Opus 4.7", older: true),
        Choice(value: "claude-opus-4-6", label: "Opus 4.6", older: true),
        Choice(value: "claude-sonnet-4-6", label: "Sonnet 4.6", older: true),
        Choice(value: "claude-sonnet-4-5", label: "Sonnet 4.5", older: true),
        Choice(value: "claude-haiku-4-5", label: "Haiku 4.5", older: true),
    ]

    /// What the Claude menus offer: the newest version of each family first, the rest marked `older`.
    struct ClaudeMenu {
        var models: [Choice]
        /// Claude Code's aliases ("opus") point at the latest version of each family.
        var aliases: [String: String]
        /// Efforts per model id; an empty list = the model has no effort setting.
        var efforts: [String: [String]]
        var allEfforts: [String]

        static let builtIn = ClaudeMenu(models: builtInClaudeModels, efforts: [:])

        private init(models: [Choice], efforts: [String: [String]]) {
            self.models = models
            self.efforts = efforts
            aliases = Dictionary(models.filter { !$0.older }.map {
                (ModelCatalog.familyAndVersion($0.value).0.replacingOccurrences(of: "claude-", with: ""), $0.value)
            }, uniquingKeysWith: { a, _ in a })
            allEfforts = knownClaudeEfforts
            for e in models.flatMap({ efforts[$0.value] ?? [] }) where !allEfforts.contains(e) { allEfforts.append(e) }
        }

        init(listing: [ModelCatalog.Model]) {
            let newest = ModelCatalog.featured(listing, limit: .max)
            let details = ["claude-fable": "Most capable", "claude-haiku": "Fastest"]
            func choice(_ m: ModelCatalog.Model, older: Bool) -> Choice {
                let label = m.label.hasPrefix("Claude ") ? String(m.label.dropFirst("Claude ".count)) : m.label
                return Choice(value: undatedClaudeModel(m.id), label: label,
                              detail: older ? nil : details[ModelCatalog.familyAndVersion(m.id).0], older: older)
            }
            self.init(models: newest.map { choice($0, older: false) }
                        + listing.filter { !newest.contains($0) }.map { choice($0, older: true) },
                      efforts: Dictionary(listing.map { (undatedClaudeModel($0.id), $0.efforts) }, uniquingKeysWith: { a, _ in a }))
        }
    }

    private static let claudeMenuLock = NSLock()
    nonisolated(unsafe) private static var currentClaudeMenu = ClaudeMenu.builtIn

    /// Set by `ModelCatalog.shared` whenever it has a newer list. Read from views and background code alike.
    static var claudeMenu: ClaudeMenu {
        get { claudeMenuLock.withLock { currentClaudeMenu } }
        set { claudeMenuLock.withLock { currentClaudeMenu = newValue } }
    }

    static var claudeModels: [Choice] { claudeMenu.models }

    /// "claude-haiku-4-5-20251001" → "claude-haiku-4-5", the id Claude Code and saved panes use. Ids with only a
    /// major version keep their date ("claude-opus-4-20250514" has no undated "claude-opus-4").
    static func undatedClaudeModel(_ id: String) -> String {
        guard ModelCatalog.familyAndVersion(id).1.count >= 2 else { return id }
        return id.replacingOccurrences(of: "-[0-9]{8}$", with: "", options: .regularExpression)
    }

    static func normalizeClaudeModel(_ m: String) -> String {
        let base = m.replacingOccurrences(of: "[1m]", with: "")
        return claudeMenu.aliases[base.lowercased()] ?? base
    }

    /// Effort levels in order, low → high. Levels the account's list adds later go after them.
    static let knownClaudeEfforts = ["low", "medium", "high", "xhigh", "max"]
    static var claudeEfforts: [String] { claudeMenu.allEfforts }

    /// Efforts `model` accepts (all of them when the model isn't in the list).
    static func claudeEfforts(for model: String?) -> [String] {
        let menu = claudeMenu
        return model.flatMap { menu.efforts[undatedClaudeModel($0)] } ?? menu.allEfforts
    }

    /// `effort` if it's supported, else the closest supported level below it, else the lowest one.
    static func closestEffort(_ effort: String, in supported: [String]) -> String {
        guard !supported.isEmpty, !supported.contains(effort) else { return effort }
        let order = claudeEfforts
        guard let i = order.firstIndex(of: effort) else { return supported.contains("medium") ? "medium" : supported[0] }
        return order[..<i].last { supported.contains($0) } ?? supported[0]
    }

    static let claudePermissions: [Choice] = [
        Choice(value: "manual", label: "Ask", detail: "Ask before edits and commands"),
        Choice(value: "acceptEdits", label: "Accept edits", detail: "Edit files without asking"),
        Choice(value: "plan", label: "Plan", detail: "Read-only planning"),
        Choice(value: "auto", label: "Auto mode", detail: "Claude decides what needs approval"),
        Choice(value: "dontAsk", label: "Don't ask", detail: "Deny anything not pre-approved"),
        Choice(value: "bypassPermissions", label: "Bypass all", detail: "Skip every permission check", dangerous: true),
    ]

    static func claudeArgs(_ o: LaunchOptions) -> [String] {
        var a: [String] = []
        if let m = o.model { a += ["--model", m] }
        if let e = o.effort { a += ["--effort", e] }
        if let p = o.permission {
            if p == "bypassPermissions" { a.append("--dangerously-skip-permissions") }
            else { a += ["--permission-mode", p] }
        }
        return a
    }

    // MARK: Codex

    struct CodexModel: Hashable {
        let slug: String
        let efforts: [String]
    }

    /// From Codex's own models cache; falls back to the configured model.
    nonisolated(unsafe) private static var codexCache: (path: String, mtime: Date?, checked: Date, models: [CodexModel])?

    /// Cached: views call this on every redraw (several times per pane), so the file's modification date is
    /// checked at most every few seconds and the file is only re-read when it changed.
    static func codexModels(settings: AppSettings) -> [CodexModel] {
        let url = SessionDiscovery.codexHome(settings).appendingPathComponent("models_cache.json")
        let now = Date()
        if let c = codexCache, c.path == url.path, now.timeIntervalSince(c.checked) < 5 { return c.models }
        let mtime = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        if let c = codexCache, c.path == url.path, c.mtime == mtime {
            codexCache?.checked = now
            return c.models
        }
        let models = loadCodexModels(url: url, settings: settings)
        codexCache = (url.path, mtime, now, models)
        return models
    }

    private static func loadCodexModels(url: URL, settings: AppSettings) -> [CodexModel] {
        if let data = try? Data(contentsOf: url),
           let obj = try? JSONSerialization.jsonObject(with: data) {
            let list = (obj as? [String: Any])?["models"] as? [[String: Any]] ?? (obj as? [[String: Any]]) ?? []
            let models = list.compactMap { m -> CodexModel? in
                guard let slug = (m["slug"] as? String) ?? (m["id"] as? String) else { return nil }
                if (m["visibility"] as? String) == "hide" || slug.contains("auto-review") { return nil }
                let efforts = (m["supported_reasoning_levels"] as? [[String: Any]])?.compactMap { $0["effort"] as? String } ?? []
                return CodexModel(slug: slug, efforts: efforts)
            }
            if !models.isEmpty { return models }
        }
        if let cfg = codexConfigValue("model", settings: settings) { return [CodexModel(slug: cfg, efforts: ["low", "medium", "high", "xhigh"])] }
        return []
    }

    static func codexConfigValue(_ key: String, settings: AppSettings) -> String? {
        let url = SessionDiscovery.codexHome(settings).appendingPathComponent("config.toml")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("[") { break }   // only top-level keys
            let parts = t.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, parts[0] == key { return parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) }
        }
        return nil
    }

    static let codexPermissions: [Choice] = [
        Choice(value: "read-only", label: "Read only", detail: "Sandboxed, can't write files"),
        Choice(value: "workspace", label: "Workspace", detail: "Write in the project, ask for the rest"),
        Choice(value: "workspace-auto", label: "Workspace, no prompts", detail: "Write in the project, never ask"),
        Choice(value: "full", label: "Full access", detail: "No sandbox, no approvals", dangerous: true),
    ]

    static func codexArgs(_ o: LaunchOptions) -> [String] {
        var a: [String] = []
        if let m = o.model { a += ["-m", m] }
        if let e = o.effort { a += ["-c", "model_reasoning_effort=\"\(e)\""] }
        switch o.permission {
        case "read-only": a += ["-s", "read-only", "-a", "on-request"]
        case "workspace": a += ["-s", "workspace-write", "-a", "on-request"]
        case "workspace-auto": a += ["-s", "workspace-write", "-a", "never"]
        case "full": a.append("--dangerously-bypass-approvals-and-sandbox")
        default: break
        }
        return a
    }

    // MARK: Cursor

    /// Models from `cursor-agent models` (needs a signed-in account), cached; "auto" until it has been read.
    nonisolated(unsafe) private static var cursorCache: [Choice]?
    nonisolated(unsafe) private static var cursorLoading = false
    private static let cursorFallback = [Choice(value: "auto", label: "Auto", detail: "Cursor picks the model")]

    static func cursorModels(settings: AppSettings) -> [Choice] {
        if let c = cursorCache, !c.isEmpty { return c }
        refreshCursorModels(settings: settings)
        return cursorFallback
    }

    /// Reads Cursor's list again, only if something has already asked for it (it starts the CLI).
    static func refreshCursorModelsIfUsed(settings: AppSettings) {
        if cursorCache != nil { refreshCursorModels(settings: settings) }
    }

    /// Reads the account's model list in the background (the CLI talks to Cursor's servers).
    static func refreshCursorModels(settings: AppSettings) {
        guard !cursorLoading else { return }
        cursorLoading = true
        DispatchQueue.global(qos: .utility).async {
            let out = runCursor(["models"], settings: settings, timeout: 20) ?? ""
            let models = parseCursorModels(out)
            DispatchQueue.main.async {
                if !models.isEmpty, models != cursorCache {
                    cursorCache = models
                    ModelCatalog.shared.objectWillChange.send()   // redraw open menus
                }
                cursorLoading = false
            }
        }
    }

    /// Lines look like `gpt-5 - GPT-5` or `sonnet-4.5 - Claude 4.5 Sonnet (current)`.
    static func parseCursorModels(_ out: String) -> [Choice] {
        var seen = Set<String>()
        var list: [Choice] = []
        for raw in out.components(separatedBy: .newlines) {
            let line = raw.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            guard let r = line.range(of: " - ") else { continue }
            let slug = String(line[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
            guard !slug.isEmpty, !slug.contains(" "), seen.insert(slug).inserted else { continue }
            let name = String(line[r.upperBound...])
                .replacingOccurrences(of: "\\s*\\((current|default)\\)", with: "", options: [.regularExpression, .caseInsensitive])
                .trimmingCharacters(in: .whitespaces)
            list.append(Choice(value: slug, label: name.isEmpty ? slug : name))
        }
        return list
    }

    /// Runs the Cursor CLI through the login shell (so ~/.local/bin is on PATH) and returns its output.
    /// `firstLineOnly` stops as soon as a line arrives — `create-chat` prints the id and then keeps running.
    nonisolated static func runCursor(_ args: [String], settings: AppSettings, timeout: TimeInterval, firstLineOnly: Bool = false) -> String? {
        let shell = settings.shell.isEmpty ? "/bin/zsh" : settings.shell
        let command = (Shell.split(settings.cursorCommand) + args).map(Shell.quote).joined(separator: " ")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: shell)
        p.arguments = ["-l", "-c", command]
        p.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        let buffer = OutputBuffer()
        let done = DispatchSemaphore(value: 0)
        pipe.fileHandleForReading.readabilityHandler = { h in
            let chunk = h.availableData
            if chunk.isEmpty { h.readabilityHandler = nil; done.signal(); return }
            if buffer.append(chunk), firstLineOnly { h.readabilityHandler = nil; done.signal() }
        }
        do { try p.run() } catch { return nil }
        _ = done.wait(timeout: .now() + timeout)
        if p.isRunning { p.terminate() }
        return String(data: buffer.data, encoding: .utf8)
    }

    /// Thread-safe output collector; `append` returns true once a full line has arrived.
    private final class OutputBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var bytes = Data()
        var data: Data { lock.lock(); defer { lock.unlock() }; return bytes }
        func append(_ chunk: Data) -> Bool {
            lock.lock(); defer { lock.unlock() }
            bytes.append(chunk)
            return bytes.contains(UInt8(ascii: "\n"))
        }
    }

    /// A new, empty Cursor chat bound to a pane (so it can be resumed after a restart).
    nonisolated static func createCursorChat(settings: AppSettings) -> String? {
        guard let out = runCursor(["create-chat"], settings: settings, timeout: 15, firstLineOnly: true) else { return nil }
        let pattern = "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"
        return out.range(of: pattern, options: .regularExpression).map { String(out[$0]).lowercased() }
    }

    static let cursorPermissions: [Choice] = [
        Choice(value: "manual", label: "Ask", detail: "Ask before commands not on your allowlist"),
        Choice(value: "plan", label: "Plan", detail: "Read-only planning, no edits"),
        Choice(value: "ask", label: "Q&A", detail: "Read-only questions and explanations"),
        Choice(value: "force", label: "Run everything", detail: "Allow every command unless denied", dangerous: true),
    ]

    static func cursorArgs(_ o: LaunchOptions) -> [String] {
        var a: [String] = []
        if let m = o.model, m != "auto" { a += ["--model", m] }
        switch o.permission {
        case "plan": a += ["--mode", "plan"]
        case "ask": a += ["--mode", "ask"]
        case "force": a.append("--force")
        default: break
        }
        return a
    }

    /// Model from ~/.cursor/cli-config.json if the user chose one in the CLI, else "auto".
    static func cursorConfiguredModel() -> String {
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cursor/cli-config.json")
        let cfg = (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        if let m = cfg["model"] as? [String: Any], let id = (m["modelId"] ?? m["id"]) as? String, !id.isEmpty { return id }
        if let m = cfg["model"] as? String, !m.isEmpty { return m }
        return "auto"
    }

    // MARK: Explicit values (no "Default")

    /// What each CLI would use on its own, resolved to concrete values from its config files.
    static func resolvedDefaults(_ tool: Tool, settings: AppSettings) -> LaunchOptions {
        switch tool {
        case .claude:
            let file = SessionDiscovery.claudeConfigDir(settings).appendingPathComponent("settings.json")
            let cfg = (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            let model = normalizeClaudeModel((cfg["model"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "opus")
            // Per-model effort (modelSettings) wins over the global effortLevel, like in Claude Code.
            let perModel = ((cfg["modelSettings"] as? [String: Any])?[model] as? [String: Any])?["effortLevel"] as? String
            let effort = [perModel, cfg["effortLevel"] as? String].compactMap { $0 }.first { claudeEfforts.contains($0) } ?? "medium"
            let mode = (cfg["permissions"] as? [String: Any])?["defaultMode"] as? String
            // With an auto-mode configuration Claude Code starts sessions in auto mode.
            let permission: String
            if let mode, claudePermissions.contains(where: { $0.value == mode }) { permission = mode }
            else if mode == "default" { permission = "manual" }
            else { permission = cfg["autoMode"] != nil ? "auto" : "manual" }
            return LaunchOptions(model: model, effort: effort, permission: permission)
        case .codex:
            let models = codexModels(settings: settings)
            let model = codexConfigValue("model", settings: settings) ?? models.first?.slug ?? "gpt-5"
            let supported = models.first { $0.slug == model }?.efforts ?? []
            let effort = codexConfigValue("model_reasoning_effort", settings: settings)
                ?? (supported.contains("medium") ? "medium" : supported.first) ?? "medium"
            let sandbox = codexConfigValue("sandbox_mode", settings: settings)
            let approval = codexConfigValue("approval_policy", settings: settings)
            let permission: String
            switch (sandbox, approval) {
            case ("danger-full-access", _): permission = "full"
            case ("read-only", _): permission = "read-only"
            case (_, "never"): permission = "workspace-auto"
            default: permission = "workspace"
            }
            return LaunchOptions(model: model, effort: effort, permission: permission)
        case .cursor:
            // Cursor Agent has no reasoning-effort setting.
            return LaunchOptions(model: cursorConfiguredModel(), effort: "", permission: "manual")
        case .terminal:
            return LaunchOptions()
        }
    }

    /// Fills any unset field with the resolved concrete value.
    static func explicit(_ o: LaunchOptions, tool: Tool, settings: AppSettings) -> LaunchOptions {
        var o = o
        if tool == .claude, let m = o.model { o.model = normalizeClaudeModel(m) }
        guard tool != .terminal, o.model == nil || o.effort == nil || o.permission == nil else { return o }
        let d = resolvedDefaults(tool, settings: settings)
        return LaunchOptions(model: o.model ?? d.model, effort: o.effort ?? d.effort, permission: o.permission ?? d.permission)
    }

    // MARK: Picking by name (Assistant)

    static var claudeModelChoices: [Choice] {
        let menu = claudeMenu
        return menu.models + menu.aliases.map { Choice(value: $0.value, label: $0.key) }.sorted { $0.label < $1.label }
    }

    /// Models a pane of `tool` can be opened with, as (id, spoken name). Claude also answers to its family names
    /// ("opus" = the newest Opus).
    static func modelChoices(for tool: Tool, settings: AppSettings) -> [Choice] {
        switch tool {
        case .claude: return claudeModelChoices
        case .codex: return codexModels(settings: settings).map { Choice(value: $0.slug, label: $0.slug) }
        case .cursor: return cursorModels(settings: settings)
        case .terminal: return []
        }
    }

    /// Efforts a pane of `tool` (with `model`) accepts; empty = no effort setting.
    static func efforts(for tool: Tool, model: String?, settings: AppSettings) -> [String] {
        switch tool {
        case .claude: return claudeEfforts(for: model)
        case .codex:
            let models = codexModels(settings: settings)
            let m = model ?? explicit(settings.codexDefaults, tool: .codex, settings: settings).model
            let e = models.first { $0.slug == m }?.efforts ?? []
            return e.isEmpty ? ["minimal", "low", "medium", "high", "xhigh"] : e
        case .cursor, .terminal: return []
        }
    }

    static func modelLabel(_ value: String, tool: Tool) -> String {
        switch tool {
        case .claude: return claudeModels.first { $0.value == undatedClaudeModel(value) }?.label ?? value
        case .cursor: return value == "auto" ? "Auto" : value
        default: return value
        }
    }

    // MARK: Labels

    static func summary(_ o: LaunchOptions, tool: Tool, settings: AppSettings) -> (model: String, effort: String, permission: String) {
        guard tool != .terminal else { return ("", "", "") }
        let x = explicit(o, tool: tool, settings: settings)
        let perms = permissions(for: tool)
        let p = x.permission.map { v in perms.first { $0.value == v }?.label ?? v } ?? ""
        return (modelLabel(x.model ?? "", tool: tool), x.effort ?? "", p)
    }

    static func permissions(for tool: Tool) -> [Choice] {
        switch tool {
        case .claude: return claudePermissions
        case .codex: return codexPermissions
        case .cursor: return cursorPermissions
        case .terminal: return []
        }
    }
}

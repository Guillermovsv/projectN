import AppKit
import Foundation

/// The models (and the efforts each supports) that a runtime can actually use right now.
///
/// - Claude Code: `GET /v1/models` with the login Claude Code keeps in the Keychain (same credential and host
///   as the usage meter: only sent to api.anthropic.com). Each model reports which effort levels it supports.
///   Cached in ~/.projectn/agents/claude-models.json; the built-in catalog is only a fallback when offline.
/// - Codex CLI: Codex's own `models_cache.json` (slug + supported reasoning levels), re-read when Codex changes it.
/// - Cursor: `cursor-agent models`.
///
/// `shared` also feeds `LaunchCatalog.claudeMenu` (the chat box menus, the Assistant, dictation), and `start`
/// keeps everything current while ProjectN stays open.
@MainActor
final class ModelCatalog: ObservableObject {
    struct Model: Codable, Hashable, Identifiable {
        var id: String
        var label: String
        /// Supported effort levels, low → high. Empty = the model has no effort setting.
        var efforts: [String]
    }

    enum Source: String, Codable { case live, cache, builtIn, codexCache, none }

    struct Listing: Codable {
        var models: [Model]
        var source: Source
        var fetchedAt: Date?
        var error: String?
    }

    static let shared = ModelCatalog(feedsMenus: true)

    @Published private(set) var claude = Listing(models: [], source: .none) { didSet { updateMenus() } }
    @Published private(set) var refreshing = false

    private var cacheURL: URL { AgentStore.dir.appendingPathComponent("claude-models.json") }

    /// Only `shared` changes the app-wide menus (tests make their own catalogs).
    private let feedsMenus: Bool
    private var lastRefresh: Date?
    private var timer: Timer?
    private var activation: NSObjectProtocol?

    init(feedsMenus: Bool = false) {
        self.feedsMenus = feedsMenus
        if let cached = AppHome.load(Listing.self, from: cacheURL), !cached.models.isEmpty {
            claude = Listing(models: cached.models, source: .cache, fetchedAt: cached.fetchedAt)
        } else {
            claude = Self.builtInClaude()
        }
        updateMenus()   // property observers don't run during init
    }

    private func updateMenus() {
        guard feedsMenus, claude.source == .live || claude.source == .cache, !claude.models.isEmpty else { return }
        LaunchCatalog.claudeMenu = LaunchCatalog.ClaudeMenu(listing: claude.models)
    }

    /// Reads the lists now, every half hour, and when you come back to ProjectN after a while, so new models show
    /// up without restarting or updating the app.
    func start(settings: @escaping @MainActor () -> AppSettings) {
        guard timer == nil else { return }
        refresh()
        let update: @MainActor (TimeInterval) -> Void = { [weak self] age in
            guard let self, self.isStale(after: age) else { return }
            self.refresh()
            LaunchCatalog.refreshCursorModelsIfUsed(settings: settings())
        }
        let t = Timer(timeInterval: 30 * 60, repeats: true) { _ in MainActor.assumeIsolated { update(60) } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        activation = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { update(10 * 60) }
        }
    }

    /// After a failed read (offline, expired login) a minute is enough to try again.
    private func isStale(after age: TimeInterval) -> Bool {
        guard let lastRefresh else { return true }
        return Date().timeIntervalSince(lastRefresh) >= (claude.error == nil ? age : min(age, 60))
    }

    func listing(for runtime: AgentRuntime, settings: AppSettings) -> Listing {
        switch runtime {
        case .claudeCode: return claude
        case .codexCLI:
            let models = LaunchCatalog.codexModels(settings: settings).map {
                Model(id: $0.slug, label: $0.slug, efforts: $0.efforts)
            }
            return Listing(models: models, source: models.isEmpty ? .none : .codexCache,
                           error: models.isEmpty ? "Codex hasn't cached its model list yet. Open a Codex pane once." : nil)
        case .cursorCLI:
            let models = LaunchCatalog.cursorModels(settings: settings).map { Model(id: $0.value, label: $0.label, efforts: []) }
            return Listing(models: models, source: .builtIn)
        }
    }

    func model(_ id: String, runtime: AgentRuntime, settings: AppSettings) -> Model? {
        let models = listing(for: runtime, settings: settings).models
        let id = runtime == .claudeCode ? Self.claudeID(id, in: models) : id
        return models.first { $0.id == id }
    }

    /// The id in `models` that `name` stands for: an alias ("opus" = the newest Opus there) or an id saved
    /// without its date. Anything else is returned as it is.
    nonisolated static func claudeID(_ name: String, in models: [Model]) -> String {
        let base = name.replacingOccurrences(of: "[1m]", with: "")
        if let m = featured(models, limit: .max).first(where: { familyAndVersion($0.id).0 == "claude-" + base.lowercased() }) { return m.id }
        if models.contains(where: { $0.id == base }) { return base }
        return models.first { LaunchCatalog.undatedClaudeModel($0.id) == base }?.id ?? base
    }

    /// The newest model of each family (at most `limit`): what the picker shows before "More models".
    /// Claude families come as Fable, Opus, Sonnet, Haiku; others (Codex) keep the listing's order.
    nonisolated static func featured(_ models: [Model], limit: Int = 4) -> [Model] {
        var best: [String: (model: Model, version: [Int])] = [:]
        var order: [String] = []
        for m in models {
            let (family, version) = familyAndVersion(m.id)
            if let b = best[family] {
                if b.version.lexicographicallyPrecedes(version) { best[family] = (m, version) }
            } else {
                best[family] = (m, version)
                order.append(family)
            }
        }
        let claude = ["claude-fable", "claude-opus", "claude-sonnet", "claude-haiku"]
        let sorted = order.enumerated().sorted {
            (claude.firstIndex(of: $0.element) ?? claude.count, $0.offset) < (claude.firstIndex(of: $1.element) ?? claude.count, $1.offset)
        }
        return sorted.prefix(limit).compactMap { best[$0.element]?.model }
    }

    /// "claude-opus-4-8" → ("claude-opus", [4, 8]); "gpt-6.2-sol" → ("gpt-sol", [6, 2]). Date stamps are ignored.
    nonisolated static func familyAndVersion(_ id: String) -> (String, [Int]) {
        var family: [Substring] = [], version: [Int] = []
        for part in id.split(separator: "-") {
            let numbers = part.split(separator: ".").map { Int($0) }
            if numbers.allSatisfy({ $0 != nil }) {
                if part.count < 8 { version += numbers.compactMap { $0 } }
            } else {
                family.append(part)
            }
        }
        return (family.joined(separator: "-"), version)
    }

    /// Replaces the Claude listing (tests, or a list obtained elsewhere).
    func setClaudeListing(_ listing: Listing) { claude = listing }

    /// Refreshes the Claude list from the API (no-op if one is in flight).
    func refresh() {
        guard !refreshing else { return }
        refreshing = true
        lastRefresh = Date()
        Task {
            let result = await Self.fetchClaude()
            switch result {
            case .success(let models):
                claude = Listing(models: models, source: .live, fetchedAt: Date())
                AppHome.save(claude, to: cacheURL)
            case .failure(let e):
                claude.error = e.message
            }
            refreshing = false
        }
    }

    private static func builtInClaude() -> Listing {
        let models = LaunchCatalog.builtInClaudeModels.map { Model(id: $0.value, label: $0.label, efforts: LaunchCatalog.knownClaudeEfforts) }
        return Listing(models: models, source: .builtIn, error: "Using the built-in list until the live list loads.")
    }

    struct FetchError: Error { let message: String }

    nonisolated static func fetchClaude() async -> Result<[Model], FetchError> {
        guard let token = UsageModel.claudeAccessToken() else {
            return .failure(FetchError(message: "Not signed in to Claude Code"))
        }
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/models?limit=100")!)
        req.timeoutInterval = 15
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.setValue("ProjectN", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else { return .failure(FetchError(message: "Model list: HTTP \(code)")) }
            let models = parseClaudeModels(data)
            return models.isEmpty ? .failure(FetchError(message: "Model list was empty")) : .success(models)
        } catch {
            return .failure(FetchError(message: error.localizedDescription))
        }
    }

    /// `{"data":[{"id","display_name","capabilities":{"effort":{"supported":true,"low":{"supported":true},…}}}]}`
    nonisolated static func parseClaudeModels(_ data: Data) -> [Model] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["data"] as? [[String: Any]] else { return [] }
        return list.compactMap { m in
            guard let id = m["id"] as? String else { return nil }
            let effort = (m["capabilities"] as? [String: Any])?["effort"] as? [String: Any]
            var efforts: [String] = []
            if (effort?["supported"] as? Bool) == true {
                let supported = (effort ?? [:]).filter { ($0.value as? [String: Any])?["supported"] as? Bool == true }.map(\.key)
                // Levels newer than this build are kept too, after the known ones.
                efforts = LaunchCatalog.knownClaudeEfforts.filter(supported.contains)
                    + supported.filter { !LaunchCatalog.knownClaudeEfforts.contains($0) }.sorted()
            }
            let label = (m["display_name"] as? String) ?? LaunchCatalog.builtInClaudeModels.first { $0.value == id }?.label ?? id
            return Model(id: id, label: label, efforts: efforts)
        }
    }
}

/// Outcome of validating a profile's model/effort right before a launch.
struct ModelResolution: Equatable {
    var model: String
    var effort: String?
    var notes: [String] = []
}

extension ModelCatalog {
    /// Validates provider/runtime/model/effort. An unsupported effort is dropped with a note
    /// ("High, when the model supports it"); an unknown model is an error unless the list is only a fallback.
    func resolve(_ profile: AgentProfile, settings: AppSettings) -> Result<ModelResolution, AgentHarnessError> {
        guard profile.runtime.providers.contains(profile.provider) else {
            return .failure(.invalidRuntime("\(profile.runtime.label) can't use provider \(profile.provider.label)."))
        }
        let listing = self.listing(for: profile.runtime, settings: settings)
        let requested = profile.runtime == .claudeCode ? Self.claudeID(profile.model, in: listing.models) : profile.model
        guard !requested.isEmpty else { return .failure(.modelUnavailable(model: "(none)", available: listing.models.map(\.id))) }
        var res = ModelResolution(model: requested, effort: profile.effort)
        if profile.runtime == .cursorCLI { return .success(ModelResolution(model: requested, effort: nil)) }
        if profile.provider == .other {
            // A compatible endpoint configured in the CLI itself: its models aren't in the vendor's list.
            res.notes.append("Model \(requested) is served by a custom provider and wasn't verified.")
            return .success(res)
        }
        if let m = listing.models.first(where: { $0.id == requested }) {
            if let e = profile.effort, !m.efforts.contains(e) {
                res.effort = nil
                res.notes.append(m.efforts.isEmpty ? "\(m.label) has no effort setting; using its default."
                                                   : "\(m.label) doesn't support effort “\(e)”; using its default.")
            }
        } else if listing.source == .live || listing.source == .cache || listing.source == .codexCache {
            // An authoritative list exists and doesn't contain it.
            return .failure(.modelUnavailable(model: requested, available: listing.models.map(\.id)))
        } else if profile.provider != .other {
            // Only the built-in fallback is known (offline): let the CLI decide, but say so.
            res.notes.append("Couldn't verify \(requested) against the live model list.")
        }
        return .success(res)
    }
}

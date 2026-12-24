import Foundation

/// agents.json, and what keeps your agents from ever getting lost.
///
/// A launch that found the file missing or unreadable used to count as a fresh install, and saved an empty list over
/// it. Now:
///   - an agent only leaves the file when you delete it (`save(removed:)`): agents another copy of ProjectN added
///     are kept;
///   - every change of the list is backed up (backups/agents), and so is the file every 12 hours it's being saved and
///     when it's opened without a backup (the first launch after updating from a version that made none);
///   - a missing, damaged or emptied file is recovered from the newest backup;
///   - deleted agents can be restored from the backups (Agents → + → Restore Deleted Agents…).
struct AgentProfileStore {
    var file: URL = AgentStore.profilesFile
    static let maxBackups = 60
    static let backupEvery: TimeInterval = 12 * 3600

    var backupsDir: URL { file.deletingLastPathComponent().appendingPathComponent("backups/agents") }

    struct File: Codable {
        var version = 1
        var agents: [AgentProfile]
        var policy: AgentPolicy?
        /// Entries that couldn't be read (one damaged agent doesn't take the others with it).
        var damaged = 0

        init(agents: [AgentProfile], policy: AgentPolicy?) { self.agents = agents; self.policy = policy }

        private enum CodingKeys: String, CodingKey { case version, agents, policy }
        private struct Entry: Decodable {
            let agent: AgentProfile?
            init(from decoder: Decoder) throws { agent = try? AgentProfile(from: decoder) }
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = (try? c.decode(Int.self, forKey: .version)) ?? 1
            let entries = try c.decode([Entry].self, forKey: .agents)
            agents = entries.compactMap(\.agent)
            damaged = entries.count - agents.count
            policy = try? c.decode(AgentPolicy.self, forKey: .policy)
        }
    }

    enum Loaded {
        case saved(File)
        /// The file was missing, damaged or emptied by something else: this is its newest backup.
        case recovered(File, from: Date, why: String)
        /// No file and no backup: a fresh install.
        case fresh
    }

    struct Restorable: Identifiable {
        var id: UUID { agent.id }
        let agent: AgentProfile
        let savedAt: Date
    }

    // MARK: Load

    func load() -> Loaded {
        let backup = newestBackup()
        let exists = FileManager.default.fileExists(atPath: file.path)
        guard var saved = read(file) else {
            if exists { setAside() }
            guard let backup else { return .fresh }
            return .recovered(backup.file, from: backup.date, why: exists ? "agents.json couldn't be read" : "agents.json was missing")
        }
        // Every change made here updates the backup, so these differences aren't yours.
        if let backup, saved.agents.isEmpty, saved.damaged == 0, !backup.file.agents.isEmpty {
            return .recovered(backup.file, from: backup.date, why: "agents.json had been emptied")
        }
        if saved.damaged > 0 {
            setAside()
            let have = Set(saved.agents.map(\.id))
            let lost = (backup?.file.agents ?? []).filter { !have.contains($0.id) }
            if let backup, !lost.isEmpty {
                saved.agents += lost
                return .recovered(saved, from: backup.date, why: "part of agents.json was damaged")
            }
        }
        // Protected from the first launch on, not from your next edit: the version before this one left no backups.
        if !saved.agents.isEmpty, backup.map({ Set($0.file.agents.map(\.id)) != Set(saved.agents.map(\.id)) }) ?? true { copyToBackups() }
        return .saved(saved)
    }

    // MARK: Save

    /// Writes the list and returns what was written: `agents`, plus any in the file that you didn't delete.
    @discardableResult
    func save(_ agents: [AgentProfile], policy: AgentPolicy, removed: Set<UUID> = []) -> [AgentProfile] {
        var all = agents
        let old = read(file)
        if let old {
            let have = Set(agents.map(\.id))
            all += old.agents.filter { !have.contains($0.id) && !removed.contains($0.id) }
        } else if FileManager.default.fileExists(atPath: file.path) {
            setAside()
        }
        let ids = Set(all.map(\.id))
        let newest = backupFiles().first
        if let old, !old.agents.isEmpty {
            let stale = newest.map { Date().timeIntervalSince($0.date) > Self.backupEvery } ?? true
            if stale || !Set(old.agents.map(\.id)).isSubset(of: ids) { copyToBackups() }
        }
        guard let data = try? JSONEncoder.app.encode(File(agents: all, policy: policy)) else { return all }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        } catch {
            AuditLog.record("agents.save_failed", ["error": error.localizedDescription])
            return all
        }
        if newestBackup().map({ Set($0.file.agents.map(\.id)) != ids }) ?? !all.isEmpty { copyToBackups() }
        prune()
        return all
    }

    // MARK: Backups

    /// Agents in the backups that aren't in `current`, each as it was last saved, most recent first.
    func restorable(notIn current: [AgentProfile]) -> [Restorable] {
        var seen = Set(current.map(\.id))
        var out: [Restorable] = []
        for b in backupFiles() + legacyBackups() {
            for a in read(b.url)?.agents ?? [] where seen.insert(a.id).inserted {
                out.append(Restorable(agent: a, savedAt: b.date))
            }
        }
        return out
    }

    private func read(_ url: URL) -> File? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder.app.decode(File.self, from: $0) }
    }

    private func newestBackup() -> (file: File, date: Date)? {
        for b in backupFiles() { if let f = read(b.url) { return (f, b.date) } }
        return nil
    }

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return f
    }()

    /// Newest first.
    private func backupFiles() -> [(url: URL, date: Date)] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: backupsDir.path)) ?? []
        return names.compactMap { n -> (URL, Date)? in
            guard n.hasPrefix("agents-"), n.hasSuffix(".json"),
                  let d = Self.stamp.date(from: String(n.dropFirst(7).dropLast(5))) else { return nil }
            return (backupsDir.appendingPathComponent(n), d)
        }
        .sorted { $0.1 > $1.1 }
    }

    /// Copies made by hand next to the file (agents.json.bak-…).
    private func legacyBackups() -> [(url: URL, date: Date)] {
        let dir = file.deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { $0.hasPrefix(file.lastPathComponent + ".") }.map { n in
            let url = dir.appendingPathComponent(n)
            let date = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
            return (url, date ?? .distantPast)
        }
        .sorted { $0.1 > $1.1 }
    }

    private func makeBackupsDir() {
        try? FileManager.default.createDirectory(at: backupsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    private func copyToBackups() {
        makeBackupsDir()
        // Two in the same millisecond: the later one gets the next.
        var date = Date()
        if let last = backupFiles().first?.date, date <= last.addingTimeInterval(0.001) { date = last.addingTimeInterval(0.002) }
        try? FileManager.default.copyItem(at: file, to: backupsDir.appendingPathComponent("agents-\(Self.stamp.string(from: date)).json"))
    }

    /// Keeps a file that can't be read before it's written over (nothing reads it back; it's there for you).
    private func setAside() {
        makeBackupsDir()
        // Loading keeps it and the save that follows would again: one copy of the same contents is enough.
        let kept = ((try? FileManager.default.contentsOfDirectory(atPath: backupsDir.path)) ?? []).filter { $0.hasPrefix("damaged-") }
        if kept.contains(where: { FileManager.default.contentsEqual(atPath: file.path, andPath: backupsDir.appendingPathComponent($0).path) }) { return }
        let to = backupsDir.appendingPathComponent("damaged-\(Self.stamp.string(from: Date())).json")
        if (try? FileManager.default.copyItem(at: file, to: to)) == nil { try? FileManager.default.moveItem(at: file, to: to) }
    }

    private func prune() {
        for b in backupFiles().dropFirst(Self.maxBackups) { try? FileManager.default.removeItem(at: b.url) }
    }
}

/// Before a new version of ProjectN reads your data for the first time, the files it could change are copied to
/// ~/.projectn/backups/versions/<date>-<version you're leaving>. Keys and tokens (secrets.json) aren't copied.
enum VersionBackup {
    static let files = ["agents.json", "state.json", "settings.json", "integrations.json", "canvas.json", "mcp.json"]
    static let kept = 8

    /// Once per launch, whoever loads first.
    static let once: Void = {
        guard let commit = AppVersion.commit, let build = AppVersion.build else { return }
        run(root: AppHome.root, version: "\(build)-\(commit)")
    }()

    static func run(root: URL, version: String, now: Date = Date()) {
        let fm = FileManager.default
        let dir = root.appendingPathComponent("backups/versions")
        let marker = dir.appendingPathComponent("last-version")
        let last = try? String(contentsOf: marker, encoding: .utf8)
        guard last != version else { return }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd-HHmmss"
        let to = dir.appendingPathComponent("\(f.string(from: now))-\(last ?? "before")")
        let have = files.filter { fm.fileExists(atPath: root.appendingPathComponent($0).path) }
        if !have.isEmpty {
            try? fm.createDirectory(at: to, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            for n in have { try? fm.copyItem(at: root.appendingPathComponent(n), to: to.appendingPathComponent(n)) }
        }
        try? version.write(to: marker, atomically: true, encoding: .utf8)
        let all = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.first?.isNumber == true }.sorted(by: >)
        for old in all.dropFirst(kept) { try? fm.removeItem(at: dir.appendingPathComponent(old)) }
    }
}

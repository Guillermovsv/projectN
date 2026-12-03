import Foundation

/// What an agent with Full access is still refused. It never asks for permission, so these aren't questions: the call
/// fails with the reason and the agent carries on. Only what can't be undone and is never part of a task:
/// deleting outside its project, and commands that need your password or stop the Mac.
enum FullAccess {
    static func refusal(_ command: String, _ ctx: ApprovalPolicy.Context) -> String? {
        refusal(ApprovalPolicy.stripHeredocs(command), ctx, depth: 0)
    }

    private static let deletes: Set<String> = ["rm", "rmdir", "unlink", "shred", "srm", "trash", "truncate"]

    private static func refusal(_ command: String, _ ctx: ApprovalPolicy.Context, depth: Int) -> String? {
        guard depth < 4 else { return nil }
        for inner in ApprovalPolicy.substitutions(command) {
            if let why = refusal(inner, ctx, depth: depth + 1) { return why }
        }
        var local = ctx
        var variables = ["HOME": NSHomeDirectory(), "PWD": ctx.cwd ?? ctx.projectPath]
        for raw in ApprovalPolicy.segments(command) {
            let segment = ApprovalPolicy.expand(raw, variables)
            ApprovalPolicy.noteAssignments(segment, &variables)
            var words = Shell.split(segment)
            while let w = words.first, w.contains("="), !w.hasPrefix("-"), !w.hasPrefix("/") { words.removeFirst() }
            while let w = words.first, ["command", "time", "nohup", "exec", "builtin", "env", "xargs", "then", "do", "else", "{", "("].contains(w) { words.removeFirst() }
            guard let first = words.first else { continue }
            let cmd = (first as NSString).lastPathComponent
            let args = Array(words.dropFirst())
            if cmd == "cd", let dir = args.first, !dir.hasPrefix("-") {
                local.cwd = CommandFacts.resolve(dir, local.cwd ?? ctx.projectPath)
                variables["PWD"] = local.cwd
            }
            if ["sudo", "su", "doas"].contains(cmd) {
                return "this needs the user's password, which nobody can type here. Do it without administrator rights, or say in your answer what the user has to run."
            }
            if ["shutdown", "reboot", "halt"].contains(cmd) || (cmd == "diskutil" && args.contains { $0.lowercased().contains("erase") || $0.lowercased() == "partitiondisk" }) {
                return "this would stop or erase the user's Mac."
            }
            if ["sh", "bash", "zsh"].contains(cmd), let i = args.firstIndex(where: { $0.hasPrefix("-") && $0.hasSuffix("c") }), args.indices.contains(i + 1),
               let why = refusal(args[i + 1], local, depth: depth + 1) { return why }
            if cmd == "eval", let why = refusal(args.joined(separator: " "), local, depth: depth + 1) { return why }

            let isFind = cmd == "find" && args.contains { ["-delete", "rm", "unlink", "rmdir"].contains($0) }
            guard deletes.contains(cmd) || isFind else { continue }
            let recursive = isFind || args.contains { $0 == "--recursive" || ($0.hasPrefix("-") && !$0.hasPrefix("--") && $0.lowercased().contains("r")) }
            // find's folders come before its first test (-name, -type…).
            let paths = isFind ? Array(args.prefix { !$0.hasPrefix("-") }) : args.filter { !$0.hasPrefix("-") }
            for p in paths {
                if p.contains("$") || p.contains("`") {
                    // An empty variable turns `rm -rf "$DIR/"` into `rm -rf /`.
                    if recursive { return "it deletes a folder through a variable whose value can't be checked (\(p)). Write the full path instead." }
                    continue
                }
                if outOfBounds(p, local, emptying: isFind) { return "it deletes something outside this project (\(p)). Only the project's own files and temporary files can be deleted." }
            }
        }
        return nil
    }

    /// Outside the project and the temporary folders, or the whole project folder itself.
    private static func outOfBounds(_ path: String, _ ctx: ApprovalPolicy.Context, emptying: Bool) -> Bool {
        // `rm -rf ~/x/*` deletes what's in ~/x.
        let wild = path.hasSuffix("/*") || path == "*"
        let target = wild ? (path == "*" ? "." : String(path.dropLast(2))) : path
        let p = PathGuard.canonical(ApprovalPolicy.absolute(target.isEmpty ? "/" : target, ctx))
        if ApprovalPolicy.harmlessPath(p) || ApprovalPolicy.isDevice(p) { return false }
        let root = PathGuard.canonical(ctx.projectPath)
        if p == root { return !emptying }
        if p == root + "/.git" { return true }   // the project's whole history
        return !p.hasPrefix(root + "/")
    }
}

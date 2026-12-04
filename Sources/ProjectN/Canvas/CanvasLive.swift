import AppKit
import SwiftUI

/// The agents' round logos, taken from their apps on this Mac; a coloured circle with a symbol when one isn't installed.
@MainActor
enum ToolLogo {
    private static var cache: [Tool: NSImage?] = [:]

    private static func appIcon(_ tool: Tool) -> NSImage? {
        if let known = cache[tool] { return known }
        let ids: [String]
        switch tool {
        case .claude: ids = ["com.anthropic.claudefordesktop"]
        case .codex: ids = ["com.openai.chat", "com.openai.codex"]
        case .cursor: ids = ["com.todesktop.230313mzl4w4u92"]
        case .terminal: ids = []
        }
        let names: [Tool: [String]] = [.claude: ["Claude"], .codex: ["ChatGPT", "Codex"], .cursor: ["Cursor"]]
        let url = ids.lazy.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.first
            ?? (names[tool] ?? []).lazy.map { URL(fileURLWithPath: "/Applications/\($0).app") }.first { FileManager.default.fileExists(atPath: $0.path) }
        let icon = url.map { NSWorkspace.shared.icon(forFile: $0.path) }
        cache[tool] = icon
        return icon
    }

    static func image(_ tool: Tool, size: Double) -> NSImage {
        let icon = appIcon(tool)
        return NSImage(size: NSSize(width: size, height: size), flipped: false) { r in
            MainActor.assumeIsolated {
                NSGraphicsContext.current?.saveGraphicsState()
                NSBezierPath(ovalIn: r).addClip()
                if let icon {
                    // App icons leave a margin around their tile.
                    icon.draw(in: r.insetBy(dx: -r.width * 0.15, dy: -r.height * 0.15))
                } else {
                    (tool == .terminal ? AppTheme.hex(0x3A3D44) : NSColor(toolColor(tool))).setFill()
                    r.fill()
                    if let symbol = NSImage(systemSymbolName: tool.symbol, accessibilityDescription: tool.label)?
                        .withSymbolConfiguration(.init(pointSize: r.width * 0.5, weight: .semibold).applying(.init(paletteColors: [.white]))) {
                        symbol.draw(in: CGRect(x: r.midX - symbol.size.width / 2, y: r.midY - symbol.size.height / 2, width: symbol.size.width, height: symbol.size.height))
                    }
                }
                NSGraphicsContext.current?.restoreGraphicsState()
            }
            return true
        }
    }
}

/// "Ask N" in the dock. Conversations with the assistant and dictation both happen right here: no panel, no window.
struct CanvasAsk: View {
    @EnvironmentObject var assistant: AssistantController
    @EnvironmentObject var panel: RightPanelModel
    @ObservedObject var orb: AssistantOrbModel
    @ObservedObject var dictation = NVoiceController.shared.dictation
    let compact: Bool

    var body: some View {
        let dictating = dictation.phase != .idle
        let active = dictating || orb.phase != .idle
        let glow = dictating ? dictation.accent[1] : color
        HStack(spacing: 10) {
            if !dictating {
                AssistantOrbButton(orb: orb, size: 24, showCaption: false) { assistant.toggleListening() }
                    .frame(width: 30, height: 30)
            }
            if dictating {
                dictationContent
            } else if active {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(title).fontWeight(.semibold)
                        CanvasWave(orb: orb, color: color)
                    }
                    Text(line).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                }
                .frame(width: compact ? 200 : 300, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { panel.show(.assistant) }
                .help(line)
                Button { assistant.stopAll(reason: "click") } label: { Image(systemName: "xmark") }
                    .buttonStyle(ChromeButtonStyle()).help("End the conversation")
            } else {
                if !compact {
                    Button { panel.show(.assistant) } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Ask N").fontWeight(.semibold)
                            Text("Talk ⌥⌘A · Dictate \(dictation.hotkeyLabel)").font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                        }
                        .frame(width: 170, alignment: .leading).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).handCursor()
                }
                Button { assistant.toggleListening() } label: {
                    Label("Talk", systemImage: "mic.fill").fixedSize().padding(.horizontal, 8).frame(height: 26)
                        .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.07)))
                }
                .buttonStyle(.plain).handCursor().help("Talk to the assistant (⌥⌘A)")
                Button { NVoiceController.shared.toggleDictation() } label: {
                    Group {
                        if compact { Image(systemName: "waveform") } else { Label("Dictate", systemImage: "waveform") }
                    }
                    .fixedSize().padding(.horizontal, 8).frame(height: 26)
                    .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.07)))
                }
                .buttonStyle(.plain).handCursor().help("Dictate where you're typing (\(dictation.hotkeyLabel))")
            }
        }
        .padding(.horizontal, 8).frame(height: 42)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color(nsColor: CanvasStyle.bar)))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(active ? glow.opacity(0.85) : Color.primary.opacity(0.1), lineWidth: active ? 1.5 : 1))
        .shadow(color: active ? glow.opacity(0.45) : .clear, radius: 14)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: orb.phase)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: dictation.phase)
        .fixedSize()
    }

    /// The same wave and steps as the floating dictation widget.
    @ViewBuilder private var dictationContent: some View {
        HStack(spacing: 10) {
            Image(systemName: dictation.enhance ? "sparkles" : "mic.fill").font(.system(size: 13, weight: .semibold))
                .foregroundStyle(LinearGradient(colors: dictation.accent, startPoint: .top, endPoint: .bottom))
                .frame(width: 30, height: 30)
            // Only as wide as what it says.
            Group {
                switch dictation.phase {
                case .recording: Waveform(levels: dictation.levels, colors: dictation.accent)
                case .transcribing, .enhancing:
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(dictation.phase == .enhancing ? "Enhancing…" : "Transcribing…").fontWeight(.semibold)
                    }
                case .done: Label("Done", systemImage: "checkmark").fontWeight(.semibold)
                case .error(let message):
                    Label(message, systemImage: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(.orange)
                        .lineLimit(2).frame(width: 220, alignment: .leading).help(message)
                case .idle: EmptyView()
                }
            }
            .fixedSize().frame(height: 30)
            if dictation.phase == .recording {
                Button { NVoiceController.shared.toggleDictation() } label: { Image(systemName: "checkmark") }
                    .buttonStyle(ChromeButtonStyle()).help("Finish and paste")
                Button { NVoiceController.shared.discardDictation() } label: { Image(systemName: "xmark") }
                    .buttonStyle(ChromeButtonStyle()).help("Discard (esc)")
            }
        }
    }

    private var title: String {
        switch orb.phase {
        case .idle: return "Ask N"
        case .listening: return "Listening"
        case .thinking: return "Thinking"
        case .speaking: return "N"
        }
    }

    private var color: Color {
        switch orb.phase {
        case .idle: return .appAccent
        case .listening: return Color(red: 0.2, green: 0.75, blue: 1)
        case .thinking: return Color(red: 0.75, green: 0.45, blue: 0.95)
        case .speaking: return Color(red: 0.25, green: 0.85, blue: 0.7)
        }
    }

    /// The latest thing said, by either of you.
    private var line: String {
        let last = assistant.log.last
        if orb.phase == .listening, last?.fromUser != true, last?.notice != true { return "Speak — pause when you're done" }
        return last?.text.replacingOccurrences(of: "\n", with: " ") ?? ""
    }
}

/// Bars that follow the voice. Drawn only while a conversation is on.
private struct CanvasWave: View {
    @ObservedObject var orb: AssistantOrbModel
    let color: Color

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 24)) { time in
            let t = time.date.timeIntervalSinceReferenceDate
            let level = orb.phase == .thinking ? 0.25 : max(0.15, Double(orb.level) * exp(-time.date.timeIntervalSince(orb.levelAt) * 5) * 1.6)
            HStack(spacing: 2) {
                ForEach(0..<9, id: \.self) { i in
                    Capsule().fill(color).frame(width: 2.5, height: 3 + 10 * min(level, 1) * abs(sin(t * 7 + Double(i) * 0.9)))
                }
            }
            .frame(height: 14)
        }
    }
}

/// The inbox button: what the agents are doing right now. Its popover is the activity monitor.
struct CanvasInboxLabel: View {
    @EnvironmentObject var store: Store

    var body: some View {
        // Working and idle change without the Store announcing it.
        TimelineView(.periodic(from: .now, by: 1)) { time in
            let agents = store.agents
            let waiting = agents.filter { store.needsInputIDs.contains($0.id) }
            let working = agents.filter { $0.runtime?.activity == .working }
            let idle = agents.filter { $0.runtime?.activity == .idle }.count
            HStack(spacing: 8) {
                if !waiting.isEmpty {
                    Image(systemName: "tray.full.fill").foregroundStyle(Color(nsColor: CanvasStyle.amber))
                        .opacity(Int(time.date.timeIntervalSinceReferenceDate) % 2 == 0 ? 1 : 0.45)
                } else if !working.isEmpty {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "tray")
                }
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text("Inbox").fontWeight(.semibold)
                        count(waiting.count, CanvasStyle.amber)
                        count(working.count, CanvasStyle.green)
                    }
                    Text(waiting.first.map { "\(store.paneTitle($0.pane)) needs you" }
                         ?? working.first.map { "\(store.paneTitle($0.pane)) working" + (working.count > 1 ? " +\(working.count - 1)" : "") }
                         ?? (idle > 0 ? "\(idle) idle" : "nothing running"))
                        .font(.system(size: 10, design: .monospaced)).lineLimit(1)
                        .foregroundStyle(waiting.isEmpty ? Color.secondary : Color(nsColor: CanvasStyle.amber))
                }
                .frame(width: 140, alignment: .leading)
            }
        }
    }

    @ViewBuilder private func count(_ n: Int, _ color: NSColor) -> some View {
        if n > 0 {
            Text("\(n)").font(.system(size: 9.5, weight: .bold)).foregroundStyle(.black)
                .padding(.horizontal, 4).background(Capsule().fill(Color(nsColor: color)))
        }
    }
}

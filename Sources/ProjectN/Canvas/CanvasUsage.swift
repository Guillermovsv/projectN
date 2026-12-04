import SwiftUI

/// Plan usage beside the inbox: a ring per agent on the board, filled with how much of its busiest window is used.
struct CanvasUsage: View {
    @EnvironmentObject var usage: UsageModel
    let tools: [Tool]
    @ViewState private var shown = false

    var body: some View {
        Button { shown.toggle() } label: {
            HStack(spacing: 10) { ForEach(tools) { UsageRing(tool: $0, window: usage.usage(for: $0).highest) } }
                .padding(.horizontal, 10).frame(height: 42)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).handCursor()
        .popover(isPresented: $shown, arrowEdge: .top) {
            if let first = tools.first { UsageDetails(tool: first, others: tools).environmentObject(usage) }
        }
    }
}

private struct UsageRing: View {
    let tool: Tool
    let window: UsageModel.Window?

    var body: some View {
        let percent = window?.percent ?? 0
        ZStack {
            Circle().stroke(Color.primary.opacity(0.14), lineWidth: 3)
            Circle().trim(from: 0, to: min(max(percent / 100, 0), 1))
                .stroke(usageColor(percent), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text(window == nil ? "–" : "\(Int(min(100, max(0, percent)).rounded()))")
                .font(.system(size: 11, weight: .bold).monospacedDigit())
        }
        .frame(width: 31, height: 31)
        .overlay(alignment: .bottomTrailing) { ToolIcon(tool: tool, size: 13).offset(x: 4, y: 3) }
        .padding(.trailing, 2)
        .help(window.map { "\(tool.label): \(usagePercentText($0.percent)) of the \($0.label) limit used" } ?? "\(tool.label): no usage data yet")
        .animation(.easeOut(duration: 0.3), value: percent)
    }
}

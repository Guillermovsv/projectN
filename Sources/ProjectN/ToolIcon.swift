import SwiftUI

/// An agent's round logo, wherever a pane's tool is shown.
struct ToolIcon: View {
    let tool: Tool
    var size: CGFloat = 14

    var body: some View {
        Image(nsImage: ToolLogo.image(tool, size: size)).accessibilityLabel(tool.label)
    }
}

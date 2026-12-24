import AppKit
import Foundation
import SwiftUI
import Testing
@testable import ProjectN

/// The real list in a real window: typing, ⇥ and ⏎ go through AppKit's field editor.
@Suite(.serialized)
@MainActor
struct ProjectSwitcherKeysTests {
    private final class Other: NSView { override var acceptsFirstResponder: Bool { true } }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(30)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(condition())
    }

    @Test func typeCompleteAndEnterOpensTheProject() async throws {
        _ = TestHome.url
        _ = NSApplication.shared
        AppHome.bootstrap()
        AppHome.save(PersistedState(), to: AppHome.stateFile)
        let store = Store()
        defer { store.terminateAll() }
        func folder(_ name: String) throws -> URL {
            let url = TestHome.projects.appendingPathComponent("keys-\(UUID())/\(name)")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        let wanted = store.addProject(url: try folder("Client Finder"))
        _ = store.addProject(url: try folder("Florina"))
        let nav = NavigationModel()
        nav.switchMode(.workspaces)
        nav.openSwitcher()
        let root = ProjectSwitcherView().environmentObject(store)
            .environmentObject(AgentHarness(catalog: ModelCatalog(), profileStore: TestHome.profileStore())).environmentObject(nav)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        // Stands in for the terminal that has the keyboard when ⌘K is pressed.
        let terminal = Other(frame: .zero)
        content.addSubview(terminal)
        window.contentView = content
        window.makeFirstResponder(terminal)
        let host = NSHostingView(rootView: root)
        host.frame = content.bounds
        content.addSubview(host)

        var field: SwitcherField.Field? { (window.firstResponder as? NSTextView)?.delegate as? SwitcherField.Field }
        try await waitUntil { field != nil }
        let editor = try #require(window.firstResponder as? NSTextView)
        editor.insertText("cli", replacementRange: editor.selectedRange())
        try await Task.sleep(for: .milliseconds(700))
        if let shot = ProcessInfo.processInfo.environment["SWITCHER_SHOT"], let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: shot))
        }
        // In a full run the main thread can be busy with other tests: the list may not have caught up at the first ⇥.
        var nextTab = Date()
        try await waitUntil {
            if editor.string == "cli", Date() >= nextTab {
                editor.doCommand(by: #selector(NSResponder.insertTab(_:)))
                nextTab = Date().addingTimeInterval(1)
            }
            return editor.string == "Client Finder"
        }
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await waitUntil { !nav.showSwitcher }
        #expect(store.selectedWorkspace?.projectIDs == [wanted.id])
    }
}

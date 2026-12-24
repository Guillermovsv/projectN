import AppKit
import Foundation
import SwiftUI
import Testing
@testable import ProjectN

/// The parts of a drag AppKit gives a view.
private final class FakeDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    let window: NSWindow
    init(_ pb: NSPasteboard, _ window: NSWindow) { draggingPasteboard = pb; self.window = window }
    var draggingDestinationWindow: NSWindow? { window }
    var draggingSourceOperationMask: NSDragOperation { [.copy, .generic] }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}

@Suite(.serialized)
@MainActor
struct FileDropTests {
    private func views(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap { views($0) } }

    /// Drop targets inside the window that you can't see: AppKit would hand them your files all the same.
    private func invisibleTargets(in host: NSView) -> [String] {
        views(host).filter { v in
            guard !v.registeredDraggedTypes.isEmpty, !v.isHiddenOrHasHiddenAncestor,
                  v.convert(v.bounds, to: nil).intersects(host.convert(host.bounds, to: nil)) else { return false }
            return sequence(first: v, next: { $0.superview }).contains { $0.alphaValue == 0 }
        }.map { "\(type(of: $0)) \($0.convert($0.bounds, to: nil))" }
    }

    @Test func dropsReachOnlyWhatIsOnScreenAndTheChatBoxAttaches() async throws {
        _ = TestHome.url
        _ = NSApplication.shared
        AppHome.bootstrap()
        var settings = AppSettings()
        settings.shell = "/bin/sh"
        settings.claudeCommand = "/usr/bin/true"
        settings.isolateClaudeConfig = true
        settings.voiceEnabled = false
        settings.notificationSound = false
        AppHome.save(settings, to: AppHome.settingsFile)
        AppHome.save(PersistedState(), to: AppHome.stateFile)
        let store = Store()
        defer { store.terminateAll() }
        let dir = TestHome.projects.appendingPathComponent("drop-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("photo.png")
        try Data([1, 2, 3]).write(to: file)
        let project = store.addProject(url: dir)
        let workspace = store.createWorkspace(name: "Drop", projectIDs: [project.id])
        let pane = try #require(store.addPane(tool: .claude, in: workspace.id, space: workspace.spaces[0].id))
        store.selectWorkspace(workspace.id)
        let harness = AgentHarness(catalog: ModelCatalog(), profileStore: TestHome.profileStore())
        if harness.profiles.isEmpty { harness.saveProfile(.projectManager()) }
        let nav = NavigationModel()
        nav.switchMode(.workspaces)
        nav.selectedAgentID = harness.profiles.first?.id
        let panel = RightPanelModel()
        panel.visible = false
        let root = RootView().environmentObject(store).environmentObject(panel).environmentObject(UsageModel())
            .environmentObject(UpdateModel()).environmentObject(nav).environmentObject(harness)
            .environmentObject(SlackConnector()).environmentObject(AssistantController())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: root)
        window.contentView = host
        window.orderBack(nil)
        var chatBox: PromptInput.InputTextView? { views(host).lazy.compactMap { $0 as? PromptInput.InputTextView }.first }
        let deadline = Date().addingTimeInterval(10)
        while chatBox == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        try await Task.sleep(for: .seconds(1))

        for mode in [NavigationModel.Mode.workspaces, .agents, .workspaces] {
            nav.switchMode(mode)
            try await Task.sleep(for: .seconds(1))
            #expect(invisibleTargets(in: host) == [], "\(mode)")
        }

        let box = try #require(chatBox)
        func drop(_ write: (NSPasteboard) -> Void) async throws -> [URL] {
            let pb = NSPasteboard(name: .init("drop-\(UUID())"))
            defer { pb.releaseGlobally() }
            pb.clearContents()
            write(pb)
            store.composer(pane.id).attachments = []
            let drag = FakeDrag(pb, window)
            #expect(box.draggingEntered(drag) == .copy)
            #expect(box.prepareForDragOperation(drag) && box.performDragOperation(drag))
            box.concludeDragOperation(drag)
            try await Task.sleep(for: .milliseconds(200))
            return store.composer(pane.id).attachments
        }
        let dropped = try await drop { $0.writeObjects([file as NSURL]) }
        #expect(dropped.map(\.lastPathComponent) == ["photo.png"])
        #expect(store.composer(pane.id).text.isEmpty)
        // A picture that isn't a file yet is saved first.
        let png = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)?
            .representation(using: .png, properties: [:]))
        let picture = try #require(try await drop { $0.setData(png, forType: .png) }.first)
        #expect(picture.path.hasPrefix(FileDrop.folder.path))
        let saved = try Data(contentsOf: picture)
        #expect(saved == png)

        // The same picture dropped on the pane (SwiftUI's side).
        store.composer(pane.id).attachments = []
        let provider = NSItemProvider(item: png as NSData, typeIdentifier: "public.png")
        #expect(PaneDrop.handle([provider], pane: pane, workspaceID: workspace.id, store: store))
        let until = Date().addingTimeInterval(5)
        while store.composer(pane.id).attachments.isEmpty, Date() < until { try await Task.sleep(for: .milliseconds(20)) }
        #expect(store.composer(pane.id).attachments.first?.pathExtension == "png")
    }
}

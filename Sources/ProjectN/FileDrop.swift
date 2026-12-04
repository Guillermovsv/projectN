import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Files and pictures dragged into ProjectN. A picture that isn't a file yet (dragged out of a web page or Photos,
/// or the screenshot thumbnail) is saved under `~/.projectn/drops`, so there is always a path to give the agent.
enum FileDrop {
    static let types: [UTType] = [.fileURL, .image]

    static var folder: URL { AppHome.root.appendingPathComponent("drops") }

    static func holds(_ p: NSItemProvider) -> Bool {
        types.contains { p.hasItemConformingToTypeIdentifier($0.identifier) }
    }

    /// `done` gets the file's path, on the main thread.
    static func load(_ p: NSItemProvider, done: @escaping @MainActor (URL) -> Void) {
        let finish = { (url: URL?) in
            guard let url else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { done(url) } }
        }
        if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            _ = p.loadObject(ofClass: URL.self) { url, _ in finish(url) }
        } else if let type = p.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .image) == true }) {
            let name = p.suggestedName
            _ = p.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
                finish(data.flatMap { save($0, name: name, ext: UTType(type)?.preferredFilenameExtension ?? "png") })
            }
        }
    }

    static func save(_ data: Data, name: String?, ext: String) -> URL? {
        let base = ((name ?? "Image") as NSString).deletingPathExtension.replacingOccurrences(of: "/", with: "-")
        let url = newFolder()?.appendingPathComponent("\(base.isEmpty ? "Image" : base).\(ext)")
        guard let url, (try? data.write(to: url)) != nil else { return nil }
        return url
    }

    /// One folder per drop, so files keep their names without overwriting each other.
    private static func newFolder() -> URL? {
        let url = folder.appendingPathComponent(String(UUID().uuidString.prefix(8)))
        return (try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)) == nil ? nil : url
    }

    // MARK: AppKit drags (views that are drop targets by themselves, like the chat box)

    static var pasteboardTypes: [NSPasteboard.PasteboardType] {
        [.fileURL, .png, .tiff] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
    }

    static func holds(_ pb: NSPasteboard) -> Bool {
        !fileURLs(pb).isEmpty || picture(pb) != nil || pb.canReadObject(forClasses: [NSFilePromiseReceiver.self], options: nil)
    }

    @MainActor
    static func load(_ pb: NSPasteboard, done: @escaping @MainActor (URL) -> Void) {
        let files = fileURLs(pb)
        if !files.isEmpty {
            files.forEach(done)
        } else if let (data, ext) = picture(pb) {
            if let url = save(data, name: nil, ext: ext) { done(url) }
        } else if let promises = pb.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver] {
            guard let into = newFolder() else { return }
            for promise in promises {
                promise.receivePromisedFiles(atDestination: into, operationQueue: OperationQueue()) { url, error in
                    guard error == nil else { return }
                    DispatchQueue.main.async { MainActor.assumeIsolated { done(url) } }
                }
            }
        }
    }

    private static func fileURLs(_ pb: NSPasteboard) -> [URL] {
        pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    /// A dragged picture's data. Not the preview some apps add next to dragged text (a web picture also has a link).
    private static func picture(_ pb: NSPasteboard) -> (Data, String)? {
        guard pb.availableType(from: [.string]) == nil || pb.availableType(from: [.URL]) != nil else { return nil }
        if let png = pb.data(forType: .png) { return (png, "png") }
        if let tiff = pb.data(forType: .tiff), let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            return (png, "png")
        }
        return nil
    }
}

/// Drop files or pictures here; shows what will happen while they hover.
private struct FileDropTarget: ViewModifier {
    let label: String
    let action: @MainActor (URL) -> Void
    @ViewState private var targeted = false

    func body(content: Content) -> some View {
        content
            .overlay { if targeted { DropHint(label: label) } }
            .onDrop(of: FileDrop.types, isTargeted: $targeted) { providers in
                let files = providers.filter(FileDrop.holds)
                files.forEach { FileDrop.load($0, done: action) }
                return !files.isEmpty
            }
    }
}

struct DropHint: View {
    let label: String

    var body: some View {
        RoundedRectangle(cornerRadius: 8)
            .fill(Color.appAccent.opacity(0.12))
            .overlay(
                Label(label, systemImage: "tray.and.arrow.down")
                    .font(.callout.weight(.semibold))
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Capsule().fill(.regularMaterial))
            )
            .allowsHitTesting(false)
    }
}

extension View {
    func fileDropTarget(_ label: String, action: @escaping @MainActor (URL) -> Void) -> some View {
        modifier(FileDropTarget(label: label, action: action))
    }
}

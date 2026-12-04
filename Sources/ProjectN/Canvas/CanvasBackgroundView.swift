import AppKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

/// Copies of the chosen backgrounds, in ~/.projectn/backgrounds.
enum CanvasBackgroundFiles {
    /// The one that comes with the app: Philips Galle after Pieter Bruegel, "The Alchemist", c. 1558 (National Gallery
    /// of Art, CC0).
    static let engraving: URL? = [
        Bundle.main.resourceURL?.appendingPathComponent("Canvas/engraving.jpg"),
        // `swift run` / tests: the checkout's copy.
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../Canvas/engraving.jpg").standardizedFileURL,
    ].compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0.path) }

    static var dir: URL { AppHome.root.appendingPathComponent("backgrounds") }

    struct Unreadable: LocalizedError { var errorDescription: String? { "It isn't an image or video macOS can read." } }

    static func importFile(_ source: URL) async throws -> (CanvasBackground.Kind, String) {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let type = UTType(filenameExtension: source.pathExtension)
        let id = UUID().uuidString
        if type?.conforms(to: .image) == true {
            guard let image = CGImageSourceCreateWithURL(source as CFURL, nil), CGImageSourceGetCount(image) > 0 else { throw Unreadable() }
            let animated = CGImageSourceGetCount(image) > 1 && type?.conforms(to: .heic) != true
            if animated {
                // As a video: one decoded frame at a time, in hardware, instead of every frame in memory.
                try await convert(source, to: dir.appendingPathComponent(id + ".mp4"))
                return (.video, id + ".mp4")
            }
            let name = id + "." + source.pathExtension
            try FileManager.default.copyItem(at: source, to: dir.appendingPathComponent(name))
            return (.image, name)
        }
        guard try await !AVURLAsset(url: source).loadTracks(withMediaType: .video).isEmpty else { throw Unreadable() }
        let name = id + "." + source.pathExtension
        try FileManager.default.copyItem(at: source, to: dir.appendingPathComponent(name))
        return (.video, name)
    }

    static func convert(_ source: URL, to out: URL) async throws {
        guard let src = CGImageSourceCreateWithURL(source as CFURL, nil), let first = CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw Unreadable() }
        let w = max(first.width / 2 * 2, 2), h = max(first.height / 2 * 2, 2)
        let writer = try AVAssetWriter(outputURL: out, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? Unreadable() }
        writer.startSession(atSourceTime: .zero)
        var time = 0.0
        for i in 0..<CGImageSourceGetCount(src) {
            while !input.isReadyForMoreMediaData, writer.status == .writing { try await Task.sleep(for: .milliseconds(5)) }
            guard writer.status == .writing, let pool = adaptor.pixelBufferPool else { throw writer.error ?? Unreadable() }
            try autoreleasepool {
                var buffer: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
                guard let buffer, let frame = CGImageSourceCreateImageAtIndex(src, i, nil) else { throw Unreadable() }
                CVPixelBufferLockBaseAddress(buffer, [])
                let c = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
                c?.setFillColor(.black)
                c?.fill(CGRect(x: 0, y: 0, width: w, height: h))
                c?.draw(frame, in: CGRect(x: 0, y: 0, width: w, height: h))
                CVPixelBufferUnlockBaseAddress(buffer, [])
                adaptor.append(buffer, withPresentationTime: CMTime(seconds: time, preferredTimescale: 600))
            }
            time += delay(src, i)
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: time, preferredTimescale: 600))
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? Unreadable() }
    }

    private static func delay(_ src: CGImageSource, _ i: Int) -> Double {
        let props = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [String: Any] ?? [:]
        for (dict, key) in [(kCGImagePropertyGIFDictionary, kCGImagePropertyGIFDelayTime), (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGDelayTime),
                            (kCGImagePropertyWebPDictionary, kCGImagePropertyWebPDelayTime)] {
            if let d = (props[dict as String] as? [String: Any])?[key as String] as? Double, d > 0.015 { return d }
        }
        return 0.1
    }
}

/// What's behind the windows. Stays put while you pan and zoom. Everything it holds goes away with the view.
final class CanvasBackgroundView: NSView {
    private let gradient = CAGradientLayer(), picture = CALayer(), dim = CALayer()
    private var playerLayer: AVPlayerLayer?
    private var player: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    private var settings = CanvasBackground()
    private var loadedFile: String?
    private var loadedPicture: URL?
    private var loadedPixels = 0.0
    private var observers: [NSObjectProtocol] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        picture.contentsGravity = .resizeAspectFill
        dim.backgroundColor = .black
        for l in [gradient, picture, dim] as [CALayer] {
            l.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull(), "opacity": NSNull()]
            layer?.addSublayer(l)
        }
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
                     NSWindow.didChangeOcclusionStateNotification, .NSProcessInfoPowerStateDidChange] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updatePlayback() }
            })
        }
    }

    required init?(coder: NSCoder) { nil }
    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        for l in [gradient, picture, dim, playerLayer].compactMap({ $0 }) { l.frame = bounds }
        loadPictureIfNeeded()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stopVideo() } else { apply(settings) }
    }

    func apply(_ b: CanvasBackground) {
        settings = b
        let t = AppTheme.current, accent = t.accent.usingColorSpace(.sRGB) ?? t.accent
        let base = (t.window ?? t.termBackground).usingColorSpace(.sRGB) ?? t.termBackground
        gradient.colors = [base.blended(withFraction: 0.22, of: accent) ?? base, base, base.blended(withFraction: 0.3, of: .black) ?? base].map(\.cgColor)
        gradient.startPoint = CGPoint(x: 0, y: 1)
        gradient.endPoint = CGPoint(x: 1, y: 0)
        dim.opacity = b.kind == .theme ? 0 : Float(b.dim)
        if pictureURL == nil { picture.contents = nil }
        if b.kind != .video || b.file != loadedFile { stopVideo() }
        loadedFile = b.file
        if pictureURL != loadedPicture { loadedPixels = 0; loadedPicture = pictureURL }
        loadPictureIfNeeded()
        if b.kind == .video, player == nil, window != nil { startVideo() }
        updatePlayback()
    }

    private var pictureURL: URL? {
        switch settings.kind {
        case .engraving: return CanvasBackgroundFiles.engraving
        case .image: return settings.file.map { CanvasBackgroundFiles.dir.appendingPathComponent($0) }
        default: return nil
        }
    }

    /// Decoded at the size it's shown, never the file's: a 48-megapixel photo would take ~190 MB.
    private func loadPictureIfNeeded() {
        let pixels = max(bounds.width, bounds.height) * (window?.backingScaleFactor ?? 1)
        guard let url = pictureURL, pixels > 0, pixels > loadedPixels * 1.1 else { return }
        loadedPixels = pixels
        Task { [weak self] in
            let image = await Task.detached { Self.decode(url, filling: pixels) }.value
            if let self, self.pictureURL == url { self.picture.contents = image }
        }
    }

    nonisolated static func decode(_ url: URL, filling pixels: Double) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(src, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: pixels,
        ] as CFDictionary)
    }

    private func startVideo() {
        guard let file = settings.file else { return }
        let item = AVPlayerItem(url: CanvasBackgroundFiles.dir.appendingPathComponent(file))
        let k = window?.backingScaleFactor ?? 1
        if bounds.width > 0 { item.preferredMaximumResolution = CGSize(width: bounds.width * k, height: bounds.height * k) }
        item.preferredForwardBufferDuration = 2
        let player = AVQueuePlayer()
        player.isMuted = true
        player.preventsDisplaySleepDuringVideoPlayback = false
        looper = AVPlayerLooper(player: player, templateItem: item)
        let l = AVPlayerLayer(player: player)
        l.videoGravity = .resizeAspectFill
        l.frame = bounds
        layer?.insertSublayer(l, below: dim)
        self.player = player
        playerLayer = l
    }

    private func stopVideo() {
        looper?.disableLooping()
        player?.pause()
        player?.removeAllItems()
        playerLayer?.removeFromSuperlayer()
        looper = nil; player = nil; playerLayer = nil
    }

    private func updatePlayback() {
        guard let player else { return }
        let hidden = window?.occlusionState.contains(.visible) != true || (settings.pauseInBackground && !NSApp.isActive)
        if hidden || ProcessInfo.processInfo.isLowPowerModeEnabled || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { player.pause() } else { player.play() }
    }
}

import AppKit
import AVFoundation
import AVKit
import ImageIO
import UniformTypeIdentifiers

/// Copies of the chosen backgrounds, in ~/.projectn/backgrounds.
enum CanvasBackgroundFiles {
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
    /// The video playing now: a file's name or an address.
    private var playing: String?
    private var webVideo: CanvasWebVideo?
    private var itemWatch: NSKeyValueObservation?
    private var ended: NSObjectProtocol?
    private var resolving: Task<Void, Never>?
    /// The windows are out of the way and the video takes the mouse and keyboard.
    private(set) var interactive = false
    /// Controls for a video macOS plays itself; only while interactive.
    private var controls: AVPlayerView?
    /// You paused it, from the dock or while interacting: it stays paused.
    private(set) var pausedByYou = false {
        didSet { if pausedByYou != oldValue { pausedChanged?(pausedByYou) } }
    }
    var pausedChanged: ((Bool) -> Void)?
    private var wasPlaying = false
    /// A link in a site's player that wants a window of its own.
    var openLink: ((URL) -> Void)?
    private let problem = NSTextField(labelWithString: "")
    private var loadedPicture: URL?
    private var loadedPixels = 0.0
    private var observers: [NSObjectProtocol] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        picture.contentsGravity = .resizeAspectFill
        problem.textColor = .secondaryLabelColor
        problem.alignment = .center
        problem.isHidden = true
        dim.backgroundColor = .black
        for l in [gradient, picture, dim] as [CALayer] {
            l.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull(), "opacity": NSNull()]
            layer?.addSublayer(l)
        }
        addSubview(problem)
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
                     NSWindow.didChangeOcclusionStateNotification, .NSProcessInfoPowerStateDidChange] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updatePlayback() }
            })
        }
    }

    required init?(coder: NSCoder) { nil }
    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    override func hitTest(_ point: NSPoint) -> NSView? { interactive ? super.hitTest(point) : nil }

    func setInteractive(_ on: Bool) {
        guard on != interactive else { return }
        interactive = on
        if on {
            wasPlaying = pausedByYou || player.map { $0.timeControlStatus != .paused } ?? false
            pausedByYou = false
            showControls()
        } else {
            // Only if it was playing when you began: otherwise it was paused for you, not by you.
            pausedByYou = wasPlaying && player?.timeControlStatus == .paused
            controls?.player = nil
            controls?.removeFromSuperview()
            controls = nil
        }
        dim.opacity = dimming
        webVideo?.alphaValue = on ? 1 : 1 - settings.dim
        webVideo?.interact(on)
        updatePlayback()
        if on, let target = controls ?? webVideo?.web { window?.makeFirstResponder(target) }
        // A site's player tells whether you left it paused.
        if !on, let video = webVideo {
            video.leftPaused { [weak self, weak video] paused in
                guard let self, paused, !self.interactive, video === self.webVideo else { return }
                self.pausedByYou = true
                self.updatePlayback()
            }
        }
    }

    /// Play or pause from the dock.
    func setPaused(_ paused: Bool) {
        pausedByYou = paused
        updatePlayback()
        if !paused { webVideo?.resume() }
    }

    private func showControls() {
        guard interactive, controls == nil, let player else { return }
        let v = AVPlayerView(frame: bounds)
        v.controlsStyle = .floating
        v.videoGravity = .resizeAspect
        v.player = player
        addSubview(v, positioned: .below, relativeTo: problem)
        controls = v
    }

    private var dimming: Float {
        !interactive && [.image, .video, .url].contains(settings.kind) ? Float(settings.dim) : 0
    }

    override func layout() {
        super.layout()
        for l in [gradient, picture, dim, playerLayer].compactMap({ $0 }) { l.frame = bounds }
        webVideo?.frame = bounds
        controls?.frame = bounds
        problem.frame = CGRect(x: 20, y: bounds.height * 0.7, width: max(bounds.width - 40, 0), height: 20)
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
        // Blank is one flat colour.
        let shades = b.kind == .theme ? [base.blended(withFraction: 0.22, of: accent) ?? base, base, base.blended(withFraction: 0.3, of: .black) ?? base] : [base, base, base]
        gradient.colors = shades.map(\.cgColor)
        gradient.startPoint = CGPoint(x: 0, y: 1)
        gradient.endPoint = CGPoint(x: 1, y: 0)
        dim.opacity = dimming
        // A page sits above the layers, so it's dimmed by showing the black behind it.
        webVideo?.alphaValue = interactive ? 1 : 1 - b.dim
        if pictureURL == nil { picture.contents = nil }
        if wanted != playing { stopVideo() }
        loadedFile = b.file
        if pictureURL != loadedPicture { loadedPixels = 0; loadedPicture = pictureURL }
        loadPictureIfNeeded()
        if wanted != nil, playing == nil, window != nil { startVideo() }
        updatePlayback()
    }

    private var pictureURL: URL? {
        switch settings.kind {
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

    private var wanted: String? {
        switch settings.kind {
        case .video: return settings.file
        case .url: return settings.url
        default: return nil
        }
    }

    private func startVideo() {
        guard let wanted else { return }
        playing = wanted
        if settings.kind == .video { return play(CanvasBackgroundFiles.dir.appendingPathComponent(wanted)) }
        guard let stream = CanvasStream.of(wanted) else { return report("That address can't be played") }
        resolving = Task { [weak self] in
            let found = await CanvasStream.resolve(stream)
            guard let self, !Task.isCancelled, self.playing == wanted else { return }
            if case .media(let url) = found { self.play(url) } else { self.show(found) }
            self.updatePlayback()
        }
    }

    private func play(_ url: URL) {
        let item = AVPlayerItem(url: url)
        let k = window?.backingScaleFactor ?? 1
        if bounds.width > 0 { item.preferredMaximumResolution = CGSize(width: bounds.width * k, height: bounds.height * k) }
        item.preferredForwardBufferDuration = url.isFileURL ? 2 : 6
        let player = AVQueuePlayer()
        player.isMuted = true
        player.preventsDisplaySleepDuringVideoPlayback = false
        if url.isFileURL {
            looper = AVPlayerLooper(player: player, templateItem: item)
        } else {
            // From the network: started again at its end, if it has one (a live stream doesn't).
            player.insert(item, after: nil)
            player.actionAtItemEnd = .none
            ended = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak player] _ in
                MainActor.assumeIsolated { player?.seek(to: .zero); player?.play() }
            }
            itemWatch = item.observe(\.status) { [weak self] item, _ in
                guard item.status == .failed else { return }
                let why = item.error?.localizedDescription ?? "It can't be played"
                DispatchQueue.main.async { self?.report("This video can't be played: " + why) }
            }
        }
        let l = AVPlayerLayer(player: player)
        l.videoGravity = .resizeAspectFill
        l.frame = bounds
        layer?.insertSublayer(l, below: dim)
        self.player = player
        playerLayer = l
        showControls()
        startIfInteracting()
    }

    private func show(_ stream: CanvasStream) {
        let v = CanvasWebVideo(stream)
        v.frame = bounds
        v.alphaValue = interactive ? 1 : 1 - settings.dim
        v.openLink = { [weak self] in self?.openLink?($0) }
        if interactive { v.interact(true) }
        gradient.colors = [NSColor.black.cgColor, NSColor.black.cgColor]
        addSubview(v, positioned: .below, relativeTo: problem)
        webVideo = v
        startIfInteracting()
    }

    /// An address typed while you're using the video: it starts with your sound setting; after that it's yours.
    private func startIfInteracting() {
        guard interactive else { return }
        let sound = settings.sound == true, volume = min(max(settings.volume ?? 1, 0), 1)
        player?.isMuted = !sound
        player?.volume = Float(volume)
        player?.play()
        webVideo?.play(true, sound: sound, volume: volume)
    }

    private func report(_ text: String) {
        problem.stringValue = text
        problem.isHidden = false
    }

    private func stopVideo() {
        resolving?.cancel()
        controls?.player = nil
        controls?.removeFromSuperview()
        controls = nil
        pausedByYou = false
        looper?.disableLooping()
        player?.pause()
        player?.removeAllItems()
        playerLayer?.removeFromSuperlayer()
        webVideo?.close()
        if let ended { NotificationCenter.default.removeObserver(ended) }
        itemWatch = nil
        ended = nil; resolving = nil; webVideo = nil
        looper = nil; player = nil; playerLayer = nil
        playing = nil
        problem.isHidden = true
    }

    private func updatePlayback() {
        guard player != nil || webVideo != nil else { return }
        // Play, pause and sound are yours while you're interacting.
        if interactive { webVideo?.allowPlayback(); return }
        let hidden = window?.occlusionState.contains(.visible) != true || (settings.pauseInBackground && !NSApp.isActive)
        let on = !(hidden || ProcessInfo.processInfo.isLowPowerModeEnabled || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        let sound = settings.sound == true, volume = min(max(settings.volume ?? 1, 0), 1)
        player?.isMuted = !sound
        player?.volume = Float(volume)
        if on, !pausedByYou { player?.play() } else { player?.pause() }
        webVideo?.play(on && !pausedByYou, sound: sound, volume: volume)
    }
}

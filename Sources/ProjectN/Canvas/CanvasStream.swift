import AppKit
import AVFoundation
import WebKit

/// What an address typed as a background is: something macOS plays itself, or a page that plays it.
enum CanvasStream: Equatable {
    /// A video file or stream (MP4, MOV, HLS…), played from where it is.
    case media(URL)
    /// A site's own player: YouTube, Vimeo, Twitch.
    case embed(URL)
    /// Any other page, shown as it is.
    case page(URL)

    static let mediaExtensions: Set<String> = ["mp4", "m4v", "mov", "m3u8", "m3u", "ts"]

    static func of(_ text: String) -> CanvasStream? {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty, !typed.contains(" "),
              let url = URL(string: typed.contains("://") ? typed : "https://" + typed),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), let host = url.host?.lowercased(), host.contains(".") || host == "localhost" else { return nil }
        if mediaExtensions.contains(url.pathExtension.lowercased()) { return .media(url) }
        let query = Dictionary((URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).compactMap { q in q.value.map { (q.name, $0) } }, uniquingKeysWith: { a, _ in a })
        let path = url.pathComponents.filter { $0 != "/" }
        // Only letters, digits, - and _ ever reach a player's address.
        func clean(_ s: String?) -> String? { s.flatMap { !$0.isEmpty && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") } ? $0 : nil } }
        func site(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }

        if site("youtube.com") || site("youtu.be") || site("youtube-nocookie.com") {
            let id: String?
            if site("youtu.be") { id = clean(path.first) }
            else if path.first == "watch" { id = clean(query["v"]) }
            else if ["live", "shorts", "embed", "v"].contains(path.first ?? ""), path.count > 1 { id = clean(path[1]) }
            else { id = nil }
            let list = clean(query["list"])
            // A channel's live page and the like: the site itself.
            guard id != nil || list != nil else { return .page(url) }
            var p = "enablejsapi=1&origin=https://\(CanvasWebVideo.host)&autoplay=1&mute=1&controls=1&playsinline=1&rel=0&iv_load_policy=3&fs=0&loop=1"
            if let list { p += "&list=" + list } else if let id { p += "&playlist=" + id }
            if let t = (query["t"] ?? query["start"]).flatMap({ Int($0.filter(\.isNumber)) }) { p += "&start=\(t)" }
            return URL(string: "https://www.youtube.com/embed/\(id ?? "videoseries")?\(p)").map(CanvasStream.embed)
        }
        if site("vimeo.com"), let id = path.last(where: { $0.allSatisfy(\.isNumber) }) {
            return URL(string: "https://player.vimeo.com/video/\(id)?autoplay=1&loop=1&muted=1&autopause=0&title=0&byline=0&portrait=0").map(CanvasStream.embed)
        }
        if site("twitch.tv") {
            let what: String?
            if path.first == "videos", path.count > 1 { what = clean(path[1]).map { "video=" + $0 } }
            else { what = path.count == 1 ? clean(path[0]).map { "channel=" + $0 } : nil }
            if let what { return URL(string: "https://player.twitch.tv/?\(what)&parent=\(CanvasWebVideo.host)&autoplay=true&muted=true&controls=true").map(CanvasStream.embed) }
        }
        return .page(url)
    }

    /// For an address without a telling ending: whether macOS can play it directly (many streams have none).
    static func resolve(_ stream: CanvasStream) async -> CanvasStream {
        guard case .page(let url) = stream else { return stream }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.httpMethod = "HEAD"
        let type = (try? await URLSession.shared.data(for: request).1)?.mimeType?.lowercased() ?? ""
        let plays = type.hasPrefix("video/") || type.contains("mpegurl")
        return plays ? .media(url) : stream
    }
}

/// A site's player filling the background. It can only be clicked while you're interacting with it.
final class CanvasWebVideo: NSView, WKUIDelegate, WKNavigationDelegate {
    /// How the app names itself to a player that asks who is embedding it (YouTube wants the app's id).
    static let host = "dev.projectn.app"
    let web: WKWebView
    var openLink: ((URL) -> Void)?
    private let isPlayer: Bool
    private var interactive = false
    /// What was last asked for; sent again once the page has loaded, or it would be lost.
    private var wanted = (playing: true, sound: false, volume: 1.0)

    override var isFlipped: Bool { true }

    init(_ stream: CanvasStream) {
        let c = WKWebViewConfiguration()
        c.mediaTypesRequiringUserActionForPlayback = []
        // Its own throw-away store: nothing of the background stays behind, or mixes with your browser tabs.
        c.websiteDataStore = .nonPersistent()
        if case .embed = stream {} else {
            c.userContentController.addUserScript(WKUserScript(source: Self.pageSound, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        web = WKWebView(frame: .zero, configuration: c)
        if case .embed = stream { isPlayer = true } else { isPlayer = false }
        super.init(frame: .zero)
        web.uiDelegate = self
        web.navigationDelegate = self
        addSubview(web)
        switch stream {
        case .embed(let url):
            // 16:9, cropped to cover, like a picture would.
            let src = url.absoluteString.replacingOccurrences(of: "&", with: "&amp;")
            web.loadHTMLString("""
            <!doctype html><meta name="referrer" content="strict-origin-when-cross-origin">
            <style>html,body{margin:0;height:100%;overflow:hidden;background:#000}
            iframe{position:absolute;left:50%;top:50%;transform:translate(-50%,-50%);width:max(100vw,177.78vh);height:max(100vh,56.25vw);border:0}
            body.use iframe{width:100%;height:100%}</style>
            <iframe src="\(src)" allow="autoplay; encrypted-media" referrerpolicy="strict-origin-when-cross-origin"></iframe>
            <script>
            \(Self.playerScript)
            </script>
            """, baseURL: URL(string: "https://\(Self.host)/"))
        case .page(let url), .media(let url):
            web.load(URLRequest(url: url))
        }
    }

    required init?(coder: NSCoder) { nil }

    /// Talks to a site's player in the frame: starts it, sets its sound and hears back whether it's paused.
    static let playerScript = """
    const frame = document.querySelector('iframe'), site = new URL(frame.src).hostname
    const want = {playing: true, sound: false, volume: 100}
    const send = m => frame.contentWindow.postMessage(JSON.stringify(m), '*')
    const youtube = (func, args = []) => send({event: 'command', func, args})
    window.pnPlayer = {}
    function applySound() {
      if (site.includes('youtube')) { youtube(want.sound ? 'unMute' : 'mute'); youtube('setVolume', [want.volume]) }
      else if (site.includes('vimeo')) send({method: 'setVolume', value: want.sound ? want.volume / 100 : 0})
      else if (site.includes('twitch')) {
        // Twitch takes no messages: only its address says whether it's muted.
        const u = new URL(frame.src)
        if (u.searchParams.get('muted') !== String(!want.sound)) { u.searchParams.set('muted', String(!want.sound)); frame.src = u.href }
      }
    }
    function startPlaying() {
      if (site.includes('youtube')) youtube('playVideo')
      else if (site.includes('vimeo')) send({method: 'play'})
    }
    window.pnSet = (playing, sound, volume) => {
      const changed = sound !== want.sound || volume !== want.volume
      Object.assign(want, {playing, sound, volume})
      if (changed) applySound()
    }
    window.pnResume = () => { want.playing = true; startPlaying() }
    addEventListener('message', e => {
      if (e.source !== frame.contentWindow) return
      let d = e.data
      try { if (typeof d === 'string') d = JSON.parse(d) } catch { return }
      if (d?.info && typeof d.info === 'object') Object.assign(window.pnPlayer, d.info)
      if (d?.event === 'onReady') applySound()
    })
    // A player doesn't always start by itself, or hear the first request: ask until it has had time to load.
    let tries = 0
    const timer = setInterval(() => {
      if (site.includes('youtube')) send({event: 'listening', id: 1, channel: 'widget'})
      if (want.playing) startPlaying()
      if (!site.includes('twitch')) applySound()
      if (++tries > 16) clearInterval(timer)
    }, 700)
    """

    /// Any other page: its videos and sounds follow the setting until you're the one using it.
    static let pageSound = """
    (() => {
      let want = {sound: false, volume: 1}, hands = false
      const set = m => { if (!hands && m instanceof HTMLMediaElement) { m.muted = !want.sound; m.volume = want.volume } }
      const all = () => document.querySelectorAll('video,audio').forEach(set)
      window.pnSet = (playing, sound, volume) => { want = {sound, volume: volume / 100}; all() }
      window.pnHands = on => { hands = on; all() }
      window.pnResume = () => document.querySelectorAll('video').forEach(v => v.play().catch(() => {}))
      document.addEventListener('play', e => set(e.target), true)
    })()
    """

    override func layout() {
        super.layout()
        web.frame = bounds
    }

    override func setFrameSize(_ s: NSSize) {
        super.setFrameSize(s)
        web.frame = bounds
    }

    /// While interacting, a site's player is shown whole, so none of its controls are cut off.
    func interact(_ on: Bool) {
        interactive = on
        guard isPlayer else { return run("window.pnHands?.(\(on))") }
        web.evaluateJavaScript("document.body?.classList.toggle('use', \(on))", completionHandler: nil)
    }

    /// Lifts a suspension, so the player's own buttons work.
    func allowPlayback() { web.setAllMediaPlaybackSuspended(false, completionHandler: nil) }

    /// Links that ask for a new window: a player's open on the board, a page's stay where they are.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard interactive, let url = action.request.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        if isPlayer { openLink?(url) } else { webView.load(action.request) }
        return nil
    }

    func play(_ on: Bool, sound: Bool, volume: Double) {
        wanted = (on, sound, volume)
        web.setAllMediaPlaybackSuspended(!on, completionHandler: nil)
        send()
    }

    /// Starts a video that was left paused.
    func resume() { run("window.pnResume?.()") }

    /// Whether the player says it's paused (2 is YouTube's word for it).
    func leftPaused(_ answer: @escaping (Bool) -> Void) {
        web.evaluateJavaScript("window.pnPlayer?.playerState === 2") { value, _ in answer(value as? Bool == true) }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        send()
        if interactive { interact(true) }
    }

    // Sites' players start silent so they may start by themselves; sound is asked for afterwards.
    private func send() { run("window.pnSet?.(\(wanted.playing), \(wanted.sound), \(Int((wanted.volume * 100).rounded())))") }

    private func run(_ script: String) { web.evaluateJavaScript(script, completionHandler: nil) }

    func close() {
        web.stopLoading()
        web.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        web.loadHTMLString("", baseURL: nil)
        removeFromSuperview()
    }
}

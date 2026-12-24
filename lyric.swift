// Floating lyrics widget for macOS (Limusic and other players, via Now Playing)
// Run:  swiftc LyricsWidget.swift -o LyricsWidget && ./LyricsWidget
import Cocoa
import ScreenCaptureKit
import CoreMedia
 
// Listens to the Mac's sound and reports bass and overall loudness
final class Audio: NSObject, SCStreamOutput {
    var capture: SCStream?
    var onLevel: ((Float, Float) -> Void)?
    private var low: Float = 0
 
    func start() {
        SCShareableContent.getWithCompletionHandler { content, _ in
            guard let display = content?.displays.first else { return }
            let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
            let config = SCStreamConfiguration()
            config.capturesAudio = true
            config.sampleRate = 48000
            config.channelCount = 1
            config.width = 2
            config.height = 2
            config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            let s = SCStream(filter: filter, configuration: config, delegate: nil)
            try? s.addStreamOutput(self, type: .audio, sampleHandlerQueue: DispatchQueue(label: "audio"))
            s.startCapture { _ in }
            self.capture = s
        }
    }
 
    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }
        try? buffer.withAudioBufferList { list, _ in
            guard let first = list.first, let data = first.mData else { return }
            let count = Int(first.mDataByteSize) / 4
            if count == 0 { return }
            let samples = data.assumingMemoryBound(to: Float.self)
            var bass: Float = 0, all: Float = 0
            for i in 0..<count {
                low += 0.0195 * (samples[i] - low)   // keeps roughly below 150 Hz
                bass += low * low
                all += samples[i] * samples[i]
            }
            let b = sqrt(bass / Float(count)), a = sqrt(all / Float(count))
            DispatchQueue.main.async { self.onLevel?(b, a) }
        }
    }
}
 
struct Track { let title, artist, album: String; let duration, position: Double }
struct Line { let time: Double; let text: String }
 
// Corner handle: drag it to resize the widget
final class Grip: NSTextField {
    private var startMouse = NSPoint.zero
    private var startFrame = NSRect.zero
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        startMouse = NSEvent.mouseLocation
        startFrame = window!.frame
    }
    override func mouseDragged(with event: NSEvent) {
        let mouse = NSEvent.mouseLocation
        let width = max(420, startFrame.width + mouse.x - startMouse.x)
        let height = max(180, startFrame.height - (mouse.y - startMouse.y))
        window!.setFrame(NSRect(x: startFrame.minX, y: startFrame.maxY - height,
                                width: width, height: height), display: true)
    }
}
 
final class App: NSObject, NSApplicationDelegate {
    var panel: NSPanel!
    var statusItem: NSStatusItem!
    let prev = NSTextField(labelWithString: "")
    let current = NSTextField(labelWithString: "Play a song 🎵")
    let next = NSTextField(labelWithString: "")
    let info = NSTextField(labelWithString: "")
 
    var key = ""
    var lines: [Line] = []
    var plain: [String] = []
    var status = ""
    var last: Track?
    var lastPoll = Date()
 
    let box = NSView()
    var autoHide = UserDefaults.standard.bool(forKey: "autoHide")   // off until you turn it on
    var island: NSWindow!
    var islandBars: [NSView] = []
    var tucked = false
    var moving = false
    var lastTouch = Date()
    var openFrame = NSRect.zero
    let grip = Grip(labelWithString: "◢")
    let progress = NSView()
    var bars: [NSView] = []
    var buttons: [NSButton] = []
    var flashWindow: NSWindow!
    let audio = Audio()
    var level: Float = 0
    var bassAverage: Float = 0
    var lastFlash = Date.distantPast
    var flashOn = true
    var bigMode = false
    var smallFrame = NSRect.zero
    var offset = 0.0
    var theme = 0
    let colors: [NSColor] = [.systemPink, .systemTeal, .systemPurple, .systemOrange, .systemGreen]
    var awake: NSObjectProtocol?
 
    func applicationDidFinishLaunching(_ note: Notification) {
        let screen = NSScreen.main!
        let area = screen.visibleFrame
        panel = NSPanel(contentRect: NSRect(x: area.midX - 360, y: area.minY + 40, width: 720, height: 250),
                        styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
        panel.level = .statusBar   // lets it slide over the menu bar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.minSize = NSSize(width: 420, height: 180)
 
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.75).cgColor
        box.layer?.cornerRadius = 18
        panel.contentView = box
 
        for label in [info, prev, current, next] {
            label.alignment = .center
            label.lineBreakMode = .byTruncatingTail
            box.addSubview(label)
        }
        for _ in 0..<32 {
            let bar = NSView()
            bar.wantsLayer = true
            bar.layer?.cornerRadius = 2
            bars.append(bar)
            box.addSubview(bar)
        }
        progress.wantsLayer = true
        box.addSubview(progress)
        grip.textColor = .white
        box.addSubview(grip)
 
        let actions: [(String, Selector)] = [("⏮", #selector(previousTrack)), ("⏯", #selector(playPause)),
            ("⏭", #selector(nextTrack)), ("−0.5s", #selector(later)), ("+0.5s", #selector(earlier)),
            ("Hide", #selector(toggleAutoHide)), ("Color", #selector(changeColor)), ("Flash", #selector(toggleFlash)), ("Big", #selector(toggleBig))]
        for (title, action) in actions {
            let button = NSButton(title: title, target: self, action: action)
            button.bezelStyle = .inline
            buttons.append(button)
            box.addSubview(button)
        }
 
        // Click-through layer used for the bass flash
        flashWindow = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        flashWindow.level = .screenSaver
        flashWindow.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        flashWindow.ignoresMouseEvents = true
        flashWindow.isOpaque = false
        flashWindow.alphaValue = 0
        flashWindow.orderFrontRegardless()
        panel.orderFrontRegardless()
        makeIsland()
        labelHideButton()
 
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "♪"
        let menu = NSMenu()
        for (title, action) in [("Show / Hide", #selector(toggleWidget)), ("Big Screen On / Off", #selector(toggleBig)),
                                ("Bass Flash On / Off", #selector(toggleFlash)),
                                ("Auto-hide On / Off", #selector(toggleAutoHide))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
 
        NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: panel, queue: .main) { _ in self.arrange() }
        arrange()
        audio.onLevel = { bass, all in self.hear(bass, all) }
        audio.start()
 
        Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in self.poll() }
        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in self.render(); self.animate() }
    }
 
    // Everything scales with the window size
    func arrange() {
        if tucked || moving { return }   // keep the layout while sliding
        let w = box.bounds.width, h = box.bounds.height
        grip.frame = NSRect(x: w - 17, y: 1, width: 16, height: 17)
        let size = min(h / 9, w / 26)
        info.frame = NSRect(x: 16, y: h - 28, width: w - 32, height: 18)
        info.font = .systemFont(ofSize: 12)
        info.textColor = NSColor.white.withAlphaComponent(0.6)
        for (label, y, scale, alpha) in [(prev, 0.68, 0.65, 0.4), (current, 0.50, 1.1, 1.0), (next, 0.34, 0.65, 0.6)] as [(NSTextField, CGFloat, CGFloat, CGFloat)] {
            label.font = .boldSystemFont(ofSize: size * scale)
            label.textColor = NSColor.white.withAlphaComponent(alpha)
            label.frame = NSRect(x: 16, y: h * y, width: w - 32, height: size * scale * 1.35)
        }
        let step = (w - 32) / CGFloat(bars.count)
        for (i, bar) in bars.enumerated() {
            bar.frame = NSRect(x: 16 + CGFloat(i) * step, y: 40, width: step * 0.6, height: 4)
            bar.layer?.backgroundColor = colors[theme].cgColor
        }
        progress.layer?.backgroundColor = colors[theme].cgColor
        let slot = (w - 32) / CGFloat(buttons.count)
        for (i, button) in buttons.enumerated() {
            button.frame = NSRect(x: 16 + CGFloat(i) * slot + 2, y: 8, width: slot - 4, height: 24)
        }
    }
 
    func hear(_ bass: Float, _ all: Float) {
        level = max(all, level)
        let hit = bass > 0.06 && bass > bassAverage * 1.5
        bassAverage = bassAverage * 0.95 + bass * 0.05
        // At most 2 flashes a second, and kept faint, for eye safety
        if flashOn && hit && Date().timeIntervalSince(lastFlash) > 0.5 {
            lastFlash = Date()
            flashWindow.backgroundColor = colors[theme]
            flashWindow.alphaValue = 0.22
        }
    }
 
    func animate() {
        checkIdle()
        animateIsland()
        for (i, bar) in bars.enumerated() {
            let wave = 0.4 + 0.6 * abs(sin(Date().timeIntervalSinceReferenceDate * 5 + Double(i) * 0.7))
            let height = 4 + CGFloat(min(level * 5, 1)) * box.bounds.height * 0.18 * CGFloat(wave)
            bar.frame.size.height = height
        }
        level *= 0.85
        flashWindow.alphaValue = max(0, flashWindow.alphaValue - 0.04)
        let done = (last?.duration ?? 0) > 0 ? min(1, now() / last!.duration) : 0
        progress.frame = NSRect(x: 16, y: 35, width: (box.bounds.width - 32) * CGFloat(done), height: 3)
    }
 
    func now() -> Double {
        guard let t = last else { return 0 }
        return t.position + (playing ? Date().timeIntervalSince(lastPoll) : 0)
    }
 
    func send(_ command: String) {
        guard let tool = tool else { return }
        _ = try? Process.run(URL(fileURLWithPath: tool), arguments: [command])
    }
 
    @objc func previousTrack() { send("previous-track") }
    @objc func playPause() { send("toggle-play-pause") }
    @objc func nextTrack() { send("next-track") }
    @objc func later() { offset -= 0.5 }
    @objc func earlier() { offset += 0.5 }
    @objc func changeColor() { theme = (theme + 1) % colors.count; arrange() }
    @objc func toggleFlash() { flashOn.toggle(); flashWindow.alphaValue = 0 }
 
    // Full screen lyrics that also stop the display from sleeping
    @objc func toggleBig() {
        if tucked {
            tucked = false
            island.orderOut(nil)
            panel.setFrame(openFrame, display: true)
            panel.alphaValue = 1
            panel.orderFrontRegardless()
        }
        lastTouch = Date()
        bigMode.toggle()
        if bigMode {
            smallFrame = panel.frame
            panel.setFrame(NSScreen.main!.frame, display: true)
            awake = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: "Lyrics")
        } else {
            panel.setFrame(smallFrame, display: true)
            if let a = awake { ProcessInfo.processInfo.endActivity(a); awake = nil }
        }
    }
 
    @objc func toggleWidget() {
        if tucked { untuck(); return }
        panel.isVisible ? panel.orderOut(nil) : panel.orderFrontRegardless()
        lastTouch = Date()
    }
 
    // MARK: - Hide behind the notch
 
    // The notch area plus a wing on each side for the animation
    var notch: NSRect {
        let screen = NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main!
        let height = max(screen.safeAreaInsets.top, 24)
        var width: CGFloat = 180
        if let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea {
            width = screen.frame.width - l.width - r.width
        }
        width += 96
        return NSRect(x: screen.frame.midX - width / 2, y: screen.frame.maxY - height, width: width, height: height)
    }
 
    func makeIsland() {
        island = NSWindow(contentRect: notch, styleMask: .borderless, backing: .buffered, defer: false)
        island.level = .statusBar
        island.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        island.ignoresMouseEvents = true
        island.isOpaque = false
        island.backgroundColor = .clear
        let shape = NSView(frame: NSRect(origin: .zero, size: notch.size))
        shape.wantsLayer = true
        shape.layer?.backgroundColor = NSColor.black.cgColor
        shape.layer?.cornerRadius = 10
        shape.layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        island.contentView = shape
        for i in 0..<10 {   // five bars each side of the camera
            let x = i < 5 ? 12 + CGFloat(i) * 6 : notch.width - 42 + CGFloat(i - 5) * 6
            let bar = NSView(frame: NSRect(x: x, y: notch.height / 2 - 2, width: 3, height: 4))
            bar.wantsLayer = true
            bar.layer?.cornerRadius = 1.5
            islandBars.append(bar)
            shape.addSubview(bar)
        }
    }
 
    func animateIsland() {
        if !tucked { return }
        let strength = playing ? max(0.35, CGFloat(min(level * 5, 1))) : 0
        for (i, bar) in islandBars.enumerated() {
            let wave = CGFloat(abs(sin(Date().timeIntervalSinceReferenceDate * 6 + Double(i) * 0.9)))
            let height = 4 + strength * wave * (notch.height - 12)
            bar.frame = NSRect(x: bar.frame.minX, y: (notch.height - height) / 2, width: 3, height: height)
            bar.layer?.backgroundColor = colors[theme].cgColor
        }
    }
 
    func labelHideButton() {
        for button in buttons where button.action == #selector(toggleAutoHide) {
            button.title = autoHide ? "Hide ●" : "Hide ○"
        }
    }
 
    func checkIdle() {
        if !autoHide || bigMode || moving { return }
        let mouse = NSEvent.mouseLocation
        if tucked {
            if notch.insetBy(dx: 0, dy: -2).contains(mouse) { untuck() }
        } else if panel.isVisible {
            if panel.frame.contains(mouse) || NSEvent.pressedMouseButtons != 0 {
                lastTouch = Date()
            } else if Date().timeIntervalSince(lastTouch) > 5 {
                tuck()
            }
        }
    }
 
    func slide(to frame: NSRect, alpha: CGFloat, done: @escaping () -> Void) {
        moving = true
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.35
            panel.animator().setFrame(frame, display: true)
            panel.animator().alphaValue = alpha
        }, completionHandler: {
            self.moving = false
            done()
        })
    }
 
    func tuck() {
        openFrame = panel.frame
        tucked = true
        slide(to: notch, alpha: 0) {
            if !self.tucked { return }
            self.panel.orderOut(nil)
            self.island.orderFrontRegardless()
        }
    }
 
    func untuck() {
        tucked = false
        island.orderOut(nil)
        lastTouch = Date()
        panel.orderFrontRegardless()
        slide(to: openFrame, alpha: 1) { self.arrange() }
    }
 
    @objc func toggleAutoHide() {
        autoHide.toggle()
        UserDefaults.standard.set(autoHide, forKey: "autoHide")
        labelHideButton()
        if tucked { untuck() }
        lastTouch = Date()
    }
 
    // MARK: - Read Now Playing (needs: brew install media-control)
 
    var playing = false
    var busy = false
    let tool = ["/opt/homebrew/bin/media-control", "/usr/local/bin/media-control"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }
 
    func nowPlaying() -> [String: Any]? {
        guard let tool = tool else { return nil }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = ["get", "--now"]
        process.standardOutput = pipe
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
 
    func poll() {
        if busy { return }
        busy = true
        DispatchQueue.global().async {
            let d = self.nowPlaying()
            DispatchQueue.main.async {
                self.busy = false
                self.update(d)
            }
        }
    }
 
    func update(_ d: [String: Any]?) {
        guard let d = d, let title = d["title"] as? String else {
            last = nil; key = ""; return
        }
        let position = d["elapsedTimeNow"] as? Double ?? d["elapsedTime"] as? Double ?? 0
        let track = Track(title: title,
                          artist: d["artist"] as? String ?? "",
                          album: d["album"] as? String ?? "",
                          duration: d["duration"] as? Double ?? 0,
                          position: position)
        last = track
        playing = d["playing"] as? Bool ?? false
        lastPoll = Date()
        let newKey = track.title + "|" + track.artist
        if newKey != key {
            key = newKey
            lines = []; plain = []; status = "Searching lyrics…"
            fetch(track, key: newKey)
        }
    }
 
    // MARK: - Lyrics from lrclib.net
 
    func request(_ path: String, _ params: [String: String], done: @escaping (Any?) -> Void) {
        var c = URLComponents(string: "https://lrclib.net/api/" + path)!
        c.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
        URLSession.shared.dataTask(with: c.url!) { data, _, _ in
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) }
            DispatchQueue.main.async { done(json) }
        }.resume()
    }
 
    func fetch(_ t: Track, key wanted: String) {
        let exact = ["track_name": t.title, "artist_name": t.artist,
                     "album_name": t.album, "duration": String(Int(t.duration.rounded()))]
        request("get", exact) { json in
            guard wanted == self.key else { return }
            if let d = json as? [String: Any], d["syncedLyrics"] is String {
                self.use(d); return
            }
            self.request("search", ["track_name": t.title, "artist_name": t.artist]) { json in
                guard wanted == self.key else { return }
                let all = json as? [[String: Any]] ?? []
                if let best = all.first(where: { $0["syncedLyrics"] is String }) ?? all.first {
                    self.use(best)
                } else {
                    self.status = "No lyrics found"
                }
            }
        }
    }
 
    func use(_ d: [String: Any]) {
        if let synced = d["syncedLyrics"] as? String {
            lines = synced.components(separatedBy: "\n").compactMap { row in
                guard row.hasPrefix("["), let end = row.firstIndex(of: "]") else { return nil }
                let stamp = row[row.index(after: row.startIndex)..<end].split(separator: ":")
                guard stamp.count == 2, let m = Double(stamp[0]), let s = Double(stamp[1]) else { return nil }
                let text = row[row.index(after: end)...].trimmingCharacters(in: .whitespaces)
                return Line(time: m * 60 + s, text: text.isEmpty ? "♪" : text)
            }
        } else if let text = d["plainLyrics"] as? String {
            plain = text.components(separatedBy: "\n").filter { !$0.isEmpty }
        }
        status = lines.isEmpty && plain.isEmpty ? "No lyrics found" : ""
    }
 
    // MARK: - Draw
 
    func render() {
        guard let t = last else {
            info.stringValue = ""; prev.stringValue = ""; next.stringValue = ""
            current.stringValue = tool == nil ? "Run: brew install media-control" : "Play a song 🎵"
            return
        }
        let time = now() + offset
        info.stringValue = "\(t.title) · \(t.artist)" + (lines.isEmpty && !plain.isEmpty ? " (timing is approximate)" : "")
 
        let texts = lines.isEmpty ? plain : lines.map { $0.text }
        if texts.isEmpty {
            prev.stringValue = ""; next.stringValue = ""; current.stringValue = status
            return
        }
        let i: Int
        if lines.isEmpty {
            i = min(texts.count - 1, max(0, Int(time / max(t.duration, 1) * Double(texts.count))))
        } else {
            i = lines.lastIndex(where: { $0.time <= time }) ?? -1
        }
        prev.stringValue = i > 0 ? texts[i - 1] : ""
        current.stringValue = i >= 0 ? texts[i] : "♪"
        next.stringValue = i + 1 < texts.count ? texts[i + 1] : ""
    }
}
 
let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
 
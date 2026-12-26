// Floating lyrics widget for macOS (Limusic and other players, via Now Playing)
// Run:  swiftc LyricsWidget.swift -o LyricsWidget && ./LyricsWidget
import Cocoa
import ScreenCaptureKit
import CoreMedia

// Listens to the Mac's sound and reports bass and overall loudness
final class Audio: NSObject, SCStreamOutput {
    var capture: SCStream?
    var onLevel: ((Float, [Float]) -> Void)?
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
            var bass: Float = 0
            for i in 0..<count {
                low += 0.0195 * (samples[i] - low)   // keeps roughly below 150 Hz
                bass += low * low
            }
            let bands: [Float] = (0..<16).map { band in
                let frequency = 50 * pow(200, Float(band) / 15)
                let k = 2 * cos(2 * Float.pi * frequency / 48000)
                var s1: Float = 0, s2: Float = 0
                for i in 0..<count {   // Goertzel filter with a Hann window
                    let window = 0.5 - 0.5 * cos(2 * Float.pi * Float(i) / Float(count))
                    let s0 = samples[i] * window + k * s1 - s2
                    s2 = s1
                    s1 = s0
                }
                let amplitude = 4 * sqrt(max(0, s1 * s1 + s2 * s2 - k * s1 * s2)) / Float(count)
                let decibels = 20 * log10(amplitude + 0.000001) + Float(band) * 0.8
                return min(1, max(0, (decibels + 50) / 42))
            }
            let b = sqrt(bass / Float(count))
            DispatchQueue.main.async { self.onLevel?(b, bands) }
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

// Lets the window sit over the menu bar and notch
final class TopPanel: NSPanel {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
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
    var docked = false            // open as part of the notch
    var floatFrame = NSRect.zero  // where it floats when hiding is off
    var openSize = NSSize(width: 720, height: 250)
    var lyricSize: CGFloat = 24
    var moving = false
    var lastTouch = Date()
    var openFrame = NSRect.zero
    let grip = Grip(labelWithString: "◢")
    let progress = NSView()
    var bars: [NSView] = []
    var buttons: [NSButton] = []
    var flashWindow: NSWindow!
    let audio = Audio()
    var target = [Float](repeating: 0, count: 16)
    var shown = [Float](repeating: 0, count: 16)
    var beat: CGFloat = 0
    var lastBeat = Date.distantPast
    var morphTimer: Timer?
    let dipOnBeat = true   // false = bars jump up on a beat instead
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
        panel = TopPanel(contentRect: NSRect(x: area.midX - 360, y: area.minY + 40, width: 720, height: 250),
                        styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
        panel.level = .statusBar   // lets it slide over the menu bar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.minSize = NSSize(width: 420, height: 180)

        box.wantsLayer = true
        box.layer?.masksToBounds = true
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
        audio.onLevel = { bass, bands in self.hear(bass, bands) }
        audio.start()

        Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in self.poll() }
        Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { _ in self.render(); self.animate(); self.emphasize() }
    }

    // Everything scales with the window size
    func arrange() {
        if tucked || moving { return }   // keep the layout while sliding
        let w = box.bounds.width
        let h = box.bounds.height - (docked && !bigMode ? notch.height : 0)  // stay clear of the camera
        let size = bigMode ? min(w / 34, 46) : min(h / 9, w / 26)
        lyricSize = size * 1.1

        box.layer?.backgroundColor = NSColor.black.withAlphaComponent(bigMode ? 0 : (docked ? 1 : 0.75)).cgColor
        box.layer?.maskedCorners = docked ? [.layerMinXMinYCorner, .layerMaxXMinYCorner]
            : [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        panel.isMovableByWindowBackground = !docked

        for view in ([info, prev, progress, grip] as [NSView]) + bars + (buttons as [NSView]) { view.isHidden = bigMode }

        info.frame = NSRect(x: 16, y: h - 24, width: w - 32, height: 18)
        info.font = .systemFont(ofSize: 12)
        info.textColor = NSColor.white.withAlphaComponent(0.6)
        let rows: [(NSTextField, CGFloat, CGFloat, CGFloat)] = bigMode
            ? [(current, 120, 1.1, 1.0), (next, 70, 0.6, 0.6)]
            : [(prev, h * 0.70, 0.6, 0.4), (current, h * 0.47, 1.1, 1.0), (next, h * 0.33, 0.6, 0.6)]
        for (label, y, scale, alpha) in rows {
            label.font = .boldSystemFont(ofSize: size * scale)
            label.textColor = NSColor.white.withAlphaComponent(alpha)
            label.frame = NSRect(x: 16, y: y, width: w - 32, height: size * scale * (label === current ? 1.8 : 1.35))
            let shadow = NSShadow()       // readable over any window
            shadow.shadowColor = .black
            shadow.shadowBlurRadius = bigMode ? 6 : 0
            label.shadow = shadow
        }
        grip.frame = NSRect(x: w - 17, y: 1, width: 16, height: 17)
        let step = (w - 32) / CGFloat(bars.count)
        for (i, bar) in bars.enumerated() {
            bar.frame = NSRect(x: 16 + CGFloat(i) * step, y: 40, width: step * 0.6, height: 4)
            bar.layer?.backgroundColor = colors[theme].cgColor
        }
        progress.layer?.backgroundColor = colors[theme].cgColor
        let slot = (w - 32) / CGFloat(buttons.count)
        for (i, button) in buttons.enumerated() {
            button.frame = NSRect(x: 16 + CGFloat(i) * slot + 1, y: 8, width: slot - 2, height: 24)
        }
    }

    // Big coloured main words, small filler words
    let fillers: Set<String> = ["a","an","the","and","or","but","of","to","in","on","at","for","with","is","am","are",
        "was","be","i","i'm","you","he","she","it","it's","we","they","me","my","your","so","that","this","as","if",
        "just","do","don't","oh","yeah","ka","ki","ke","ko","se","hai","hain","ho","toh","bhi","aur","ye","woh","na"]

    func emphasize() {
        let words = current.stringValue.split(separator: " ").map(String.init)
        if words.isEmpty { return }
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        func build(_ size: CGFloat) -> NSAttributedString {
            let line = NSMutableAttributedString()
            for word in words {
                let bare = word.lowercased().replacingOccurrences(of: "’", with: "'")
                    .trimmingCharacters(in: .punctuationCharacters)
                let small = fillers.contains(bare)
                line.append(NSAttributedString(string: word + " ", attributes: [
                    .font: NSFont.systemFont(ofSize: small ? size * 0.7 : size * 1.25, weight: small ? .regular : .heavy),
                    .foregroundColor: small ? NSColor.white.withAlphaComponent(0.75) : colors[theme],
                    .paragraphStyle: style]))
            }
            return line
        }
        var text = build(lyricSize)
        let room = current.frame.width - 12
        if text.size().width > room { text = build(lyricSize * room / text.size().width) }
        current.attributedStringValue = text
    }

    func hear(_ bass: Float, _ bands: [Float]) {
        target = bands
        let hit = bass > 0.02 && bass > bassAverage * 1.35
        bassAverage = bassAverage * 0.95 + bass * 0.05
        if hit && Date().timeIntervalSince(lastBeat) > 0.2 {
            lastBeat = Date()
            beat = 1
        }
        // At most 2 flashes a second, and kept faint, for eye safety
        if flashOn && hit && bass > 0.06 && Date().timeIntervalSince(lastFlash) > 0.5 {
            lastFlash = Date()
            flashWindow.backgroundColor = colors[theme]
            flashWindow.alphaValue = 0.22
        }
    }

    // Height (0...1) of one frequency band, pushed down or up by the beat
    func height(_ band: Int) -> CGFloat {
        let value = CGFloat(shown[band])
        return dipOnBeat ? value * (1 - 0.75 * beat) : min(1, value * (1 + 0.6 * beat))
    }

    func animate() {
        checkIdle()
        for i in 0..<shown.count {   // rise quickly, fall softly
            if !playing { target[i] = 0 }
            shown[i] += (target[i] - shown[i]) * (target[i] > shown[i] ? 0.35 : 0.1)
        }
        beat *= 0.88
        animateIsland()
        for (i, bar) in bars.enumerated() {   // bass in the middle, treble at the edges
            let band = i < 16 ? 15 - i : i - 16
            bar.frame.size.height = 4 + height(band) * box.bounds.height * 0.18
        }
        flashWindow.alphaValue = max(0, flashWindow.alphaValue - 0.013)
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

    var bigReturn = NSRect.zero

    // See-through full screen: clicks pass to your apps. Exit from the ♪ menu.
    @objc func toggleBig() {
        stopMorph()
        if !bigMode {
            bigReturn = tucked ? dockFrame : panel.frame
            if tucked { tucked = false; docked = true; island.orderOut(nil) }
            bigMode = true
            panel.alphaValue = 1
            panel.orderFrontRegardless()
            panel.setFrame(NSScreen.main!.frame, display: true)
            panel.ignoresMouseEvents = true
            awake = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: "Lyrics")
        } else {
            bigMode = false
            panel.setFrame(bigReturn, display: true)
            panel.ignoresMouseEvents = false
            if let a = awake { ProcessInfo.processInfo.endActivity(a); awake = nil }
        }
        lastTouch = Date()
        arrange()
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
        for (i, bar) in islandBars.enumerated() {   // bass next to the camera
            let step = i < 5 ? 4 - i : i - 5
            let size = 3 + height(step * 3) * (notch.height - 12)
            bar.frame = NSRect(x: bar.frame.minX, y: (notch.height - size) / 2, width: 3, height: size)
            bar.layer?.backgroundColor = colors[theme].cgColor
        }
    }

    func labelHideButton() {
        for button in buttons where button.action == #selector(toggleAutoHide) {
            button.title = autoHide ? "Hide ●" : "Hide ○"
        }
    }

    var dockFrame: NSRect {
        let top = notch
        let width = max(openSize.width, top.width)
        let height = openSize.height + top.height
        return NSRect(x: top.midX - width / 2, y: top.maxY - height, width: width, height: height)
    }

    func checkIdle() {
        if !autoHide || bigMode || moving { return }
        let mouse = NSEvent.mouseLocation
        if tucked {
            if notch.insetBy(dx: 0, dy: -2).contains(mouse) { untuck() }
        } else if panel.isVisible {
            if panel.frame.insetBy(dx: -4, dy: -4).contains(mouse) || NSEvent.pressedMouseButtons != 0 {
                lastTouch = Date()
            } else if Date().timeIntervalSince(lastTouch) > (docked ? 1.2 : 5) {
                tuck()
            }
        }
    }

    func setContent(alpha: CGFloat) {
        box.subviews.forEach { $0.alphaValue = alpha }
    }

    func stopMorph() {
        morphTimer?.invalidate()
        morphTimer = nil
        moving = false
        setContent(alpha: 1)
    }

    // Plays stages one after another: (target shape, seconds, easing). The top stays anchored.
    func morph(_ stages: [(NSRect, Double, (CGFloat) -> CGFloat)], fade: @escaping (Int, CGFloat) -> CGFloat,
               done: @escaping () -> Void) {
        morphTimer?.invalidate()
        moving = true
        var index = 0
        var from = panel.frame
        var start = Date()
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { timer in
            let (to, seconds, ease) = stages[index]
            let t = CGFloat(min(1, Date().timeIntervalSince(start) / seconds))
            let e = ease(t)
            func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * e }
            let w = mix(from.width, to.width), h = mix(from.height, to.height)
            let x = mix(from.midX, to.midX), top = mix(from.maxY, to.maxY)
            self.panel.setFrame(NSRect(x: x - w / 2, y: top - h, width: w, height: h), display: true)
            self.setContent(alpha: fade(index, t))
            if t < 1 { return }
            index += 1
            from = to
            start = Date()
            if index == stages.count {
                timer.invalidate()
                self.moving = false
                done()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        morphTimer = timer
    }

    func smooth(_ t: CGFloat) -> CGFloat { t * t * (3 - 2 * t) }

    // Fast start, a tiny overshoot, then a soft landing
    func springOut(_ t: CGFloat) -> CGFloat {
        let u = t - 1
        return 1 + 2.1 * u * u * u + 1.1 * u * u
    }

    func tuck() {
        if !docked { floatFrame = panel.frame }
        openSize = NSSize(width: panel.frame.width, height: panel.frame.height - (docked ? notch.height : 0))
        tucked = true
        morph([(notch, 0.42, smooth)], fade: { _, t in max(0, 1 - t * 3) }) {
            self.panel.orderOut(nil)
            self.island.orderFrontRegardless()
        }
    }

    // Ease in to a small swell, hold, then expand and ease out
    func untuck() {
        docked = true
        tucked = false
        stopMorph()
        panel.setFrame(dockFrame, display: false)
        arrange()                        // lay out at full size first
        setContent(alpha: 0)
        panel.setFrame(notch, display: false)
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        island.orderOut(nil)
        lastTouch = Date()
        let swell = NSRect(x: notch.minX - 14, y: notch.minY - 10, width: notch.width + 28, height: notch.height + 10)
        morph([(swell, 0.2, smooth), (swell, 0.12, smooth), (dockFrame, 0.5, springOut)],
              fade: { stage, t in stage < 2 ? 0 : max(0, min(1, (t - 0.3) * 2)) }) {
            self.setContent(alpha: 1)
            self.arrange()
        }
    }

    @objc func toggleAutoHide() {
        autoHide.toggle()
        UserDefaults.standard.set(autoHide, forKey: "autoHide")
        labelHideButton()
        stopMorph()
        if !autoHide && (docked || tucked) {   // go back to floating
            tucked = false
            docked = false
            island.orderOut(nil)
            panel.alphaValue = 1
            panel.orderFrontRegardless()
            if !bigMode { panel.setFrame(floatFrame, display: true) }
            bigReturn = floatFrame
            arrange()
        }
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

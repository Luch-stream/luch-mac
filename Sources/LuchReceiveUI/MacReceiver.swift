// The Mac as a Luch receiver, with its window: announces `_luch._tcp`, takes one sender at a time and shows its
// screen. Luch.app runs it from "Receive on This Mac"; LuchViewer.app is the same thing on its own. It is a v1
// receiver: a sender pairs once with the code this Mac shows (PairPanel), then connects over TLS with its media
// sealed; an older sender that cannot pair is asked about each time.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import LuchAudio
import LuchProto
import LuchReceive

@MainActor
public final class MacReceiver {
    /// Whether this Mac is announced and takes senders now.
    public private(set) var isOn = false
    /// The sender being shown, nil while waiting.
    public private(set) var sender: String?
    /// The last second's numbers, for the menu and the overlay.
    public private(set) var statsLine = ""
    /// The id this receiver announces, so the sender half of the app can leave its own receiver out of its list.
    public nonisolated let id = ReceiveCaps.identifier()
    /// Called on the main thread when any of the above changes.
    public var onChange: (() -> Void)?
    /// Whether a session's start brings the window to the front (the viewer app does; so does the menu app).
    public var bringToFront = true

    private let defaults = UserDefaults.standard
    private var receiver: Receiver?
    private let sink = LayerSink()
    private let prompt = PanelPrompt()
    private(set) var window: NSWindow?
    private var statsLabel: NSTextField?
    private var videoView: VideoView?
    /// Whether the sender may be driven from here, and how: the status line at the bottom of the window.
    private var controlLabel: NSTextField?
    /// The words of that line now (empty: no line).
    public private(set) var controlLine = ""
    /// Why no picture came (PROTOCOL.md 4, "When sound comes and no picture"), in the middle of the window until one
    /// does; empty: nothing to say.
    public private(set) var noPictureText = ""
    private var noPictureLabel: NSTextField?
    /// Gamepads plugged into this Mac, for the sender while it is controlled.
    private var gamepads: Gamepads?
    /// Whether the window is up because a session brought it up, not its person from the menu: such a window goes
    /// away again when the session ends.
    private var shownForSession = false
    /// The window's going away, a moment after a session ended: a sender that starts again at once (another size,
    /// another codec) keeps the window where it is.
    private var hiding: DispatchWorkItem?
    private var leftFullScreen: NSObjectProtocol?
    var hideAfter: TimeInterval = 1.5

    /// Made anywhere (the menu app makes it with its delegate); everything else runs on the main thread.
    public nonisolated init() {
        let sink = self.sink
        sink.onBroken = { [weak self] in
            Task { @MainActor in self?.receiver?.requestKeyframe() }
        }
    }

    /// The name senders see.
    public var name: String { Host.current().localizedName ?? "Mac" }

    public var alwaysOnTop: Bool {
        get { defaults.bool(forKey: "receive.alwaysOnTop") }
        set {
            defaults.set(newValue, forKey: "receive.alwaysOnTop")
            window?.level = newValue ? .floating : .normal
            onChange?()
        }
    }

    public var showStats: Bool {
        get { defaults.bool(forKey: "receive.showStats") }
        set {
            defaults.set(newValue, forKey: "receive.showStats")
            statsLabel?.isHidden = !newValue
            onChange?()
        }
    }

    /// The sound this Mac plays, best first, as its welcome lists it (`hw.audio`): Opus, then raw PCM; PCM first when
    /// its person prefers it (no compression: more bits on the network, no encode or decode delay).
    public nonisolated static func audioCodecs(preferPCM: Bool) -> [String] {
        preferPCM ? [PcmFrames.codec, "audio/opus"] : ["audio/opus", PcmFrames.codec]
    }

    /// "Prefer PCM Sound": senders that follow the receiver's order send raw PCM. Taken at once while no sender is
    /// shown (this Mac announces itself again), else from the next time it is turned on.
    public var preferPCM: Bool {
        get { defaults.bool(forKey: "receive.preferPCM") }
        set {
            defaults.set(newValue, forKey: "receive.preferPCM")
            if isOn && sender == nil {
                stop()
                try? start()
            }
            onChange?()
        }
    }

    /// Announces this Mac and waits for a sender.
    public func start() throws {
        guard !isOn else { return }
        // The receiver's own certificate and paired senders, next to the sender's (LUCH_HOME moves both).
        var trust: ReceiverTrust?
        do {
            trust = try ReceiverTrust.load(dir: Home.support, prompt: prompt)
        } catch {
            logFailure("receive", "no TLS, older senders only: \(error.localizedDescription)")
        }
        // The window drives the sender too (PROTOCOL.md 4i): its keyboard, its mouse, a tablet's pen, gamepads.
        let receiver = Receiver(
            name: name, sink: sink, audioCodecs: Self.audioCodecs(preferPCM: preferPCM),
            trust: trust ?? .askOnly(prompt),
            inputDevices: ["keyboard", "mouse", "gamepad"])
        receiver.input.onStatus = { @Sendable [weak self] status in
            Task { @MainActor in self?.control(status) }
        }
        videoView?.input = receiver.input
        if gamepads == nil {
            let pads = Gamepads()
            pads.onChange = { [weak self] index, pad in
                MainActor.assumeIsolated { self?.gamepad(index, pad) }
            }
            gamepads = pads
        }
        // Called on the receiver's threads: nonisolated closures, which hop to the main actor themselves.
        receiver.makeAudio = { @Sendable [weak receiver] input in
            AudioSession(input: input, codec: receiver?.audioCodec)
        }
        receiver.onPaired = { @Sendable sender in log("receive: paired with \(sender)") }
        receiver.onStats = { @Sendable [weak self] stats in
            let line = String(
                format: "%.0f fps · decode %.1f ms · lost %d · dropped %d", stats.fps, stats.decodeMs,
                stats.lost, stats.dropped)
            Task { @MainActor in self?.stats(line) }
        }
        receiver.onSession = { @Sendable [weak self] sender in
            Task { @MainActor in self?.session(sender) }
        }
        receiver.onError = { @Sendable message in logFailure("receive", message) }
        // On the main queue, in the order said: a take-down never overtakes the words it takes down.
        receiver.onNoPicture = { @Sendable [weak self] why, sender in
            let text = why.map { NoPictureWords.text($0, sender: sender) } ?? ""
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.noPicture(text) } }
        }
        try receiver.start()
        self.receiver = receiver
        isOn = true
        log("receive: on as \(name)")
        onChange?()
    }

    /// Ends a session if one runs and stops announcing this Mac.
    public func stop() {
        guard isOn else { return }
        receiver?.stop()
        receiver = nil
        videoView?.input = nil
        isOn = false
        sender = nil
        statsLine = ""
        sink.reset()
        hiding?.cancel()
        hiding = nil
        shownForSession = false
        window?.orderOut(nil)
        log("receive: off")
        onChange?()
    }

    /// Tells the sender to stop; this Mac stays announced.
    public func endSession() {
        receiver?.stopSession()
    }

    /// The senders paired with this Mac, by name, the most recently used first.
    public var pairedSenders: [String] { receiver?.paired.map(\.name) ?? [] }

    /// The certificate pinned for each paired sender's id, also while this Mac does not receive.
    public var pins: [String: [UInt8]] {
        let paired =
            receiver?.paired ?? Gate(file: Home.support.appendingPathComponent("receiver-paired.json")).paired
        return paired.reduce(into: [:]) { pins, s in
            if !s.id.isEmpty { pins[s.id] = PairCheck.unhex(s.fp) }
        }
    }

    /// What a request for a sender's screen is made with (PROTOCOL.md 4n), while this Mac receives over TLS.
    public var identity: SecIdentity? { receiver?.identity }

    /// The person here asked for the screen of the sender with this certificate: it may come, over another's too and
    /// while new senders are not taken.
    /// Returns whether it is shown now, to be asked from any thread.
    public func expect(_ fp: [UInt8]) -> @Sendable () -> Bool {
        receiver?.asked = fp
        return { [weak receiver] in receiver?.shows(fp) ?? false }
    }

    public func expectNobody() { receiver?.asked = nil }

    /// Forgets every paired sender: each pairs again with a new code.
    public func forgetPairedSenders() {
        let n = receiver?.forget(nil) ?? 0
        log("receive: forgot \(n) paired sender(s)")
        onChange?()
    }

    /// Whether new senders are let in (one that is showing goes on).
    public var accepting: Bool {
        get { receiver?.accepting ?? true }
        set {
            receiver?.accepting = newValue
            onChange?()
        }
    }

    /// Its person asks for the window: it stays until they close it.
    public func showWindow() {
        hiding?.cancel()
        hiding = nil
        shownForSession = false
        bringUp()
    }

    private func bringUp() {
        let w = makeWindow()
        w.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    /// The session ended: its last picture goes, and so does the window it brought up (out of full screen first,
    /// which else leaves an empty black Space behind).
    private func sessionOver() {
        hiding?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.sender == nil else { return }
                self.hiding = nil
                self.sink.reset()
                guard self.shownForSession, let w = self.window else { return }
                self.shownForSession = false
                if w.styleMask.contains(.fullScreen) {
                    self.leftFullScreen = NotificationCenter.default.addObserver(
                        forName: NSWindow.didExitFullScreenNotification, object: w, queue: .main
                    ) { [weak self] _ in
                        MainActor.assumeIsolated {
                            guard let self else { return }
                            if let o = self.leftFullScreen { NotificationCenter.default.removeObserver(o) }
                            self.leftFullScreen = nil
                            if self.sender == nil { self.window?.orderOut(nil) }
                        }
                    }
                    w.toggleFullScreen(nil)
                } else {
                    w.orderOut(nil)
                }
                log("receive: the window went with its session")
            }
        }
        hiding = work
        DispatchQueue.main.asyncAfter(deadline: .now() + hideAfter, execute: work)
    }

    public func toggleFullScreen() {
        makeWindow().toggleFullScreen(nil)
    }

    // MARK: - the window

    private func makeWindow() -> NSWindow {
        if let window { return window }
        let frame = NSRect(x: 0, y: 0, width: 1280, height: 720)
        let container = NSView(frame: frame)
        let video = VideoView(frame: container.bounds, sink: sink)
        video.autoresizingMask = [.width, .height]
        video.input = receiver?.input
        container.addSubview(video)
        videoView = video

        let control = NSTextField(labelWithString: controlLine)
        control.font = .systemFont(ofSize: 12, weight: .medium)
        control.textColor = .white
        control.alignment = .center
        control.wantsLayer = true
        control.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.6).cgColor
        control.layer?.cornerRadius = 6
        control.frame = NSRect(x: (frame.width - 520) / 2, y: 12, width: 520, height: 20)
        control.autoresizingMask = [.minXMargin, .maxXMargin, .maxYMargin]
        control.isHidden = controlLine.isEmpty
        container.addSubview(control)
        controlLabel = control

        let words = NSTextField(wrappingLabelWithString: noPictureText)
        words.font = .systemFont(ofSize: 22, weight: .regular)
        words.textColor = .white
        words.alignment = .center
        words.wantsLayer = true
        words.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.8).cgColor
        words.layer?.cornerRadius = 8
        words.frame = NSRect(
            x: frame.width * 0.15, y: frame.height / 2 - 60, width: frame.width * 0.7, height: 120)
        words.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin, .maxYMargin, .width]
        words.isHidden = noPictureText.isEmpty
        container.addSubview(words)
        noPictureLabel = words

        let label = NSTextField(labelWithString: statsLine)
        label.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        label.textColor = .white
        label.wantsLayer = true
        label.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.6).cgColor
        label.frame = NSRect(x: 16, y: frame.height - 34, width: 460, height: 20)
        label.autoresizingMask = [.minYMargin, .maxXMargin]
        label.isHidden = !showStats
        container.addSubview(label)
        statsLabel = label

        let w = NSWindow(
            contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        w.title = title
        w.contentView = container
        w.backgroundColor = .black
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.fullScreenPrimary]
        w.center()
        w.setFrameAutosaveName("LuchViewerWindow")
        w.level = alwaysOnTop ? .floating : .normal
        window = w
        return w
    }

    private var title: String {
        sender.map { "Luch — \($0)" } ?? "Luch — waiting for a sender"
    }

    /// A session began with `sender`, or ended (nil).
    func session(_ sender: String?) {
        self.sender = sender
        if sender == nil {
            statsLine = ""
            statsLabel?.stringValue = ""
            sessionOver()
        }
        window?.title = title
        if let sender {
            hiding?.cancel()
            hiding = nil
            let soundOnly = receiver?.soundOnly ?? false
            log("receive: \(soundOnly ? "playing the sound of" : "showing") \(sender)")
            if soundOnly { window?.title = "Luch — the sound of \(sender)" }
            if bringToFront && !soundOnly {
                if window?.isVisible != true { shownForSession = true }
                bringUp()
                NSApplication.shared.requestUserAttention(.informationalRequest)
            }
        }
        onChange?()
    }

    /// The status line of control over the sender.
    private func control(_ status: ReceiverInput.Status) {
        let who = sender ?? receiver?.input.sender ?? "the sender"
        controlLine = Self.controlLine(status, sender: who)
        controlLabel?.stringValue = controlLine
        controlLabel?.isHidden = controlLine.isEmpty
        onChange?()
    }

    /// What the window says about controlling `sender` (PROTOCOL.md 4i).
    public static func controlLine(_ status: ReceiverInput.Status, sender: String) -> String {
        switch status {
        case .unavailable: return ""
        case .idle: return "Click the picture to control \(sender)"
        case .asking: return "Waiting for \(sender) to allow control…"
        case .controlling: return "Controlling \(sender) · press ⌃⌥ to give the keyboard and mouse back"
        case .paused: return "Click the picture to control \(sender)"
        case .refused: return "\(sender) did not allow control"
        case .takenBack: return "\(sender) took control back · click the picture to ask again"
        }
    }

    /// Whether the sender shown now can be driven from this window.
    public var canControl: Bool { (receiver?.input.status ?? .unavailable) != .unavailable }

    /// "Send ⌘ as Ctrl": on by default for a sender that is not a Mac, kept per sender.
    public var commandAsControl: Bool {
        get { receiver?.input.commandAsControl ?? false }
        set {
            receiver?.input.commandAsControl = newValue
            onChange?()
        }
    }

    /// A gamepad changed: it goes to the sender while this window controls it; its first press asks.
    private func gamepad(_ index: Int, _ pad: InputWire.Pad) {
        guard let input = receiver?.input, window?.isKeyWindow == true, NSApp.isActive else { return }
        if input.controlling {
            input.pad(index, pad)
        } else if pad.buttons != 0, [.idle, .takenBack].contains(input.status) {
            input.use(.gamepad)
        }
    }

    /// The words of a missing picture: shown over the picture, or taken down with "".
    private func noPicture(_ text: String) {
        noPictureText = text
        noPictureLabel?.stringValue = text
        noPictureLabel?.isHidden = text.isEmpty
        fitNoPicture()
        onChange?()
    }

    /// The words' box as tall as they need at 70% of the window's width (a long Russian or Italian text wraps to
    /// more lines), in the middle.
    private func fitNoPicture() {
        guard let label = noPictureLabel, let area = label.superview?.bounds else { return }
        let width = area.width * 0.7
        label.preferredMaxLayoutWidth = width
        let height = min(
            area.height,
            label.sizeThatFits(NSSize(width: width, height: .greatestFiniteMagnitude)).height + 16)
        label.frame = NSRect(
            x: (area.width - width) / 2, y: (area.height - height) / 2, width: width, height: height)
    }

    private func stats(_ line: String) {
        statsLine = line
        statsLabel?.stringValue = line
    }
}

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
    private var window: NSWindow?
    private var statsLabel: NSTextField?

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
        let receiver = Receiver(name: name, sink: sink, trust: trust)
        // Called on the receiver's threads: nonisolated closures, which hop to the main actor themselves.
        receiver.makeAudio = { @Sendable [weak receiver] fd in AudioSession(fd: fd, seal: receiver?.audioSeal) }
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
        isOn = false
        sender = nil
        statsLine = ""
        sink.reset()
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

    public func showWindow() {
        let w = makeWindow()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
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
        container.addSubview(video)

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

    private func session(_ sender: String?) {
        self.sender = sender
        if sender == nil {
            statsLine = ""
            statsLabel?.stringValue = ""
        }
        window?.title = title
        if let sender {
            log("receive: showing \(sender)")
            if bringToFront {
                showWindow()
                NSApp.requestUserAttention(.informationalRequest)
            }
        }
        onChange?()
    }

    private func stats(_ line: String) {
        statsLine = line
        statsLabel?.stringValue = line
    }
}

// The receiver's presentation state: discovery, the live session, and the numbers the HUD shows.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
import Foundation
import LuchProto
import LuchReceive
import Observation
import UIKit

/// Frames go to whichever view is on screen right now: SwiftUI may recreate it, and the receiver
/// keeps a stable sink instead of a view that may already be gone.
final class VideoRelay: VideoSink {
    weak var view: VideoSurfaceView?
    var rotation = 0
    func enqueue(_ sample: CMSampleBuffer) { view?.enqueue(sample) }
    func flush() { view?.flush() }
    func setRotation(_ degrees: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.rotation = degrees
            self.view?.setRotation(degrees)
        }
    }
    func resetRotation() {
        rotation = 0
        view?.setRotation(0)
    }
}

/// Owns the receiver and exposes only what the interface needs. Networking threads never touch the
/// published state directly: they hand values to the main actor, which is what SwiftUI observes.
@MainActor
@Observable
final class Viewer {
    enum Phase: Equatable {
        case waiting
        case streaming
        case ended
        case failed
    }

    private(set) var phase: Phase = .waiting
    /// The sender's name as the protocol reports it; a neutral label when it reports only a mode.
    private(set) var senderName = ""
    private(set) var fps: Double = 0
    private(set) var latencyMs: Double = 0
    private(set) var lostFrames = 0
    /// Senders this device can see right now, from mDNS. Mirrored here so the UI observes it.
    private(set) var senders: [SenderBrowser.Sender] = []
    /// The receiver's questions (a pairing code, Allow or Deny), the oldest first; the first is on screen.
    private(set) var questions: [PendingQuestion] = []
    /// The control switch: what is done on the picture goes to the sender (PROTOCOL.md 4i).
    var controlOn = false {
        didSet {
            surface?.controlEnabled = controlOn
            updatePointerLock()
        }
    }
    /// Where control over the sender stands.
    private(set) var control: ReceiverInput.Status = .unavailable
    @ObservationIgnored private var gamepads: Gamepads?
    @ObservationIgnored private let lockedMouse = LockedMouse()
    /// "⌘ как Ctrl": a Mac keyboard's ⌘C is Ctrl+C on a sender that is not a Mac (kept per sender).
    var commandAsControl: Bool {
        get {
            _ = control  // observed with the status: a new session brings its sender's choice
            _ = swapChanged
            return receiver?.input.commandAsControl ?? false
        }
        set {
            receiver?.input.commandAsControl = newValue
            swapChanged += 1
        }
    }
    private var swapChanged = 0

    @ObservationIgnored let relay = VideoRelay()
    /// Weak: SwiftUI owns the view, and a session must not keep a dismantled one alive.
    @ObservationIgnored private weak var surface: VideoSurfaceView?
    @ObservationIgnored private var audio: (any AudioSink)?
    @ObservationIgnored private var receiver: Receiver?
    @ObservationIgnored let browser = SenderBrowser()
    @ObservationIgnored private var senderTask: Task<Void, Never>?
    /// A session exists but the interface may already be back on the waiting screen.
    @ObservationIgnored private var sessionActive = false

    // MARK: - lifecycle

    func start() {
        // First launch: find out how fast this phone decodes, so senders can pick the codec.
        DecoderBench.runIfNeeded()
        if senderTask == nil {
            senderTask = Task { @MainActor [weak self] in
                guard let self else { return }
                for await list in self.browser.updates() {
                    self.senders = list
                    print("sender-browser: ui list \(list.count)")
                }
            }
        }
        browser.start()
        guard receiver == nil else { return }
        // Sockets and the Bonjour registration are slow; the first frame must not wait for them.
        // The receiver is built here (it needs the device name), but it listens on its own queue:
        // opening sockets and registering on Bonjour must never block the first frame.
        begin(deviceName: UIDevice.current.name)
    }

    private func begin(deviceName: String) {
        guard receiver == nil else { return }
        // A v1 receiver, as the TV is: senders pair once with the code shown here and connect over TLS, their media
        // sealed; one that cannot pair is asked about each time. Without its certificate only the asking is left.
        let prompt = PromptBridge(self)
        var trust: ReceiverTrust?
        do {
            trust = try ReceiverTrust.load(dir: Home.support, prompt: prompt)
        } catch {
            logFailure("receive", "no TLS, older senders only: \(error.localizedDescription)")
        }
        let receiver = Receiver(
            name: deviceName, sink: relay, audioCodecs: CodecSettings.audio.codecs,
            videoPreference: CodecSettings.video.codec, trust: trust ?? ReceiverTrust.askOnly(prompt),
            inputDevices: ["touch", "stylus", "keyboard", "mouse", "gamepad"], touchPoints: InputState.maxContacts)
        receiver.input.onStatus = { [weak self] status in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.controlChanged(status) }
            }
        }
        surface?.input = receiver.input
        let pads = Gamepads()
        pads.onChange = { [weak self] index, pad in
            MainActor.assumeIsolated { self?.gamepad(index, pad) }
        }
        gamepads = pads
        receiver.makeAudio = { [weak self] input in
            // The sender names the audio codec in its start message; Opus needs the decoder path.
            let isOpus = receiver.audioCodec?.contains("opus") == true
            let sink: AudioSink = isOpus
                ? OpusSink(input: input)
                : PcmSink(input: input, rate: receiver.audioRate, frameMs: receiver.audioFrameMs)
            NSLog("Luch audio sink %@", isOpus ? "opus" : "pcm")
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.audio = sink }
            }
            return sink
        }
        receiver.onSession = { [weak self] sender in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.sessionChanged(sender) }
            }
        }
        receiver.onStats = { [weak self] stats in
            let fps = stats.fps
            let decodeMs = stats.decodeMs
            let lost = stats.lost
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.statsChanged(fps: fps, decodeMs: decodeMs, lost: lost) }
            }
        }
        receiver.onError = { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.failedToStart() }
            }
        }
        self.receiver = receiver
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try receiver.start()
            } catch {
                // The port or the Bonjour registration is unavailable; retrying recreates it.
                await MainActor.run { self?.phase = .failed }
            }
        }
    }

    /// The view only shows frames; the receiver lives independently, so a view that is not on
    /// screen yet does not stop the device from being discoverable.
    func attach(_ view: VideoSurfaceView) {
        surface = view
        relay.view = view
        view.setRotation(relay.rotation)
        view.input = receiver?.input
        view.controlEnabled = controlOn
        view.onBroken = { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.receiver?.requestKeyframe() }
            }
        }
    }

    /// Called when SwiftUI tears the surface down. Only our own view is cleared: a newer view may
    /// already have attached while the old one is still being dismantled.
    func detach(_ view: VideoSurfaceView) {
        guard surface === view else { return }
        surface = nil
        if relay.view === view {
            relay.view = nil
        }
    }

    // MARK: - debug launch

    /// Fills the presentation state for a `-luchUI` launch. The receiver is never created, so the
    /// session, the network and the audio path stay untouched; the numbers are the plausible values
    /// the HUD shows during a real session.
    func applyDebugLaunch(_ state: UIDebugLaunch.State) {
        resetStats()
        switch state {
        case .waiting, .settings:
            phase = .waiting
        case .streaming, .streamingHidden:
            senderName = "MacBook Pro — iQqator"
            fps = 52
            latencyMs = 14
            phase = .streaming
        case .ended:
            phase = .ended
        case .error:
            phase = .failed
        }
    }

    // MARK: - control over the sender

    private func controlChanged(_ s: ReceiverInput.Status) {
        control = s
        // A session without control (or its end) turns the switch off.
        if s == .unavailable { controlOn = false }
        updatePointerLock()
    }

    /// The pointer locked while controlling with the switch on; a mouse then moves the sender's pointer itself.
    private func updatePointerLock() {
        let lock = PointerLock.shared
        lock.wanted = controlOn && control == .controlling
        if lock.onChange == nil {
            lock.onChange = { [weak self] locked in self?.pointerLockChanged(locked) }
        }
        pointerLockChanged(lock.isLocked)
    }

    private func pointerLockChanged(_ locked: Bool) {
        let on = locked && controlOn && control == .controlling
        surface?.pointerLocked = on
        if !on { lockedMouse.reset() }
        lockedMouse.input = on ? receiver?.input : nil
    }

    /// A gamepad: it goes to the sender while it is controlled; its first press asks, with the switch on.
    private func gamepad(_ index: Int, _ pad: InputWire.Pad) {
        guard controlOn, let input = receiver?.input else { return }
        if input.status == .paused { input.resume() }
        if input.controlling {
            input.pad(index, pad)
        } else if pad.buttons != 0 {
            input.use(.gamepad)
        }
    }

    /// The words under the switch.
    var controlLine: String {
        let who = senderName.isEmpty ? tr("отправителем", uk: "відправником") : senderName
        // The sentences that begin with the sender need the other case of the words for one with no name.
        let subject = senderName.isEmpty ? tr("Отправитель", uk: "Відправник") : senderName
        switch control {
        case .unavailable: return ""
        case .idle, .paused:
            return controlOn
                ? tr("Коснитесь картинки, чтобы управлять: \(who)", uk: "Торкніться картинки, щоб керувати: \(who)") : ""
        case .asking:
            return tr("Ждём разрешения на управление: \(who)…", uk: "Чекаю дозволу на керування: \(who)…")
        case .controlling: return controlOn ? tr("Управление: \(who)", uk: "Керування: \(who)") : ""
        case .refused: return tr("\(subject) не разрешил управление", uk: "\(subject) не дозволив керування")
        case .takenBack: return tr("\(subject) забрал управление", uk: "\(subject) забрав керування")
        }
    }

    // MARK: - the receiver's questions

    func present(_ q: PendingQuestion) {
        questions.append(q)
    }

    /// The receiver is done with a question (answered, timed out, or the sender left).
    func withdraw(_ id: UUID) {
        questions.removeAll { $0.id == id }
    }

    /// The person answered the question on screen.
    func answer(_ q: PendingQuestion, _ a: PromptAnswer) {
        withdraw(q.id)
        q.answer(a)
    }

    // MARK: - actions

    func requestKeyframe() {
        receiver?.requestKeyframe()
    }

    /// "Отключиться": hide the picture and go back to discovery. The receiver stays advertised; it
    /// only ends the live session and tells the sender to stop, so no Bonjour re-registration races
    /// with a sender that is still connected.
    func disconnect() {
        let wasStreaming = sessionActive
        sessionActive = false
        relay.flush()
        surface = nil
        relay.view = nil
        resetStats()
        UIApplication.shared.isIdleTimerDisabled = false
        phase = .waiting
        if wasStreaming {
            receiver?.stopSession()
        }
    }

    /// "Искать снова": after a finished session the listener never stopped, so only the screen
    /// changes. After a failed start there is no receiver left, so build one.
    func searchAgain() {
        resetStats()
        phase = .waiting
        if receiver == nil {
            start()
        }
    }

    // MARK: - receiver callbacks (already on the main actor)

    private func sessionChanged(_ sender: String?) {
        if let sender {
            sessionActive = true
            senderName = Self.displayName(for: sender)
            resetStats()
            relay.resetRotation()
            UIApplication.shared.isIdleTimerDisabled = true
            phase = .streaming
        } else {
            let wasStreaming = sessionActive
            sessionActive = false
            relay.flush()
            relay.view = nil
            surface = nil
            relay.resetRotation()
            UIApplication.shared.isIdleTimerDisabled = false
            guard wasStreaming else { return }
            resetStats()
            // A finished sender must not leave the receiver stuck on an ended screen: the listener is still
            // running, so go straight back to discovery and accept the next broadcast automatically.
            phase = .waiting
        }
    }

    private func statsChanged(fps: Double, decodeMs: Double, lost: Int) {
        guard sessionActive else { return }
        self.fps = fps
        latencyMs = decodeMs
        lostFrames += lost
    }

    private func failedToStart() {
        sessionActive = false
        UIApplication.shared.isIdleTimerDisabled = false
        resetStats()
        phase = .failed
    }

    private func resetStats() {
        fps = 0
        latencyMs = 0
        lostFrames = 0
    }

    /// The control channel carries the mirroring mode ("mirror"), not a device name, so show a
    /// human label rather than a protocol token when there is nothing better.
    private static func displayName(for sender: String) -> String {
        let name = sender.trimmingCharacters(in: .whitespacesAndNewlines)
        let generic: Set<String> = ["", "mirror", "sender", "none"]
        return generic.contains(name.lowercased()) ? tr("Компьютер", uk: "Комп’ютер") : name
    }
}

#if DEBUG
extension Viewer {
    /// Previews need senders without waiting for mDNS; the setter is file-private, so the seed lives here.
    func seedPreviewSenders(_ names: [String]) {
        senders = names.map { SenderBrowser.Sender(id: $0, name: $0) }
    }

    func seedPreviewStreaming(sender: String, fps: Double = 60, latency: Double = 12) {
        phase = .streaming
        senderName = sender
        self.fps = fps
        latencyMs = latency
    }
}
#endif

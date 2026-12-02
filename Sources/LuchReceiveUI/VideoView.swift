// The picture of a sender's screen: an AVSampleBufferDisplayLayer fed with frames VideoToolbox has already decoded
// (LuchReceive's VideoDecoder), so the layer only composites.
// SPDX-License-Identifier: GPL-3.0-or-later
import AVFoundation
import AppKit
import LuchProto
import LuchReceive

/// The decoder's side of the picture: frames arrive on the decoder's thread, so this is not the view (AppKit's
/// views belong to the main thread) but the layer behind it, which takes samples from any thread.
final class LayerSink: VideoSink, @unchecked Sendable {
    let layer = AVSampleBufferDisplayLayer()
    /// The layer failed: the session should ask the sender for a keyframe.
    var onBroken: (@Sendable () -> Void)?
    private let snapshot = Snapshot()
    private let lock = NSLock()
    private var enqueued = 0
    private var size = CGSize.zero

    /// The video frame as sent, from the last picture: what input positions are measured against.
    var pictureSize: CGSize { lock.withLock { size } }

    init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
        layer.isOpaque = true
    }

    func enqueue(_ sample: CMSampleBuffer) {
        if let f = CMSampleBufferGetFormatDescription(sample) {
            let d = CMVideoFormatDescriptionGetDimensions(f)
            lock.withLock { size = CGSize(width: Int(d.width), height: Int(d.height)) }
        }
        let count = lock.withLock {
            enqueued += 1
            return enqueued
        }
        if count == 1 { log("receive: first picture") }
        if count % 600 == 0 {
            log("receive: \(count) frames, layer status \(layer.status.rawValue)")
        }
        snapshot.maybeSave(sample)
        if layer.status == .failed {
            layer.flush()
            onBroken?()
        }
        // The layer wants the buffer handed over (`sending`); nothing here touches it after this call.
        nonisolated(unsafe) let handed = sample
        layer.enqueue(handed)
    }

    func flush() {
        log("receive: flush, waiting for a keyframe")
        layer.flush()
    }

    func reset() {
        lock.withLock { enqueued = 0 }
        layer.flushAndRemoveImage()
    }
}

/// The view that shows the layer, and takes what the person does on it to the sender while it controls it
/// (PROTOCOL.md 4i): the mouse at its place in the picture through the letterbox, its buttons and wheel (a trackpad's
/// smooth), the keyboard by key position, a tablet pen with its pressure, tilt and rotation. Only while the window is
/// key and the sender granted control; ⌃⌥ together, or the window losing focus, gives everything back to this Mac.
/// macOS keeps its own shortcuts (⌘Tab, ⌘Space, Mission Control): they never reach an app.
final class VideoView: NSView {
    let sink: LayerSink
    /// The receiver's input; nil while no receiver runs.
    var input: ReceiverInput?
    private var buttons: UInt8 = 0
    /// Mac key codes of the modifiers held now (flagsChanged says only that one changed).
    private var modifiers: Set<UInt16> = []
    private var keyMonitor: Any?
    private var penNear: (eraser: Bool, id: UInt8)?

    init(frame: NSRect, sink: LayerSink) {
        self.sink = sink
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    override func makeBackingLayer() -> CALayer { sink.layer }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(
            NSTrackingArea(
                rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
                owner: self))
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.acceptsMouseMovedEvents = true
        if window == nil, let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if window != nil, keyMonitor == nil {
            // Keys go through a monitor: it sees a key's up even with ⌘ held (AppKit sends no keyUp then), and keeps
            // ⌘Q, ⌘W and the menu's other shortcuts for the sender while it is controlled.
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) {
                [weak self] e in
                guard let self, e.window === self.window, self.window?.isKeyWindow == true else { return e }
                return self.key(e) ? nil : e
            }
        }
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(
                self, selector: #selector(resignedKey), name: NSWindow.didResignKeyNotification,
                object: window)
        }
    }

    /// The window lost focus: this Mac takes its keyboard and mouse back; a click on the picture goes on.
    @objc private func resignedKey() { release() }

    /// Everything given back to this Mac (⌃⌥, focus lost): the sender lets everything go.
    func release() {
        buttons = 0
        modifiers = []
        penNear = nil
        input?.pause()
    }

    private var map: PictureMap { PictureMap(view: bounds.size, picture: sink.pictureSize) }

    private func wire(_ e: NSEvent) -> (x: UInt16, y: UInt16) {
        map.wire(convert(e.locationInWindow, from: nil))
    }

    /// Whether a click (or a pen) goes to the sender: controlling, or it starts control (a pause ends, the sender is
    /// asked the first time; that click itself is dropped).
    private func take(_ device: ReceiverInput.Device, _ e: NSEvent) -> Bool {
        guard let input else { return false }
        window?.makeFirstResponder(self)
        if input.status == .paused, map.onPicture(convert(e.locationInWindow, from: nil)) { input.resume() }
        return input.use(device)
    }

    // MARK: - mouse

    private func press(_ e: NSEvent, down: Bool) {
        if e.subtype == .tabletPoint {
            pen(e, touching: down)
            return
        }
        if down {
            guard take(.mouse, e) else { return }
        } else {
            guard input?.controlling == true else { return }
        }
        let bit: UInt8 =
            switch e.buttonNumber {
            case 0: InputState.left
            case 1: InputState.right
            case 2: InputState.middle
            case 3: InputState.back
            case 4: InputState.forward
            default: 0
            }
        buttons = down ? buttons | bit : buttons & ~bit
        input?.move(to: wire(e))
        input?.buttons(buttons)
    }

    private func moved(_ e: NSEvent) {
        if e.subtype == .tabletPoint, penNear != nil {
            pen(e, touching: e.type != .mouseMoved)
            return
        }
        guard input?.controlling == true else { return }
        input?.move(to: wire(e))
    }

    override func mouseDown(with e: NSEvent) { press(e, down: true) }
    override func mouseUp(with e: NSEvent) { press(e, down: false) }
    override func rightMouseDown(with e: NSEvent) { press(e, down: true) }
    override func rightMouseUp(with e: NSEvent) { press(e, down: false) }
    override func otherMouseDown(with e: NSEvent) { press(e, down: true) }
    override func otherMouseUp(with e: NSEvent) { press(e, down: false) }
    override func mouseMoved(with e: NSEvent) { moved(e) }
    override func mouseDragged(with e: NSEvent) { moved(e) }
    override func rightMouseDragged(with e: NSEvent) { moved(e) }
    override func otherMouseDragged(with e: NSEvent) { moved(e) }

    /// The wheel: 120 per notch, positive down / right, as the sender scrolls it the way this Mac would have. A
    /// trackpad's (precise deltas, in points) is smooth: libinput's 15 points a notch.
    override func scrollWheel(with e: NSEvent) {
        guard input?.controlling == true else { return }
        if e.hasPreciseScrollingDeltas {
            input?.wheel(dy: -Double(e.scrollingDeltaY) * 8, dx: -Double(e.scrollingDeltaX) * 8, smooth: true)
        } else {
            input?.wheel(
                dy: -Double(e.scrollingDeltaY) * 120, dx: -Double(e.scrollingDeltaX) * 120, smooth: false)
        }
    }

    // MARK: - a tablet's pen

    override func tabletProximity(with e: NSEvent) {
        if e.isEnteringProximity {
            penNear = (e.pointingDeviceType == .eraser, 0)
        } else {
            penNear = nil
            if input?.controlling == true { input?.touches([]) }
        }
    }

    private func pen(_ e: NSEvent, touching: Bool) {
        if touching, input?.controlling != true {
            guard take(.stylus, e) else { return }
        }
        guard input?.controlling == true else { return }
        let eraser = penNear?.eraser ?? (e.pointingDeviceType == .eraser)
        let (x, y) = wire(e)
        let barrel = e.buttonMask.contains(.penLowerSide)
        let contact = InputWire.Contact(
            id: 0, tool: eraser ? .eraser : .stylus, button: barrel, hover: !touching,
            x: x, y: y, pressure: touching ? PictureMap.norm(Double(e.pressure)) : 0)
        // AppKit's tilt is −1…1 with y towards the top of the tablet; the wire's y points down.
        let tilt = PenAngles.tilt(unitX: Double(e.tilt.x), unitY: -Double(e.tilt.y))
        var buttons: UInt8 = barrel ? InputWire.Pen.barrel : 0
        if e.buttonMask.contains(.penUpperSide) { buttons |= InputWire.Pen.barrel2 }
        let pen = InputWire.Pen(
            id: 0, valid: InputWire.Pen.tilt | InputWire.Pen.rotation | InputWire.Pen.buttons,
            tiltX: tilt.x, tiltY: tilt.y,
            rotation: PenAngles.rotation(Double(e.rotation) * .pi / 180), penButtons: buttons)
        input?.touches([contact], pens: [pen])
    }

    // MARK: - keys

    /// A key event while this window is key; true when it went to the sender (and is kept from this Mac).
    private func key(_ e: NSEvent) -> Bool {
        guard let input else { return false }
        if e.type == .flagsChanged { return modifier(e, input) }
        guard input.controlling else {
            // The first key asks for control; it is dropped either way.
            if e.type == .keyDown, [.idle, .takenBack].contains(input.status) { input.use(.keyboard) }
            return false
        }
        // The sender repeats a held key itself.
        if e.type == .keyDown, e.isARepeat { return true }
        guard let code = EvdevKeys.fromMac(e.keyCode) else { return true }
        input.key(code, down: e.type == .keyDown)
        return true
    }

    private func modifier(_ e: NSEvent, _ input: ReceiverInput) -> Bool {
        let down = !modifiers.contains(e.keyCode)
        if down { modifiers.insert(e.keyCode) } else { modifiers.remove(e.keyCode) }
        // ⌃⌥ together, nothing else: control goes back to this Mac.
        let flags = e.modifierFlags.intersection([.control, .option, .command, .shift])
        if down, flags == [.control, .option], input.controlling {
            release()
            return true
        }
        guard input.controlling, let code = EvdevKeys.fromMac(e.keyCode) else { return false }
        if code == EvdevKeys.capsLock {
            // Caps Lock says only that its light changed: a press, down and up.
            input.key(code, down: true)
            input.key(code, down: false)
            modifiers.remove(e.keyCode)
        } else {
            input.key(code, down: down)
        }
        return true
    }
}

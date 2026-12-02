// The iPad (or iPhone) driving the sender (PROTOCOL.md 4i and input-v1): with the control switch on, what is done on
// the picture goes to the sender. Fingers are direct multitouch; the Apple Pencil is a pen with its pressure, tilt
// (altitude and azimuth), roll (Pencil Pro), hover height (iPad Pro M2 and later) and squeeze and double-tap, every
// coalesced sample sent so a stroke keeps its detail; a hardware keyboard goes by key position; a mouse or trackpad
// is the pointer at its place in the picture, its buttons, and its scrolling. Gamepads come from the Viewer.
// SPDX-License-Identifier: GPL-3.0-or-later
import LuchProto
import LuchReceive
import UIKit

extension VideoSurfaceView: UIPencilInteractionDelegate {
    func setUpInput() {
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:)))
        addGestureRecognizer(hover)
        hoverRecognizer = hover
        // Two fingers on a trackpad, or a mouse's wheel: no touches, only scrolling.
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
        scroll.allowedScrollTypesMask = .all
        scroll.maximumNumberOfTouches = 0
        addGestureRecognizer(scroll)
        scrollRecognizer = scroll
        let pencil = UIPencilInteraction(delegate: self)
        addInteraction(pencil)
    }

    func controlChanged(from was: Bool) {
        guard controlEnabled != was else { return }
        if controlEnabled {
            becomeFirstResponder()
            input?.resume()
        } else {
            contactIDs = [:]
            contactTouches = [:]
            hovering = nil
            pointerButtons = 0
            input?.pause()
            resignFirstResponder()
        }
    }

    override var canBecomeFirstResponder: Bool { controlEnabled }

    private var map: PictureMap { PictureMap(view: bounds.size, picture: pictureSize) }

    /// Whether what `device` does goes to the sender now; the first use asks it (and is dropped).
    private func goes(_ device: ReceiverInput.Device) -> Bool {
        guard controlEnabled, let input else { return false }
        if input.status == .paused { input.resume() }
        return input.use(device)
    }

    // MARK: - touches: fingers, the Pencil, a pointer's clicks

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard controlEnabled else { return super.touchesBegan(touches, with: event) }
        track(touches, event: event, ended: false)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard controlEnabled else { return super.touchesMoved(touches, with: event) }
        track(touches, event: event, ended: false)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard controlEnabled else { return super.touchesEnded(touches, with: event) }
        track(touches, event: event, ended: true)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard controlEnabled else { return super.touchesCancelled(touches, with: event) }
        track(touches, event: event, ended: true)
    }

    private func track(_ touches: Set<UITouch>, event: UIEvent?, ended: Bool) {
        let pointer = touches.filter { $0.type == .indirectPointer }
        if !pointer.isEmpty, !pointerLocked { click(pointer, event: event, ended: ended) }
        let direct = touches.filter { $0.type != .indirectPointer }
        guard !direct.isEmpty else { return }
        let device: ReceiverInput.Device = direct.contains { $0.type == .pencil } ? .stylus : .touch
        for t in direct {
            let key = ObjectIdentifier(t)
            if ended {
                contactIDs[key] = nil
                contactTouches[key] = nil
            } else if contactIDs[key] == nil {
                guard let id = (0..<UInt8(InputState.maxContacts)).first(where: { !contactIDs.values.contains($0) })
                else { continue }
                contactIDs[key] = id
                contactTouches[key] = t
            }
        }
        guard goes(device) else {
            if ended, contactIDs.isEmpty { hovering = nil }
            return
        }
        // The Pencil's samples since the last event, each as a state of its own: no detail of a stroke is lost.
        if let pencil = direct.first(where: { $0.type == .pencil }), !ended,
           let samples = event?.coalescedTouches(for: pencil), samples.count > 1 {
            for sample in samples.dropLast() { send(replacing: pencil, with: sample) }
        }
        send(replacing: nil, with: nil)
    }

    /// Every contact down now, the Pencil's own sample in place of its touch when given.
    private func send(replacing pencil: UITouch?, with sample: UITouch?) {
        var contacts: [InputWire.Contact] = []
        var pens: [InputWire.Pen] = []
        for (key, t) in contactTouches.sorted(by: { contactIDs[$0.key]! < contactIDs[$1.key]! }) {
            guard let id = contactIDs[key] else { continue }
            let s = (pencil === t ? sample : nil) ?? t
            let (x, y) = map.wire(s.location(in: self))
            let pressure = s.maximumPossibleForce > 0 ? PictureMap.norm(Double(s.force / s.maximumPossibleForce)) : 0
            if t.type == .pencil {
                contacts.append(InputWire.Contact(id: id, tool: .stylus, x: x, y: y, pressure: pressure))
                pens.append(pen(id: id, altitude: s.altitudeAngle, azimuth: s.azimuthAngle(in: self),
                                roll: s.rollAngle, distance: 0))
            } else {
                contacts.append(InputWire.Contact(id: id, tool: .finger, x: x, y: y, pressure: pressure))
            }
        }
        if contacts.isEmpty, let h = hovering {
            contacts.append(h.contact)
            pens.append(h.pen)
        }
        input?.touches(contacts, pens: pens)
    }

    private func pen(id: UInt8, altitude: CGFloat, azimuth: CGFloat, roll: CGFloat, distance: UInt16)
        -> InputWire.Pen
    {
        let tilt = PenAngles.tilt(altitude: Double(altitude), azimuth: Double(azimuth))
        // A roll of exactly 0 is a Pencil that has none (only the Pencil Pro turns).
        var valid = InputWire.Pen.tilt | InputWire.Pen.distance | InputWire.Pen.buttons
        if roll != 0 { valid |= InputWire.Pen.rotation }
        return InputWire.Pen(id: id, valid: valid, tiltX: tilt.x, tiltY: tilt.y,
                             rotation: PenAngles.rotation(Double(roll)), distance: distance, penButtons: pencilButtons)
    }

    // MARK: - the Pencil near the glass, and the pointer moving

    @objc private func hovered(_ g: UIHoverGestureRecognizer) {
        guard controlEnabled else { return }
        let at = map.wire(g.location(in: self))
        // Only the Pencil hovers above the glass; a pointer (mouse, trackpad) is always at zero.
        if g.zOffset > 0 {
            switch g.state {
            case .began, .changed:
                guard goes(.stylus) else { return }
                let id = UInt8(InputState.maxContacts - 1)
                let contact = InputWire.Contact(id: id, tool: .stylus, hover: true, x: at.x, y: at.y)
                hovering = (contact, pen(id: id, altitude: g.altitudeAngle, azimuth: g.azimuthAngle(in: self),
                                         roll: g.rollAngle, distance: PictureMap.norm(Double(g.zOffset))))
                if contactTouches.isEmpty { send(replacing: nil, with: nil) }
            default:
                hovering = nil
                if contactTouches.isEmpty { input?.touches([]) }
            }
            return
        }
        guard [.began, .changed].contains(g.state), !pointerLocked, input?.controlling == true else { return }
        input?.move(to: at)
    }

    /// A mouse's or trackpad's click: the pointer's buttons, where it is.
    private func click(_ touches: Set<UITouch>, event: UIEvent?, ended: Bool) {
        guard let t = touches.first else { return }
        if !ended { guard goes(.mouse) else { return } } else { guard input?.controlling == true else { return } }
        let mask = event?.buttonMask ?? .primary
        var b: UInt8 = 0
        if !ended {
            if mask.contains(.primary) { b |= InputState.left }
            if mask.contains(.secondary) { b |= InputState.right }
            if mask.contains(.button(3)) { b |= InputState.middle }
        }
        pointerButtons = b
        input?.move(to: map.wire(t.location(in: self)))
        input?.buttons(b)
    }

    /// Scrolling (two fingers on a trackpad, a wheel), smooth: libinput's 15 points a notch, 120 a notch.
    @objc private func scrolled(_ g: UIPanGestureRecognizer) {
        guard controlEnabled, !pointerLocked, input?.controlling == true || goes(.mouse) else { return }
        let t = g.translation(in: self)
        switch g.state {
        case .began:
            scrollLast = .zero
        case .changed:
            let d = CGPoint(x: t.x - scrollLast.x, y: t.y - scrollLast.y)
            scrollLast = t
            input?.wheel(dy: -Double(d.y) * 8, dx: -Double(d.x) * 8, smooth: true)
        default:
            scrollLast = .zero
        }
    }

    // MARK: - the Pencil's squeeze and double-tap

    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        guard controlEnabled else { return }
        pencilButtons |= InputWire.Pen.doubleTap
        resendPen()
        // A 100 ms pulse.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            self.pencilButtons &= ~InputWire.Pen.doubleTap
            self.resendPen()
        }
    }

    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        guard controlEnabled else { return }
        if squeeze.phase == .began || squeeze.phase == .changed {
            pencilButtons |= InputWire.Pen.squeeze
        } else {
            pencilButtons &= ~InputWire.Pen.squeeze
        }
        resendPen()
    }

    /// The pen record again with the buttons as they are now; it rides on a contact, so only while the Pencil is
    /// down or hovering.
    private func resendPen() {
        guard input?.controlling == true else { return }
        if var h = hovering {
            h.pen.penButtons = pencilButtons
            h.pen.valid |= InputWire.Pen.buttons
            hovering = h
        }
        if !contactTouches.isEmpty || hovering != nil { send(replacing: nil, with: nil) }
    }

    // MARK: - a hardware keyboard

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard controlEnabled, keys(presses, down: true) else { return super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard controlEnabled, keys(presses, down: false) else { return super.pressesEnded(presses, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard controlEnabled, keys(presses, down: false) else { return super.pressesCancelled(presses, with: event) }
    }

    /// Keys by position (USB HID usage to evdev); true when they went to the sender.
    private func keys(_ presses: Set<UIPress>, down: Bool) -> Bool {
        let codes = presses.compactMap { $0.key.flatMap { EvdevKeys.fromHID($0.keyCode.rawValue) } }
        guard !codes.isEmpty else { return false }
        if down { guard goes(.keyboard) else { return true } } else { guard input?.controlling == true else { return true } }
        for c in codes { input?.key(c, down: down) }
        return true
    }
}

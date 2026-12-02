// Gamepads plugged into this Mac or iPad, as the gamepad record carries them (PROTOCOL.md 4i): up to four, the SDL
// button order, sticks −32768…32767 with y positive down, triggers 0…65535. GameController delivers them only while
// the app is in front, which is when the person is looking at the picture.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import GameController
import LuchProto

public final class Gamepads: NSObject, @unchecked Sendable {
    /// Called on the main thread with a pad's index and state on every change, `connected` false when it went.
    public var onChange: ((Int, InputWire.Pad) -> Void)?
    private var slots: [GCController?] = Array(repeating: nil, count: InputState.maxPads)

    public override init() {
        super.init()
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(connected(_:)), name: .GCControllerDidConnect, object: nil)
        nc.addObserver(
            self, selector: #selector(disconnected(_:)), name: .GCControllerDidDisconnect, object: nil)
        GCController.controllers().forEach(attach)
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    /// Whether a gamepad is plugged in now.
    public var any: Bool { slots.contains { $0 != nil } }

    @objc private func connected(_ n: Notification) {
        (n.object as? GCController).map(attach)
    }

    @objc private func disconnected(_ n: Notification) {
        guard let c = n.object as? GCController, let i = slots.firstIndex(where: { $0 === c }) else { return }
        slots[i] = nil
        onChange?(i, InputWire.Pad(index: UInt8(i), connected: false))
    }

    private func attach(_ c: GCController) {
        guard let pad = c.extendedGamepad, !slots.contains(where: { $0 === c }),
            let i = slots.firstIndex(where: { $0 == nil })
        else { return }
        slots[i] = c
        pad.valueChangedHandler = { [weak self] g, _ in
            self?.onChange?(i, Self.state(g, index: i))
        }
        onChange?(i, Self.state(pad, index: i))
    }

    /// One gamepad as the record has it.
    public static func state(_ g: GCExtendedGamepad, index: Int) -> InputWire.Pad {
        let order: [GCControllerButtonInput?] = [
            g.buttonA, g.buttonB, g.buttonX, g.buttonY, g.buttonOptions, g.buttonHome, g.buttonMenu,
            g.leftThumbstickButton, g.rightThumbstickButton, g.leftShoulder, g.rightShoulder,
            g.dpad.up, g.dpad.down, g.dpad.left, g.dpad.right,
        ]
        var buttons: UInt32 = 0
        for (bit, b) in order.enumerated() where b?.isPressed == true { buttons |= 1 << UInt32(bit) }
        return InputWire.Pad(
            index: UInt8(index), connected: true, buttons: buttons,
            left: (axis(g.leftThumbstick.xAxis.value), axis(-g.leftThumbstick.yAxis.value)),
            right: (axis(g.rightThumbstick.xAxis.value), axis(-g.rightThumbstick.yAxis.value)),
            triggers: (trigger(g.leftTrigger.value), trigger(g.rightTrigger.value)))
    }

    /// −1…1 as −32768…32767 (GameController's y points up; the record's down, so the caller turns it).
    public static func axis(_ v: Float) -> Int16 {
        Int16(max(-32768, min(32767, (Double(v) * 32767).rounded())))
    }

    public static func trigger(_ v: Float) -> UInt16 {
        UInt16(max(0, min(65535, (Double(v) * 65535).rounded())))
    }
}

// The input state of one session and its datagrams (PROTOCOL.md 4i, and the pen record and sealed input of input-v1):
// state, not events: every contact down now with its pen details, running totals of relative motion and wheel, the
// gamepads as they are; only keys go as numbered events, repeated for 300 ms. A lost datagram loses nothing but an
// in-between position. The Android receiver's InputWire.java, in Swift. Times are passed in: the tests go through
// it in no time.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto

public struct InputState {
    public static let maxContacts = 16, maxPads = 4, maxKeyEvents = 32, maxHeld = 16
    /// How long a key event is repeated in every datagram, in seconds; an unplugged gamepad is said so as long.
    public static let keyRepeat = 0.3
    /// Pointer buttons, as in the record.
    public static let left: UInt8 = 1, right: UInt8 = 2, middle: UInt8 = 4, back: UInt8 = 8,
        forward: UInt8 = 16

    public let token: UInt64
    /// What the grant's `accept` lets go out: "touch" (and "pen"), "pointer", "keyboard", "gamepad".
    public var accept: Set<String>
    /// The session's media key when the grant said `"sealed":true`.
    public var seal: MediaSeal?
    private var seq: UInt32 = 0
    private var changedUS: UInt32 = 0

    private var touchUsed = false
    public private(set) var contacts: [InputWire.Contact] = []
    private var pens: [InputWire.Pen] = []

    private var pointerUsed = false
    public private(set) var buttons: UInt8 = 0
    private var abs: (x: UInt16, y: UInt16)?
    private var smooth = false
    private var rel: (x: Int32, y: Int32) = (0, 0)
    private var relRest: (x: Double, y: Double) = (0, 0)
    private var wheelTotal: (y: Int32, x: Int32) = (0, 0)
    private var wheelRest: (y: Double, x: Double) = (0, 0)

    private var keysUsed = false
    private var nextKey: UInt16 = 0
    private var keyEvents: [(number: UInt16, code: UInt16, down: Bool, at: TimeInterval)] = []
    public private(set) var held: [UInt16] = []

    private var pads: [InputWire.Pad?] = Array(repeating: nil, count: maxPads)
    private var padGone: [TimeInterval] = Array(repeating: 0, count: maxPads)

    public init(
        token: UInt64, accept: Set<String> = ["touch", "pen", "pointer", "keyboard", "gamepad"],
        seal: MediaSeal? = nil
    ) {
        self.token = token
        self.accept = accept
        self.seal = seal
    }

    /// "0123456789abcdef" from the grant; nil for anything else.
    public static func token(_ hex: String?) -> UInt64? {
        guard let hex, hex.count == 16 else { return nil }
        return UInt64(hex, radix: 16)
    }

    // MARK: - what the person does

    /// Every contact down now (fingers, a stylus touching or hovering), and what the stylus's pen record adds.
    public mutating func setContacts(_ now: [InputWire.Contact], pens: [InputWire.Pen] = [], us: UInt32) {
        touchUsed = true
        contacts = Array(now.prefix(Self.maxContacts))
        let ids = Set(contacts.map(\.id))
        self.pens = pens.filter { ids.contains($0.id) }
        changedUS = us
    }

    public mutating func setButtons(_ b: UInt8, us: UInt32) {
        pointerUsed = true
        buttons = b & 0x1f
        changedUS = us
    }

    /// The pointer to a point of the picture (0…65535 each way).
    public mutating func moveTo(_ x: UInt16, _ y: UInt16, us: UInt32) {
        pointerUsed = true
        abs = (x, y)
        changedUS = us
    }

    /// Relative motion in logical pixels of the sender's area (the record counts sixteenths of one).
    public mutating func moveBy(_ dx: Double, _ dy: Double, us: UInt32) {
        pointerUsed = true
        let (x, y) = (relRest.x + dx * 16, relRest.y + dy * 16)
        let (ix, iy) = (x.rounded(.towardZero), y.rounded(.towardZero))
        rel = (rel.x &+ Int32(ix), rel.y &+ Int32(iy))
        relRest = (x - ix, y - iy)
        changedUS = us
    }

    /// Wheel motion, 120 per notch, positive down / right; `smooth` for a touchpad's two fingers.
    public mutating func wheel(dy: Double, dx: Double, smooth: Bool, us: UInt32) {
        pointerUsed = true
        self.smooth = smooth
        let (y, x) = (wheelRest.y + dy, wheelRest.x + dx)
        let (iy, ix) = (y.rounded(.towardZero), x.rounded(.towardZero))
        wheelTotal = (wheelTotal.y &+ Int32(iy), wheelTotal.x &+ Int32(ix))
        wheelRest = (y - iy, x - ix)
        changedUS = us
    }

    /// A key went down or up (an evdev code). Repeats of a held key are the sender's own, not sent.
    public mutating func key(_ code: UInt16, down: Bool, now: TimeInterval, us: UInt32) {
        guard code > 0, code <= 0x2ff, down != held.contains(code) else { return }
        if down {
            guard held.count < Self.maxHeld else { return }
            held.append(code)
        } else {
            held.removeAll { $0 == code }
        }
        keysUsed = true
        keyEvents.append((nextKey, code, down, now))
        nextKey &+= 1
        if keyEvents.count > Self.maxKeyEvents { keyEvents.removeFirst(keyEvents.count - Self.maxKeyEvents) }
        changedUS = us
    }

    public mutating func pad(_ index: Int, _ p: InputWire.Pad, now: TimeInterval, us: UInt32) {
        guard index >= 0, index < Self.maxPads else { return }
        var c = p
        c.index = UInt8(index)
        if !c.connected, pads[index]?.connected != false { padGone[index] = now }
        pads[index] = c
        changedUS = us
    }

    /// Everything let go: control paused or taken back, the window or the screen gone.
    public mutating func releaseAll(now: TimeInterval, us: UInt32) {
        contacts = []
        pens = []
        buttons = 0
        for code in held { key(code, down: false, now: now, us: us) }
        for i in pads.indices {
            guard let p = pads[i], p.connected else { continue }
            pads[i] = InputWire.Pad(index: p.index, connected: true)
        }
        changedUS = us
    }

    /// Anything held or moving: the state is sent again every 50 ms while this is so.
    public func active(now: TimeInterval) -> Bool {
        if !contacts.isEmpty || buttons != 0 || !held.isEmpty { return true }
        if let last = keyEvents.last, now - last.at < Self.keyRepeat { return true }
        return pads.contains { p in p.map { !$0.connected || !Self.neutral($0) } ?? false }
    }

    static func neutral(_ p: InputWire.Pad) -> Bool {
        p.buttons == 0 && Swift.abs(Int(p.left.x)) < 2048 && Swift.abs(Int(p.left.y)) < 2048
            && Swift.abs(Int(p.right.x)) < 2048 && Swift.abs(Int(p.right.y)) < 2048
            && p.triggers.left < 2048 && p.triggers.right < 2048
    }

    // MARK: - the datagram

    /// The records of every device used in this session that the grant accepts.
    public mutating func records(now: TimeInterval) -> [InputWire.Record] {
        var out: [InputWire.Record] = []
        if touchUsed, !accept.isDisjoint(with: ["touch", "pen"]) {
            out.append(.touch(contacts))
            if !pens.isEmpty { out.append(.pen(pens)) }
        }
        if pointerUsed, accept.contains("pointer") {
            out.append(
                .pointer(
                    InputWire.Pointer(
                        buttons: buttons, abs: abs, smooth: smooth, rel: rel,
                        wheel: wheelTotal)))
        }
        if keysUsed, accept.contains("keyboard") {
            keyEvents.removeAll { now - $0.at >= Self.keyRepeat }
            out.append(
                .keys(
                    InputWire.Keys(
                        first: keyEvents.first?.number ?? nextKey,
                        events: keyEvents.map { ($0.code, $0.down) }, held: held)))
        }
        for i in pads.indices {
            if let p = pads[i], !p.connected, now - padGone[i] >= Self.keyRepeat { pads[i] = nil }
            if let p = pads[i], accept.contains("gamepad") { out.append(.gamepad(p)) }
        }
        return out
    }

    /// The next datagram: sealed when the grant said so.
    public mutating func encode(now: TimeInterval) -> [UInt8] {
        let p = InputWire.Packet(seq: seq, timeUS: changedUS, token: token, records: records(now: now))
        seq &+= 1
        return InputWire.encode(p, seal: seal)
    }
}

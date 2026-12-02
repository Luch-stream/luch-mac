// Input datagrams from the receiver (PROTOCOL.md 4i): a 20-byte header, then type-length records. The records carry
// state, not events, so one lost datagram costs only an in-between position. The same format as luchd's wire.rs.
// Here, in LuchProto, for both halves: the sender parses (LuchEngine), the receiver encodes (LuchReceive).
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum InputWire {
    public static let kind: UInt8 = 3
    public static let version: UInt8 = 0
    /// Sealed input (input-v1): the header in the clear, the records sealed under the session's media key.
    public static let versionSealed: UInt8 = 1
    public static let header = 20

    public static let recTouch: UInt8 = 1
    public static let recPointer: UInt8 = 2
    public static let recKeys: UInt8 = 3
    public static let recGamepad: UInt8 = 4
    /// The pen's tilt, rotation, distance and buttons, for the stylus contacts of a touch record (input-v1 B).
    public static let recPen: UInt8 = 5

    public enum Tool: UInt8 {
        case finger = 1, stylus = 2, eraser = 3
    }

    /// One contact that is down (or a stylus hovering) now.
    public struct Contact: Equatable {
        public var id: UInt8
        public var tool: Tool
        /// The stylus's barrel button.
        public var button = false
        /// Near the screen, not touching it (a stylus only).
        public var hover = false
        public var x: UInt16
        public var y: UInt16
        /// 0..65535, 0 when the receiver does not know.
        public var pressure: UInt16 = 0

        public init(id: UInt8, tool: Tool, button: Bool = false, hover: Bool = false, x: UInt16, y: UInt16,
                    pressure: UInt16 = 0) {
            self.id = id
            self.tool = tool
            self.button = button
            self.hover = hover
            self.x = x
            self.y = y
            self.pressure = pressure
        }
    }

    public struct Pointer: Equatable {
        /// bit 0 left, 1 right, 2 middle, 3 back, 4 forward.
        public var buttons: UInt8 = 0
        public var abs: (x: UInt16, y: UInt16)?
        /// The wheel comes from a touchpad: continuous, not in notches.
        public var smooth = false
        /// Running totals since the session began, 1/16 logical pixel.
        public var rel: (x: Int32, y: Int32) = (0, 0)
        /// Running totals, 120 per notch, positive down / right.
        public var wheel: (y: Int32, x: Int32) = (0, 0)

        public init(buttons: UInt8 = 0, abs: (x: UInt16, y: UInt16)? = nil, smooth: Bool = false,
                    rel: (x: Int32, y: Int32) = (0, 0), wheel: (y: Int32, x: Int32) = (0, 0)) {
            self.buttons = buttons
            self.abs = abs
            self.smooth = smooth
            self.rel = rel
            self.wheel = wheel
        }

        public static func == (a: Pointer, b: Pointer) -> Bool {
            a.buttons == b.buttons && a.abs?.x == b.abs?.x && a.abs?.y == b.abs?.y && a.smooth == b.smooth
                && a.rel == b.rel && a.wheel == b.wheel
        }
    }

    public struct Keys: Equatable {
        /// Number of the first event in `events`; the next ones count up from it.
        public var first: UInt16
        public var events: [(code: UInt16, down: Bool)]
        public var held: [UInt16]

        public init(first: UInt16, events: [(code: UInt16, down: Bool)], held: [UInt16]) {
            self.first = first
            self.events = events
            self.held = held
        }

        public static func == (a: Keys, b: Keys) -> Bool {
            a.first == b.first && a.held == b.held && a.events.count == b.events.count
                && zip(a.events, b.events).allSatisfy { $0.code == $1.code && $0.down == $1.down }
        }
    }

    public struct Pad: Equatable {
        public var index: UInt8
        public var connected: Bool
        /// SDL order: A, B, X, Y, back, guide, start, left stick, right stick, LB, RB, up, down, left, right.
        public var buttons: UInt32 = 0
        public var left: (x: Int16, y: Int16) = (0, 0)
        public var right: (x: Int16, y: Int16) = (0, 0)
        public var triggers: (left: UInt16, right: UInt16) = (0, 0)

        public init(index: UInt8, connected: Bool, buttons: UInt32 = 0, left: (x: Int16, y: Int16) = (0, 0),
                    right: (x: Int16, y: Int16) = (0, 0), triggers: (left: UInt16, right: UInt16) = (0, 0)) {
            self.index = index
            self.connected = connected
            self.buttons = buttons
            self.left = left
            self.right = right
            self.triggers = triggers
        }

        public static func == (a: Pad, b: Pad) -> Bool {
            a.index == b.index && a.connected == b.connected && a.buttons == b.buttons && a.left == b.left
                && a.right == b.right && a.triggers == b.triggers
        }
    }

    /// What a pen adds to its type-1 contact `id` (input-v1 B). Only what `valid` says is known counts.
    public struct Pen: Equatable {
        public static let tilt: UInt8 = 1, rotation: UInt8 = 2, distance: UInt8 = 4, buttons: UInt8 = 8
        /// Bits of `penButtons`: the barrel button, the second one, a squeeze (Pencil Pro), a double-tap (a pulse).
        public static let barrel: UInt8 = 1, barrel2: UInt8 = 2, squeeze: UInt8 = 4, doubleTap: UInt8 = 8

        public var id: UInt8
        public var valid: UInt8
        /// From the screen's normal towards +x (right) / +y (down), hundredths of a degree, −9000…9000.
        public var tiltX: Int16
        public var tiltY: Int16
        /// About the barrel, hundredths of a degree, 0…35999.
        public var rotation: UInt16
        /// Above the screen while hovering: 0 touching … 65535 at the edge of detection.
        public var distance: UInt16
        public var penButtons: UInt8

        public init(id: UInt8, valid: UInt8 = 0, tiltX: Int16 = 0, tiltY: Int16 = 0, rotation: UInt16 = 0,
                    distance: UInt16 = 0, penButtons: UInt8 = 0) {
            self.id = id
            self.valid = valid
            self.tiltX = tiltX
            self.tiltY = tiltY
            self.rotation = rotation
            self.distance = distance
            self.penButtons = penButtons
        }
    }

    public enum Record: Equatable {
        case touch([Contact])
        case pointer(Pointer)
        case keys(Keys)
        case gamepad(Pad)
        case pen([Pen])
    }

    public struct Packet: Equatable {
        public var seq: UInt32
        public var timeUS: UInt32
        public var token: UInt64
        public var records: [Record]

        public init(seq: UInt32, timeUS: UInt32 = 0, token: UInt64, records: [Record]) {
            self.seq = seq
            self.timeUS = timeUS
            self.token = token
            self.records = records
        }
    }

    public enum ParseError: Error, Equatable {
        case short, notInput, unknownVersion, badRecord, recordCutShort
        /// Sealed input was granted and this datagram is not sealed (no downgrade), or it was and does not open.
        case notSealed, doesNotOpen
    }

    /// `a` comes after `b` in a wrapping u32 sequence.
    public static func newer(_ a: UInt32, _ b: UInt32) -> Bool {
        a != b && a &- b < 1 << 31
    }

    /// `a` comes after `b` in a wrapping u16 event numbering.
    public static func newer16(_ a: UInt16, _ b: UInt16) -> Bool {
        a != b && a &- b < 1 << 15
    }

    /// One datagram, as luchd's wire.rs encodes it: the header, then each record with its type and length.
    /// With `seal` (the grant said `"sealed":true`), a version-1 datagram: the records sealed under the session's media
    /// key, the header in the clear and bound to them (input-v1 A).
    public static func encode(_ p: Packet, seal: MediaSeal? = nil) -> [UInt8] {
        var out: [UInt8] = [kind, seal == nil ? version : versionSealed, 0, 0]
        out.reserveCapacity(header + 64)
        func be<T: FixedWidthInteger>(_ v: T, _ b: inout [UInt8]) { withUnsafeBytes(of: v.bigEndian) { b += $0 } }
        be(p.seq, &out)
        be(p.timeUS, &out)
        be(p.token, &out)
        for rec in p.records {
            var b: [UInt8] = []
            let type: UInt8
            switch rec {
            case let .touch(cs):
                b.append(UInt8(cs.count))
                for c in cs {
                    b += [c.id, c.tool.rawValue | (c.button ? 0x40 : 0) | (c.hover ? 0x80 : 0)]
                    for v in [c.x, c.y, c.pressure] { be(v, &b) }
                }
                type = recTouch
            case let .pointer(p):
                b += [p.buttons, (p.abs != nil ? 1 : 0) | (p.smooth ? 2 : 0)]
                be(p.abs?.x ?? 0, &b)
                be(p.abs?.y ?? 0, &b)
                for v in [p.rel.x, p.rel.y, p.wheel.y, p.wheel.x] { be(v, &b) }
                type = recPointer
            case let .keys(k):
                be(k.first, &b)
                b.append(UInt8(k.events.count))
                for e in k.events {
                    be(e.code, &b)
                    b.append(e.down ? 1 : 0)
                }
                b.append(UInt8(k.held.count))
                for c in k.held { be(c, &b) }
                type = recKeys
            case let .gamepad(g):
                b += [g.index, g.connected ? 1 : 0]
                be(g.buttons, &b)
                for v in [g.left.x, g.left.y, g.right.x, g.right.y] { be(v, &b) }
                be(g.triggers.left, &b)
                be(g.triggers.right, &b)
                type = recGamepad
            case let .pen(pens):
                b.append(UInt8(pens.count))
                for pen in pens {
                    b += [pen.id, pen.valid]
                    be(pen.tiltX, &b)
                    be(pen.tiltY, &b)
                    be(pen.rotation, &b)
                    be(pen.distance, &b)
                    b.append(pen.penButtons)
                }
                type = recPen
            }
            out += [type, UInt8(b.count)] + b
        }
        guard let seal else { return out }
        let head = Array(out[0..<header])
        return head + seal.sealInput(header: head, records: Array(out[header...]))
    }

    /// The token where a datagram carries it, without parsing the rest.
    public static func token(of buf: [UInt8]) -> UInt64? {
        guard buf.count >= header else { return nil }
        var r = Reader(buf[12..<20])
        return r.u64()
    }

    /// Parses one datagram. A record cut short or malformed spoils the whole datagram (it is garbage, not input);
    /// an unknown record type is skipped.
    /// `seal`: sealed input was granted in this session; then only a version-1 datagram that opens counts.
    public static func parse(_ buf: [UInt8], seal: MediaSeal? = nil) throws -> Packet {
        guard buf.count >= header else { throw ParseError.short }
        guard buf[0] == kind else { throw ParseError.notInput }
        var body = Array(buf[header...])
        switch (buf[1], seal) {
        case (version, nil):
            break
        case (version, .some):
            throw ParseError.notSealed
        case (versionSealed, .some(let s)):
            guard let plain = s.openInput(header: Array(buf[0..<header]), sealed: body) else {
                throw ParseError.doesNotOpen
            }
            body = plain
        default:
            throw ParseError.unknownVersion
        }
        var h = Reader(buf[4..<header])
        let seq = h.u32()!, time = h.u32()!, token = h.u64()!
        var rest = Reader(body[...])
        var records: [Record] = []
        while !rest.isEmpty {
            guard let type = rest.u8(), let len = rest.u8() else { throw ParseError.badRecord }
            guard let body = rest.take(Int(len)) else { throw ParseError.recordCutShort }
            var r = Reader(body)
            let record: Record?
            switch type {
            case recTouch: record = touch(&r)
            case recPointer: record = pointer(&r)
            case recKeys: record = keys(&r)
            case recGamepad: record = gamepad(&r)
            case recPen: record = pen(&r)
            default: continue
            }
            guard let record else { throw ParseError.badRecord }
            records.append(record)
        }
        return Packet(seq: seq, timeUS: time, token: token, records: records)
    }

    private static func touch(_ r: inout Reader) -> Record? {
        guard let n = r.u8() else { return nil }
        var v: [Contact] = []
        for _ in 0..<n {
            guard let id = r.u8(), let t = r.u8(), let tool = Tool(rawValue: t & 0x3f),
                  let x = r.u16(), let y = r.u16(), let p = r.u16() else { return nil }
            v.append(Contact(id: id, tool: tool, button: t & 0x40 != 0, hover: t & 0x80 != 0 && tool != .finger,
                             x: x, y: y, pressure: p))
        }
        return .touch(v)
    }

    private static func pointer(_ r: inout Reader) -> Record? {
        guard let buttons = r.u8(), let flags = r.u8(), let x = r.u16(), let y = r.u16(),
              let rx = r.i32(), let ry = r.i32(), let wy = r.i32(), let wx = r.i32() else { return nil }
        return .pointer(Pointer(buttons: buttons, abs: flags & 1 != 0 ? (x, y) : nil, smooth: flags & 2 != 0,
                                rel: (rx, ry), wheel: (wy, wx)))
    }

    private static func keys(_ r: inout Reader) -> Record? {
        guard let first = r.u16(), let n = r.u8() else { return nil }
        var events: [(code: UInt16, down: Bool)] = []
        for _ in 0..<n {
            guard let code = r.u16(), let down = r.u8() else { return nil }
            events.append((code, down != 0))
        }
        guard let h = r.u8() else { return nil }
        var held: [UInt16] = []
        for _ in 0..<h {
            guard let code = r.u16() else { return nil }
            held.append(code)
        }
        return .keys(Keys(first: first, events: events, held: held))
    }

    private static func gamepad(_ r: inout Reader) -> Record? {
        guard let index = r.u8(), let flags = r.u8(), let buttons = r.u32(),
              let lx = r.i16(), let ly = r.i16(), let rx = r.i16(), let ry = r.i16(),
              let lt = r.u16(), let rt = r.u16() else { return nil }
        return .gamepad(Pad(index: index, connected: flags & 1 != 0, buttons: buttons, left: (lx, ly),
                            right: (rx, ry), triggers: (lt, rt)))
    }

    private static func pen(_ r: inout Reader) -> Record? {
        guard let n = r.u8() else { return nil }
        var v: [Pen] = []
        for _ in 0..<n {
            guard let id = r.u8(), let valid = r.u8(), let tx = r.i16(), let ty = r.i16(), let rot = r.u16(),
                  let dist = r.u16(), let buttons = r.u8() else { return nil }
            v.append(Pen(id: id, valid: valid, tiltX: tx, tiltY: ty, rotation: rot, distance: dist, penButtons: buttons))
        }
        return .pen(v)
    }

    /// Big-endian reads off the front of a slice.
    struct Reader {
        private var rest: ArraySlice<UInt8>
        init(_ s: ArraySlice<UInt8>) { rest = s }
        var isEmpty: Bool { rest.isEmpty }

        mutating func take(_ n: Int) -> ArraySlice<UInt8>? {
            guard rest.count >= n else { return nil }
            defer { rest = rest.dropFirst(n) }
            return rest.prefix(n)
        }

        mutating func u8() -> UInt8? { take(1)?.first }
        mutating func u16() -> UInt16? { take(2).map { $0.reduce(0) { $0 << 8 | UInt16($1) } } }
        mutating func u32() -> UInt32? { take(4).map { $0.reduce(0) { $0 << 8 | UInt32($1) } } }
        mutating func u64() -> UInt64? { take(8).map { $0.reduce(0) { $0 << 8 | UInt64($1) } } }
        mutating func i16() -> Int16? { u16().map { Int16(bitPattern: $0) } }
        mutating func i32() -> Int32? { u32().map { Int32(bitPattern: $0) } }
    }
}

/// The pen's angles as the wire carries them (input-v1 B): tilt from the screen's normal towards +x / +y in hundredths
/// of a degree (Linux ABS_TILT_X/Y, W3C tiltX/tiltY), rotation in hundredths of a degree.
public enum PenAngles {
    /// From an Apple Pencil's altitude (radians from the screen's plane, π/2 upright) and azimuth (radians from +x
    /// towards +y in the picture's axes, the direction the barrel leans to): tiltX = atan2(cos az·cos alt, sin alt),
    /// tiltY = atan2(sin az·cos alt, sin alt).
    public static func tilt(altitude: Double, azimuth: Double) -> (x: Int16, y: Int16) {
        let s = sin(altitude), c = cos(altitude)
        return (hundredths(atan2(cos(azimuth) * c, s)), hundredths(atan2(sin(azimuth) * c, s)))
    }

    /// From a tablet's tilt as AppKit gives it (−1…1 each way, ±1 = 90°), y already pointing down.
    public static func tilt(unitX: Double, unitY: Double) -> (x: Int16, y: Int16) {
        (hundredths(unitX * .pi / 2), hundredths(unitY * .pi / 2))
    }

    /// The wire's tilt as −1…1 each way (±90°), for a tablet event.
    public static func unit(_ hundredthsOfADegree: Int16) -> Double {
        max(-1, min(1, Double(hundredthsOfADegree) / 9000))
    }

    /// Radians (any turn) as hundredths of a degree, 0…35999.
    public static func rotation(_ radians: Double) -> UInt16 {
        var d = (radians * 18000 / .pi).rounded()
        d = d.truncatingRemainder(dividingBy: 36000)
        if d < 0 { d += 36000 }
        return UInt16(min(35999, d))
    }

    private static func hundredths(_ radians: Double) -> Int16 {
        Int16(max(-9000, min(9000, (radians * 18000 / .pi).rounded())))
    }
}

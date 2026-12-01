// The Mac's and the iPad's receiver driving the sender (PROTOCOL.md 4i, input-v1): the datagrams it makes, read back by
// the same parser this Mac's sender and luchd use (their tests' byte layouts), the letterbox, the keys, the grant and
// what follows it, and the whole way through a receiver on loopback.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
import Darwin
import Foundation
import LuchNet
@testable import LuchProto
@testable import LuchReceive
import XCTest

final class InputStateTests: XCTestCase {
    private func parse(_ b: [UInt8], seal: MediaSeal? = nil) throws -> InputWire.Packet {
        try InputWire.parse(b, seal: seal)
    }

    func testEveryRecordGoesOutAsTheSenderReadsIt() throws {
        var s = InputState(token: 0x0123_4567_89ab_cdef)
        let stylus = InputWire.Contact(id: 1, tool: .stylus, hover: true, x: 100, y: 200, pressure: 0)
        let pen = InputWire.Pen(id: 1, valid: InputWire.Pen.tilt | InputWire.Pen.distance, tiltX: -300, tiltY: 4500,
                                distance: 9000)
        s.setContacts([InputWire.Contact(id: 0, tool: .finger, x: 1, y: 2, pressure: 3), stylus],
                      pens: [pen, InputWire.Pen(id: 9)], us: 7)
        s.setButtons(InputState.left | InputState.right, us: 8)
        s.moveTo(32768, 65535, us: 9)
        s.wheel(dy: 120, dx: -60, smooth: true, us: 10)
        s.key(30, down: true, now: 0, us: 11)
        s.pad(2, InputWire.Pad(index: 0, connected: true, buttons: 1, left: (-32768, 32767)), now: 0, us: 12)
        let p = try parse(s.encode(now: 0.1))
        XCTAssertEqual(p.seq, 0)
        XCTAssertEqual(p.timeUS, 12)
        XCTAssertEqual(p.token, 0x0123_4567_89ab_cdef)
        XCTAssertEqual(p.records, [
            .touch([InputWire.Contact(id: 0, tool: .finger, x: 1, y: 2, pressure: 3), stylus]),
            .pen([pen]),  // the one of a contact not down is left out
            .pointer(InputWire.Pointer(buttons: 3, abs: (32768, 65535), smooth: true, rel: (0, 0), wheel: (120, -60))),
            .keys(InputWire.Keys(first: 0, events: [(30, true)], held: [30])),
            .gamepad(InputWire.Pad(index: 2, connected: true, buttons: 1, left: (-32768, 32767))),
        ])
        XCTAssertEqual(try parse(s.encode(now: 0.2)).seq, 1)
    }

    /// Key events go again in every datagram for 300 ms; `held` heals the rest; a repeat of a held key is not one.
    func testKeyEventsRepeatFor300msAndHeldStays() throws {
        var s = InputState(token: 1)
        s.key(42, down: true, now: 0, us: 0)
        s.key(42, down: true, now: 0.01, us: 0)
        s.key(30, down: true, now: 0.1, us: 0)
        s.key(30, down: false, now: 0.2, us: 0)
        guard case let .keys(k)? = try parse(s.encode(now: 0.25)).records.first else { return XCTFail() }
        XCTAssertEqual(k, InputWire.Keys(first: 0, events: [(42, true), (30, true), (30, false)], held: [42]))
        XCTAssertTrue(s.active(now: 0.25))
        guard case let .keys(later)? = try parse(s.encode(now: 0.45)).records.first else { return XCTFail() }
        XCTAssertEqual(later, InputWire.Keys(first: 2, events: [(30, false)], held: [42]), "older than 300 ms: gone")
        guard case let .keys(last)? = try parse(s.encode(now: 1)).records.first else { return XCTFail() }
        XCTAssertEqual(last, InputWire.Keys(first: 3, events: [], held: [42]), "only held; the next event is number 3")
        s.releaseAll(now: 1, us: 0)
        XCTAssertTrue(s.held.isEmpty)
        XCTAssertFalse(s.active(now: 2))
    }

    /// Smooth wheel and relative motion keep their fractions until they make a whole unit.
    func testRunningTotalsKeepTheirFractions() throws {
        var s = InputState(token: 1)
        s.wheel(dy: 0.6, dx: 0, smooth: true, us: 0)
        s.wheel(dy: 0.6, dx: 0, smooth: true, us: 0)
        s.moveBy(0.03, -0.03, us: 0)
        s.moveBy(0.03, -0.03, us: 0)
        guard case let .pointer(p)? = try parse(s.encode(now: 0)).records.first else { return XCTFail() }
        XCTAssertEqual(p.wheel.y, 1)
        XCTAssertTrue(p.rel == (0, 0), "0.96 of a sixteenth: nothing yet")
        s.moveBy(0.01, 0, us: 0)
        guard case let .pointer(q)? = try parse(s.encode(now: 0)).records.first else { return XCTFail() }
        XCTAssertEqual(q.rel.x, 1)
    }

    /// An unplugged gamepad is said so for 300 ms, then forgotten; nothing goes that the grant does not accept.
    func testAnUnpluggedGamepadAndWhatTheGrantAccepts() throws {
        var s = InputState(token: 1, accept: ["pointer", "keyboard"])
        s.pad(0, InputWire.Pad(index: 0, connected: true), now: 0, us: 0)
        s.key(30, down: true, now: 0, us: 0)
        XCTAssertEqual(try parse(s.encode(now: 0)).records.count, 1, "keys only: no gamepad accepted")
        s.accept.insert("gamepad")
        s.pad(0, InputWire.Pad(index: 0, connected: false), now: 1, us: 0)
        XCTAssertTrue(try parse(s.encode(now: 1.1)).records.contains(.gamepad(InputWire.Pad(index: 0, connected: false))))
        XCTAssertFalse(try parse(s.encode(now: 1.4)).records.contains { if case .gamepad = $0 { true } else { false } })
    }

    /// input-v1 A: with the session's key the datagram is version 1 and opens only with that key.
    func testSealedWhenTheGrantSaysSo() throws {
        let seal = try XCTUnwrap(MediaSeal(key: [UInt8](repeating: 3, count: 16)))
        var s = InputState(token: 5, seal: seal)
        s.key(30, down: true, now: 0, us: 0)
        let b = s.encode(now: 0)
        XCTAssertEqual(b[1], 1)
        XCTAssertEqual(try parse(b, seal: seal).records, [.keys(InputWire.Keys(first: 0, events: [(30, true)], held: [30]))])
        XCTAssertThrowsError(try parse(b))
    }

    func testTheTokenFromTheGrant() {
        XCTAssertEqual(InputState.token("00000000000000ab"), 0xab)
        XCTAssertEqual(InputState.token("ffffffffffffffff"), .max)
        XCTAssertNil(InputState.token("abc"))
        XCTAssertNil(InputState.token(nil))
    }
}

final class PictureMapTests: XCTestCase {
    /// A 16:9 picture in a 4:3 window: bars above and below; points on them land on the edge.
    func testThroughTheLetterbox() {
        let m = PictureMap(view: CGSize(width: 800, height: 600), picture: CGSize(width: 1920, height: 1080))
        XCTAssertEqual(m.shown, CGRect(x: 0, y: 75, width: 800, height: 450))
        XCTAssertTrue(m.wire(CGPoint(x: 0, y: 75)) == (0, 0))
        XCTAssertTrue(m.wire(CGPoint(x: 800, y: 525)) == (65535, 65535))
        XCTAssertTrue(m.wire(CGPoint(x: 400, y: 300)) == (32768, 32768))
        XCTAssertTrue(m.wire(CGPoint(x: 100, y: 10)) == (8192, 0), "on the bar above: the top edge")
        XCTAssertFalse(m.onPicture(CGPoint(x: 100, y: 10)))
        XCTAssertTrue(m.onPicture(CGPoint(x: 100, y: 100)))
    }

    /// A portrait picture in a wide window: bars left and right.
    func testPillarbox() {
        let m = PictureMap(view: CGSize(width: 1000, height: 500), picture: CGSize(width: 1080, height: 1920))
        let r = m.shown
        XCTAssertEqual(r.height, 500, accuracy: 1e-9)
        XCTAssertEqual(r.width, 281.25, accuracy: 1e-9)
        XCTAssertEqual(r.minX, (1000 - 281.25) / 2, accuracy: 1e-9)
        XCTAssertTrue(m.wire(CGPoint(x: 0, y: 250)) == (0, 32768))
        XCTAssertTrue(m.wire(CGPoint(x: 1000, y: 0)) == (65535, 0))
        XCTAssertTrue(PictureMap(view: .zero, picture: .zero).wire(.zero) == (0, 0))
    }
}

final class EvdevKeysTests: XCTestCase {
    /// By position: A, the arrows, the modifiers (⌘ is Meta), and each table the inverse of the Mac sender's.
    func testMacAndHIDKeysAreEvdevNumbers() {
        XCTAssertEqual(EvdevKeys.fromMac(0x00), 30)   // A
        XCTAssertEqual(EvdevKeys.fromMac(0x7E), 103)  // ↑
        XCTAssertEqual(EvdevKeys.fromMac(0x37), 125)  // ⌘ left: Meta
        XCTAssertEqual(EvdevKeys.fromMac(0x3A), 56)   // ⌥ left: Alt
        XCTAssertEqual(EvdevKeys.fromMac(0x3E), 97)   // ⌃ right
        XCTAssertEqual(EvdevKeys.fromMac(0x0A), 86)   // the ISO key next to left Shift
        XCTAssertNil(EvdevKeys.fromMac(0xFF))
        XCTAssertEqual(EvdevKeys.fromHID(0x04), 30)   // a
        XCTAssertEqual(EvdevKeys.fromHID(0x1D), 44)   // z
        XCTAssertEqual(EvdevKeys.fromHID(0x27), 11)   // 0
        XCTAssertEqual(EvdevKeys.fromHID(0x52), 103)  // ↑
        XCTAssertEqual(EvdevKeys.fromHID(0xE3), 125)  // left GUI
        XCTAssertEqual(EvdevKeys.fromHID(0x45), 88)   // F12
    }
}

/// The grant and what follows it, with the control channel and the video flow as closures.
final class ReceiverInputTests: XCTestCase {
    private final class Sent: @unchecked Sendable {
        private let lock = NSLock()
        private var messages: [[String: Any]] = []
        private var datagrams: [[UInt8]] = []
        func message(_ m: [String: Any]) { lock.withLock { messages.append(m) } }
        func datagram(_ d: [UInt8]) { lock.withLock { datagrams.append(d) } }
        var all: [[String: Any]] { lock.withLock { messages } }
        var packets: [[UInt8]] { lock.withLock { datagrams } }
    }

    private func begin(wants: Bool = true, seal: MediaSeal? = nil) -> (ReceiverInput, Sent) {
        let i = ReceiverInput(clock: { 0 })
        let sent = Sent()
        i.begin(sender: "Laptop", wants: wants, seal: seal, control: sent.message, datagram: sent.datagram)
        return (i, sent)
    }

    func testTheFirstUseAsksThenTheGrantLetsInputGo() throws {
        let (i, sent) = begin()
        defer { i.end() }
        XCTAssertEqual(i.status, .idle)
        i.key(30, down: true)
        XCTAssertFalse(i.use(.keyboard), "the first key asks, and is dropped")
        XCTAssertEqual(sent.all.first?["t"] as? String, "input_request")
        XCTAssertEqual(sent.all.first?["devices"] as? [String], ["keyboard"])
        XCTAssertEqual(i.status, .asking)
        XCTAssertFalse(i.use(.keyboard))
        XCTAssertEqual(sent.all.count, 1, "asked once")
        XCTAssertFalse(i.use(.mouse))
        XCTAssertEqual(sent.all.last?["devices"] as? [String], ["mouse"], "a kind not asked for before asks too")
        XCTAssertTrue(sent.packets.isEmpty, "nothing before the grant")

        i.handle(["t": "input", "grant": "once", "token": "00000000000000ab", "accept": ["keyboard", "pointer"]])
        XCTAssertEqual(i.status, .controlling)
        XCTAssertTrue(i.use(.keyboard))
        i.key(30, down: true)
        let p = try InputWire.parse(XCTUnwrap(sent.packets.last))
        XCTAssertEqual(p.token, 0xab)
        XCTAssertEqual(p.records, [.keys(InputWire.Keys(first: 0, events: [(30, true)], held: [30]))])
    }

    func testPauseLetsGoAndResumeNeedsNoNewAsking() throws {
        let (i, sent) = begin()
        defer { i.end() }
        _ = i.use(.mouse)
        i.handle(["t": "input", "grant": "once", "token": "0000000000000001", "accept": ["pointer", "keyboard"]])
        i.buttons(InputState.left)
        i.key(29, down: true)
        i.pause()
        XCTAssertEqual(i.status, .paused)
        let p = try InputWire.parse(XCTUnwrap(sent.packets.last))
        XCTAssertTrue(p.records.contains(.pointer(InputWire.Pointer(buttons: 0, abs: nil))), "\(p.records)")
        guard case let .keys(k)? = p.records.last else { return XCTFail() }
        XCTAssertTrue(k.held.isEmpty)
        let count = sent.packets.count
        i.key(30, down: true)
        XCTAssertEqual(sent.packets.count, count, "paused: nothing goes")
        XCTAssertFalse(i.use(.keyboard))
        i.resume()
        XCTAssertTrue(i.use(.keyboard))
        XCTAssertEqual(sent.all.count, 1, "no new request")
    }

    /// An "always" from before comes unasked: it waits for the person to take control.
    func testAGrantNobodyAskedForWaits() {
        let (i, _) = begin()
        defer { i.end() }
        i.handle(["t": "input", "grant": "always", "token": "0000000000000002", "accept": ["pointer"]])
        XCTAssertEqual(i.status, .paused)
    }

    func testNoHoldsForTheSessionAndOffTakesControlBack() throws {
        let (i, sent) = begin()
        defer { i.end() }
        _ = i.use(.touch)
        i.handle(["t": "input", "grant": "no"])
        XCTAssertEqual(i.status, .refused)
        XCTAssertFalse(i.use(.keyboard))
        XCTAssertEqual(sent.all.count, 1, "no: nothing more asked")

        let (j, s2) = begin()
        defer { j.end() }
        _ = j.use(.touch)
        j.handle(["t": "input", "grant": "once", "token": "0000000000000003", "accept": ["touch"]])
        j.touches([InputWire.Contact(id: 0, tool: .finger, x: 5, y: 5)])
        j.handle(["t": "input", "grant": "off"])
        XCTAssertEqual(j.status, .takenBack)
        XCTAssertEqual(try InputWire.parse(XCTUnwrap(s2.packets.last)).records, [.touch([])], "everything let go")
        XCTAssertFalse(j.use(.touch))
        XCTAssertEqual(s2.all.last?["t"] as? String, "input_request", "taken back: the next use may ask again")
    }

    /// ⌘ as Ctrl: on for a sender that is not a Mac, off for a Mac; the person's choice kept per sender id; keys
    /// held under the old meaning let go when it changes.
    func testCommandGoesAsControlToAnythingButAMac() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "luch-test-\(UUID().uuidString)"))
        func session(_ app: String, id: String) -> (ReceiverInput, Sent) {
            let i = ReceiverInput(clock: { 0 }, defaults: defaults)
            let sent = Sent()
            i.begin(sender: "S", wants: true, seal: nil, senderID: id, app: app, control: sent.message,
                    datagram: sent.datagram)
            _ = i.use(.keyboard)
            i.handle(["t": "input", "grant": "once", "token": "0000000000000007", "accept": ["keyboard"]])
            return (i, sent)
        }
        let (linux, sent) = session("luchd/0.5.0", id: "laptop")
        defer { linux.end() }
        XCTAssertTrue(linux.commandAsControl)
        linux.key(125, down: true)  // ⌘
        linux.key(46, down: true)   // C
        guard case let .keys(k)? = try InputWire.parse(XCTUnwrap(sent.packets.last)).records.first else { return XCTFail() }
        XCTAssertEqual(k.held, [29, 46], "⌘C is Ctrl+C there")
        linux.commandAsControl = false
        guard case let .keys(after)? = try InputWire.parse(XCTUnwrap(sent.packets.last)).records.first else { return XCTFail() }
        XCTAssertTrue(after.held.isEmpty, "changed while held: let go")
        linux.key(29, down: true)
        guard case let .keys(plain)? = try InputWire.parse(XCTUnwrap(sent.packets.last)).records.first else { return XCTFail() }
        XCTAssertEqual(plain.held, [29])

        let (again, _) = session("luchd/0.5.0", id: "laptop")
        defer { again.end() }
        XCTAssertFalse(again.commandAsControl, "the choice is kept for this sender")
        let (other, _) = session("luchd/0.5.0", id: "desktop")
        defer { other.end() }
        XCTAssertTrue(other.commandAsControl, "another sender: the default")
        let (mac, _) = session("luch/0.1 (macos)", id: "mac")
        defer { mac.end() }
        XCTAssertFalse(mac.commandAsControl, "a Mac takes ⌘ as ⌘")

        XCTAssertEqual(ReceiverInput.swapped(126), 97)
        XCTAssertEqual(ReceiverInput.swapped(97), 126)
        XCTAssertEqual(ReceiverInput.swapped(30), 30)
        XCTAssertFalse(ReceiverInput.isMac(app: "luch-win/0.5.1"))
        XCTAssertFalse(ReceiverInput.isMac(app: nil))
    }

    func testASenderThatCannotBeDrivenIsNeverAsked() {
        let (i, sent) = begin(wants: false)
        defer { i.end() }
        XCTAssertEqual(i.status, .unavailable)
        XCTAssertFalse(i.use(.keyboard))
        XCTAssertTrue(sent.all.isEmpty)
    }

    func testSealedOnlyWhenTheGrantSaysSo() throws {
        let seal = try XCTUnwrap(MediaSeal(key: [UInt8](repeating: 4, count: 16)))
        let (i, sent) = begin(seal: seal)
        defer { i.end() }
        _ = i.use(.keyboard)
        i.handle(["t": "input", "grant": "once", "token": "0000000000000004", "accept": ["keyboard"], "sealed": true])
        i.key(30, down: true)
        let b = try XCTUnwrap(sent.packets.last)
        XCTAssertEqual(b[1], InputWire.versionSealed)
        XCTAssertNoThrow(try InputWire.parse(b, seal: seal))

        let (j, plain) = begin(seal: seal)
        defer { j.end() }
        _ = j.use(.keyboard)
        j.handle(["t": "input", "grant": "once", "token": "0000000000000005", "accept": ["keyboard"]])
        j.key(30, down: true)
        XCTAssertEqual(try XCTUnwrap(plain.packets.last)[1], InputWire.version, "an older sender: plain")
    }

    /// While a key is held the state goes again every 50 ms, then three more times after it is let go.
    func testTheStateIsRepeatedWhileHeldAndThreeTimesAfter() throws {
        let (i, sent) = begin()
        defer { i.end() }
        _ = i.use(.keyboard)
        i.handle(["t": "input", "grant": "once", "token": "0000000000000006", "accept": ["keyboard"]])
        i.key(30, down: true)
        let afterDown = sent.packets.count
        i.tick()
        i.tick()
        XCTAssertEqual(sent.packets.count, afterDown + 2)
        i.key(30, down: false)
        let afterUp = sent.packets.count
        // The clock stands still in this test, so the key event stays within its 300 ms: still active.
        i.tick()
        XCTAssertEqual(sent.packets.count, afterUp + 1)
    }
}

/// The whole way on loopback: a receiver that captures input, a sender (this test) that wants it.
final class ReceiverInputFlowTests: XCTestCase {
    private final class NullSink: VideoSink, @unchecked Sendable {
        func enqueue(_ sample: CMSampleBuffer) {}
        func flush() {}
    }

    func testTheWelcomeTheRequestAndDatagramsOnTheVideoFlow() throws {
        let rx = LuchReceive.Receiver(name: "Test Mac", sink: NullSink(), port: 0, announce: false,
                                      id: UUID().uuidString, inputDevices: ["keyboard", "mouse", "gamepad"])
        try rx.start()
        defer { rx.stop() }
        let ctl = try XCTUnwrap(ControlChannel.open(ip: "127.0.0.1", port: rx.port, interfaceIndex: 0))
        defer { ctl.closeChannel("test") }
        ctl.send(["t": "hello", "v": 0, "id": "s", "name": "Laptop", "app": "test", "want": ["mirror", "input"]])
        let w = try XCTUnwrap(offMain { ctl.waitForAny(["welcome"], timeout: 5) })
        XCTAssertEqual(w["input"] as? [String], ["keyboard", "mouse", "gamepad"])
        XCTAssertEqual(w["input_sealed"] as? Bool, true)
        ctl.send(["t": "start", "mode": "mirror", "video": ["codec": "video/avc", "width": 640, "height": 360]])
        let ready = try XCTUnwrap(offMain { ctl.waitForAny(["ready"], timeout: 5) })
        let port = try XCTUnwrap((ready["video_port"] as? NSNumber)?.uint16Value)

        // The sender's video socket: its first datagram tells the receiver where input goes back.
        let video = try XCTUnwrap(UdpSender.open(kind: .video, ip: "127.0.0.1", port: port, interfaceIndex: 0, dscp: 0))
        video.send(frame: [0, 0, 0, 1, 9], flags: [], ptsUS: 0, hostLat: 0)
        Thread.sleep(forTimeInterval: 0.2)

        XCTAssertFalse(rx.input.use(.keyboard))
        let request = try XCTUnwrap(offMain { ctl.waitForAny(["input_request"], timeout: 5) })
        XCTAssertEqual(request["devices"] as? [String], ["keyboard"])
        ctl.send(["t": "input", "grant": "once", "token": "1122334455667788", "accept": ["keyboard"]])
        let until = Date().addingTimeInterval(3)
        while rx.input.status != .controlling, Date() < until { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertEqual(rx.input.status, .controlling)
        rx.input.key(30, down: true)

        var buf = [UInt8](repeating: 0, count: 2048)
        let n = video.receive(into: &buf, timeoutMs: 2000)
        XCTAssertGreaterThan(n, InputWire.header)
        let p = try InputWire.parse(Array(buf[0..<max(0, n)]))
        XCTAssertEqual(p.token, 0x1122_3344_5566_7788)
        XCTAssertEqual(p.records, [.keys(InputWire.Keys(first: 0, events: [(30, true)], held: [30]))])

        ctl.send(["t": "stop"])
        let gone = Date().addingTimeInterval(3)
        while rx.input.status != .unavailable, Date() < gone { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertEqual(rx.input.status, .unavailable, "the session ended, and the control with it")
    }
}

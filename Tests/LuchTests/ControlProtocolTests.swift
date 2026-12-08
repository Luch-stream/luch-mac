// The control protocol model: every message type, round trips, and forward compatibility.
// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import LuchProto

final class ControlProtocolTests: XCTestCase {
    private func roundTrip(_ m: Message) throws -> Message {
        let data = try JSONEncoder().encode(m)
        return try JSONDecoder().decode(Message.self, from: data)
    }

    func testEveryProtocolTypeHasACase() {
        XCTAssertEqual(MessageType.allCases.count, 54)
        for t in MessageType.allCases {
            let json = Data("{\"t\":\"\(t.rawValue)\"}".utf8)
            let msg = try? JSONDecoder().decode(Message.self, from: json)
            XCTAssertNotNil(msg, "\(t.rawValue) does not decode")
            if case .unknown = msg {
                XCTFail("\(t.rawValue) fell through to .unknown")
            }
        }
    }

    /// `display` (PROTOCOL.md 4, "Turning") is a message of its own: the Engine turns its picture with it, which it
    /// could not while the message fell through to `.unknown`.
    func testDisplayIsTyped() throws {
        let m = try JSONDecoder().decode(Message.self, from: Data(#"{"t":"display","current":"1080x2400@120","rotation":90}"#.utf8))
        guard case let .display(d) = m else { return XCTFail("not a display: \(m.type)") }
        XCTAssertEqual(d.current, "1080x2400@120")
    }

    /// Sealed input's fields are typed: the grant's `sealed`, the welcome's `input_sealed` and `touch_points`.
    func testSealedInputFieldsAreTyped() throws {
        let grant = try JSONDecoder().decode(Message.self, from: Data(#"{"t":"input","grant":"once","sealed":true}"#.utf8))
        guard case let .input(i) = grant else { return XCTFail("not an input") }
        XCTAssertEqual(i.sealed, true)
        let welcome = try JSONDecoder().decode(
            Message.self, from: Data(#"{"t":"welcome","input":["keyboard"],"input_sealed":true,"touch_points":10}"#.utf8))
        guard case let .welcome(w) = welcome else { return XCTFail("not a welcome") }
        XCTAssertEqual(w.input_sealed, true)
        XCTAssertEqual(w.touch_points, 10)
    }

    func testHelloRoundTripsWithItsFields() throws {
        var payload = HelloPayload()
        payload.v = 0
        payload.id = "abc"
        payload.name = "Mac"
        payload.app = "luchd/0.1"
        payload.want = ["mirror"]
        let hello = Message.hello(payload)
        let back = try roundTrip(hello)
        guard case let .hello(p) = back else { return XCTFail("not a hello") }
        XCTAssertEqual(p.v, 0)
        XCTAssertEqual(p.id, "abc")
        XCTAssertEqual(p.name, "Mac")
        XCTAssertEqual(back.type, "hello")
    }

    func testUnknownTypeIsKeptWhole() throws {
        let json = Data("{\"t\":\"future_thing\",\"x\":7,\"y\":\"z\"}".utf8)
        let msg = try JSONDecoder().decode(Message.self, from: json)
        guard case let .unknown(u) = msg else { return XCTFail("not unknown") }
        XCTAssertEqual(u.fields["x"]?.int, 7)
        XCTAssertEqual(msg.type, "future_thing")
        let back = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(msg))
        guard case let .unknown(u2) = back else { return XCTFail("lost the unknown type") }
        XCTAssertEqual(u2.fields["y"], .string("z"))
    }

    func testUnknownFieldSurvivesARoundTrip() throws {
        let json = Data("{\"t\":\"stats\",\"fps\":60,\"new_field\":\"kept\"}".utf8)
        let msg = try JSONDecoder().decode(Message.self, from: json)
        guard case let .stats(p) = msg else { return XCTFail("not stats") }
        XCTAssertEqual(p.fps, 60)
        XCTAssertEqual(p.extra["new_field"], .string("kept"))
        let back = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(msg))
        guard case let .stats(p2) = back else { return XCTFail("lost stats") }
        XCTAssertEqual(p2.extra["new_field"], .string("kept"))
    }

    func testStatsCarriesTypedNumbers() throws {
        let json = Data("{\"t\":\"stats\",\"fps\":60,\"decode_ms\":4,\"dropped\":2}".utf8)
        let msg = try JSONDecoder().decode(Message.self, from: json)
        guard case let .stats(p) = msg else { return XCTFail("not stats") }
        XCTAssertEqual(p.fps, 60)
        XCTAssertEqual(p.decode_ms, 4)
        XCTAssertNotNil(p.dropped)
    }

    func testErrorCarriesItsCodeAndDetail() throws {
        let json = Data("{\"t\":\"error\",\"code\":\"busy\",\"detail\":\"a session is running\",\"for\":\"mirror\"}".utf8)
        let msg = try JSONDecoder().decode(Message.self, from: json)
        guard case let .error(p) = msg else { return XCTFail("not error") }
        XCTAssertEqual(p.code, "busy")
        XCTAssertEqual(p.detail, "a session is running")
        XCTAssertEqual(p.`for`, "mirror")
    }

    func testOneKeyCanMeanDifferentTypesInDifferentMessages() throws {
        let pointer = try JSONDecoder().decode(Message.self, from: Data("{\"t\":\"pointer\",\"x\":0.5,\"y\":0.25}".utf8))
        guard case let .pointer(p) = pointer else { return XCTFail("not pointer") }
        XCTAssertEqual(p.x, 0.5)
        XCTAssertEqual(p.y, 0.25)

        // `width` is only inside `video` (protocol/schema/start.json): at the top it is no field of `start`.
        let start = try JSONDecoder().decode(
            Message.self, from: Data("{\"t\":\"start\",\"width\":1920,\"video\":{\"width\":1280}}".utf8))
        guard case let .start(s) = start else { return XCTFail("not start") }
        XCTAssertEqual(s.video?.width, 1280)
        XCTAssertEqual(s.extra["width"], .int(1920))
    }

    func testStartCarriesTypedVideoAndAudio() throws {
        let json = Data("""
        {"t":"start","mode":"mirror","video":{"codec":"video/hevc","width":1920,"height":1080,"fps":60},
         "audio":{"codec":"audio/opus","rate":48000,"channels":2,"frame_ms":5}}
        """.utf8)
        let msg = try JSONDecoder().decode(Message.self, from: json)
        guard case let .start(p) = msg else { return XCTFail("not start") }
        XCTAssertEqual(p.video?.codec, "video/hevc")
        XCTAssertEqual(p.video?.width, 1920)
        XCTAssertEqual(p.video?.fps, 60)
        XCTAssertEqual(p.audio?.rate, 48000)
        XCTAssertEqual(p.audio?.channels, 2)
        XCTAssertEqual(p.audio?.frame_ms, 5)
    }

    func testPingCounterIsAnIntAndThePairingNonceIsAString() throws {
        let ping = try JSONDecoder().decode(Message.self, from: Data("{\"t\":\"ping\",\"n\":7}".utf8))
        guard case let .ping(p) = ping else { return XCTFail("not ping") }
        XCTAssertEqual(p.n, 7)

        let open = try JSONDecoder().decode(Message.self, from: Data("{\"t\":\"pair_open\",\"round\":1,\"n\":\"deadbeef\"}".utf8))
        guard case let .pairOpen(q) = open else { return XCTFail("not pair_open") }
        XCTAssertEqual(q.n, "deadbeef")
    }

    func testTypesCaughtByRunningLuchProto() throws {
        // input.accept is the list of what the sender can inject (PROTOCOL.md 4i), ink.id a number, and ready has a
        // codec.
        let input = try JSONDecoder().decode(Message.self, from: Data("{\"t\":\"input\",\"accept\":[\"touch\",\"keyboard\"],\"grant\":\"g\",\"token\":\"t\"}".utf8))
        guard case let .input(i) = input else { return XCTFail("not input") }
        XCTAssertEqual(i.accept, ["touch", "keyboard"])
        XCTAssertEqual(i.grant, "g")

        let ink = try JSONDecoder().decode(Message.self, from: Data("{\"t\":\"ink\",\"do\":\"stroke\",\"id\":3,\"width\":0.004}".utf8))
        guard case let .ink(k) = ink else { return XCTFail("not ink") }
        XCTAssertEqual(k.id, 3)
        XCTAssertEqual(k.width, 0.004)

        let ready = try JSONDecoder().decode(Message.self, from: Data("{\"t\":\"ready\",\"video_port\":47802,\"audio_port\":47803,\"codec\":\"video/hevc\"}".utf8))
        guard case let .ready(r) = ready else { return XCTFail("not ready") }
        XCTAssertEqual(r.codec, "video/hevc")
        XCTAssertEqual(r.video_port, 47802)

        let stats = try JSONDecoder().decode(Message.self, from: Data("{\"t\":\"stats\",\"thermal_headroom\":0.8,\"fps\":60}".utf8))
        guard case let .stats(st) = stats else { return XCTFail("not stats") }
        XCTAssertEqual(st.thermal_headroom, 0.8)
        XCTAssertEqual(st.fps, 60)
    }
}

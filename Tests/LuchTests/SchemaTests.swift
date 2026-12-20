// What the Mac and the iPad send is protocol/schema's, and what every receiver sent, older ones included, reads
// (protocol/README.md). The model in ControlProtocol.swift is generated from the same schemas (Tools/gen-protocol.py).
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchEngine
import LuchGallery
import LuchMedia
import LuchProto
import LuchReceive
import XCTest

final class SchemaTests: XCTestCase {
    private static let messages = ["welcome", "hello", "display", "start", "error", "screen_request", "screen_answer",
                                   "report_started", "show_state", "media_cmd", "sender_stats"]

    private func files(_ kind: String, _ message: String) throws -> [(String, JSONValue)] {
        let dir = SchemaValidator.protocolDir.appendingPathComponent(kind).appendingPathComponent(message)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return try names.filter { $0.hasSuffix(".json") }.sorted().map {
            ($0, try SchemaValidator.read(dir.appendingPathComponent($0)))
        }
    }

    private func json(_ object: [String: Any]) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: JSONSerialization.data(withJSONObject: object))
    }

    /// The validator here and protocol/check.py read the schemas the same way: every example in, every wrong one and
    /// every older version's message out.
    func testTheValidatorAgreesWithCheckPy() throws {
        let v = try SchemaValidator()
        var seen = 0
        // report_started has a schema but no place in this Mac's model yet: only the validator reads it.
        for m in Self.messages + ["report_started"] {
            for (name, example) in try files("examples", m) {
                XCTAssertEqual(v.errors(m, example), [], "examples/\(m)/\(name)")
                seen += 1
            }
            for kind in ["invalid", "legacy"] {
                for (name, wrong) in try files(kind, m) {
                    XCTAssertFalse(v.errors(m, wrong).isEmpty, "\(kind)/\(m)/\(name) should not validate")
                    seen += 1
                }
            }
        }
        XCTAssertGreaterThan(seen, 30, "the examples are at \(SchemaValidator.protocolDir.path)")
    }

    /// The welcome this Mac sends as a receiver, as it is on this Mac, with and without a session allowed and with a
    /// codec chosen.
    func testTheWelcomeThisMacSendsIsTheSchemas() throws {
        let v = try SchemaValidator()
        for (accepting, preference) in [(true, nil), (false, nil), (true, "video/hevc")] as [(Bool, String?)] {
            let w = try json(ReceiveCaps.welcome(name: "MacBook", id: "8F0E6A1C-2B3D-4E5F-8A9B-0C1D2E3F4A5B",
                                                 accepting: accepting, audioCodecs: ["audio/opus", "audio/pcm"],
                                                 videoPreference: preference))
            XCTAssertEqual(v.errors("welcome", w), [], "\(w)")
        }
    }

    /// Every field of every example has its place in the model: nothing is left over in `extra`, at any level.
    func testEveryExampleReadsIntoTheModelWithNothingLeftOver() throws {
        for m in Self.messages {
            for (name, example) in try files("examples", m) {
                let msg = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(example))
                let left: [String]
                switch msg {
                case let .welcome(w): left = Self.leftOver(w)
                case let .hello(h): left = h.extra.keys.sorted()
                case let .display(d): left = d.extra.keys.sorted()
                case let .screenRequest(r): left = r.extra.keys.sorted()
                case let .screenAnswer(a): left = a.extra.keys.sorted()
                case let .reportStarted(r): left = r.extra.keys.sorted()
                case let .error(e): left = e.extra.keys.sorted() + (e.format?.extra.keys.map { "format.\($0)" } ?? [])
                case let .showState(s): left = s.extra.keys.sorted() + (s.show.map(Self.leftOver) ?? [])
                case let .mediaCmd(c): left = c.extra.keys.sorted()
                case let .senderStats(s): left = s.extra.keys.sorted()
                case let .start(s):
                    left = s.extra.keys.sorted() + (s.video?.extra.keys.map { "video.\($0)" } ?? [])
                        + (s.audio?.extra.keys.map { "audio.\($0)" } ?? [])
                        + (s.group?.extra.keys.map { "group.\($0)" } ?? [])
                        + (s.video?.color?.extra.keys.map { "video.color.\($0)" } ?? [])
                        + (s.video?.color?.hdr_meta?.extra.keys.map { "video.color.hdr_meta.\($0)" } ?? [])
                        + (s.video?.color?.hdr_meta?.mastering?.extra.keys.map { "mastering.\($0)" } ?? [])
                default: left = ["not read as \(m)"]
                }
                XCTAssertEqual(left, [], "examples/\(m)/\(name)")
            }
        }
    }

    /// The `start` this Mac sends (StartMessage, as Engine and Group build it): mirroring with and without sound,
    /// sound only in Opus and in PCM, a group's member of each role. A field the schema does not have fails here.
    func testTheStartsThisMacSendsAreTheSchemas() throws {
        let v = try SchemaValidator()
        let video = StartVideoPayload(codec: "video/hevc", width: 3840, height: 2160, fps: 60, operating_rate: true)
        let opus = AudioMode.on.startBlock(limits: [], frameMs: 20)
        let synced = AudioMode.sync.startBlock(limits: [], frameMs: 5, codec: "audio/pcm")
        let group = StartGroup(id: "g1", timeline: 7, role: "both", mode: "watch", tolerance_ms: 20, offset_ms: -3.5)
        let starts = [
            StartMessage.make(video: video, audio: opus, watchDevice: true),
            StartMessage.make(video: video, audio: nil, watchDevice: false),
            StartMessage.make(video: nil, audio: opus, watchDevice: false),
            StartMessage.make(video: nil, audio: synced, watchDevice: true),
            StartMessage.make(video: video, audio: opus, group: group, watchDevice: false),
            StartMessage.make(video: nil, audio: opus, group: group, watchDevice: false),
        ]
        for s in starts {
            let wire = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(Message.start(s)))
            XCTAssertEqual(v.errors("start", wire), [], "\(wire)")
        }
        var colored = StartMessage.make(video: video, audio: opus, watchDevice: false)
        colored.video?.extra["colour"] = .string("bt2020")
        let wire = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(Message.start(colored)))
        XCTAssertFalse(v.errors("start", wire).isEmpty, "a field start.json does not have is refused")
    }

    /// The `sender_stats` this Mac sends (Engine's, with what its capture shows: PROTOCOL.md 4, "When sound comes and
    /// no picture") is the schema's; a capture the schema does not name is not.
    func testTheSenderStatsThisMacSendsAreTheSchemas() throws {
        let v = try SchemaValidator()
        for capture in [CaptureShows.screen, .appHidden, .screenOff] {
            let stats = SenderStatsPayload(capture: capture.rawValue, encoder: "hevc_videotoolbox", fps: 0, host_ms: 0,
                                           mbps: 0, res: "1920x1080", rtt_ms: 1.5)
            let wire = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(Message.senderStats(stats)))
            XCTAssertEqual(v.errors("sender_stats", wire), [], "\(wire)")
        }
        let odd = SenderStatsPayload(capture: "window", fps: 60)
        let wire = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(Message.senderStats(odd)))
        XCTAssertFalse(v.errors("sender_stats", wire).isEmpty)
    }

    /// The `display` a sender sends for its own screen (the iOS broadcast extension's current/rotation) is the
    /// existing display schema's, with no new fields.
    func testTheSourceDisplayThisSenderSendsIsTheSchema() throws {
        let v = try SchemaValidator()
        for rotation in [0, 90, 180, 270] {
            let display = DisplayPayload(current: "1918x884@30", rotation: rotation)
            let wire = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(Message.display(display)))
            XCTAssertEqual(v.errors("display", wire), [], "\(wire)")
        }
    }

    /// `hw.video` reads decoder by decoder, as luch-proto's msg does: one entry of the wrong type is left out and the
    /// others still count; a list such as `modes` keeps its good entries.
    func testAWrongDecoderEntryLeavesTheOthers() throws {
        let raw = #"{"t":"welcome","v":1,"id":"x","name":"TV","hw":{"video":{"video/avc":true,"#
            + #""video/hevc":{"max":"3840x2160","2160p60":true}},"display":{"current":"1920x1080@60","#
            + #""modes":["3840x2160@60",5,"1920x1080@60"]}}}"#
        guard case let .welcome(w) = try JSONDecoder().decode(Message.self, from: Data(raw.utf8)) else {
            return XCTFail("not a welcome")
        }
        XCTAssertNil(w.hw?.video?["video/avc"])
        XCTAssertEqual(w.hw?.video?["video/hevc"]?.p2160_60, true)
        XCTAssertEqual(w.hw?.display?.modes, ["3840x2160@60", "1920x1080@60"])
        XCTAssertEqual(ReceiverCaps(welcome: .welcome(w))?.cap(.hevc)?.uhd60, true)
    }

    /// hw.play and an error's format read as luch-proto's msg reads them, as the schema has them, so that what was
    /// read writes back valid: a rate between the steps, a size not in the list or a value of the wrong type is left
    /// out; a codec without a required field, under a name that is no video MIME type, or not an object is left out;
    /// an enum's other values, `v` other than 1, sizes below 1 and repeats too.
    func testPlayAndFormatReadLeniently() throws {
        let raw = #"{"t":"welcome","v":1,"id":"x","name":"TV","hw":{"play":{"v":2,"video":{"video/avc":{"#
            + #""decoder":"c2.mtk.avc.decoder","hw":true,"max":"1920x1080","max_fps":45,"#
            + #""fps":{"1080":45,"720":60,"4320":30,"480":"60"},"lowered":{"1080":60,"720":7},"#
            + #""by":"guessed","profiles":["main","main",3],"hdr":["dolby_vision","hdr10","hdr10"],"#
            + #""fallback":{"decoder":3,"hw":false,"max":"","max_fps":0,"fps":{}}},"#
            + #""video/hevc":"c2.mtk.hevc.decoder","#
            + #""video/av01":{"decoder":"d","hw":true,"max":"4k","max_fps":60,"fps":{}},"#
            + #""video/x-vnd.on2.vp9":{"decoder":"d","hw":true,"max_fps":60,"fps":{}},"#
            + #""video/x-vnd.on2.vp8":{"decoder":"d","hw":true,"max":"","max_fps":0,"fps":[]},"#
            + #""VIDEO/AVC":{"decoder":"d","hw":true,"max":"","max_fps":0,"fps":{}},"#
            + #""audio/opus":{"decoder":"d","hw":true,"max":"","max_fps":0,"fps":{}}}}}}"#
        guard case let .welcome(w) = try JSONDecoder().decode(Message.self, from: Data(raw.utf8)) else {
            return XCTFail("not a welcome")
        }
        let play = try XCTUnwrap(w.hw?.play)
        XCTAssertNil(play.v, "v is 1 or nothing")
        XCTAssertEqual(play.video?.keys.sorted(), ["video/avc"], "only a whole entry under a video MIME type reads")
        let avc = try XCTUnwrap(play.video?["video/avc"])
        XCTAssertEqual(avc.decoder, "c2.mtk.avc.decoder")
        XCTAssertEqual(avc.max_fps, 45, "max_fps is any whole number, as the schema has it")
        XCTAssertEqual(avc.fps, ["720": 60])
        XCTAssertEqual(avc.lowered, ["1080": 60])
        XCTAssertNil(avc.by)
        XCTAssertEqual(avc.profiles, ["main"])
        XCTAssertEqual(avc.hdr, ["hdr10"])
        XCTAssertNil(avc.fallback, "a fallback without its decoder's name is not read")
        // A whole number may be written as a float, as JSON Schema's integer allows.
        let floats = #"{"t":"welcome","v":1,"id":"x","name":"TV","hw":{"play":{"v":1.0,"video":{"video/avc":{"#
            + #""decoder":"d","hw":true,"max":"1920x1080","max_fps":60.0,"fps":{"1080":60.0}}}}}}"#
        guard case let .welcome(w2) = try JSONDecoder().decode(Message.self, from: Data(floats.utf8)) else {
            return XCTFail("not a welcome")
        }
        XCTAssertEqual(w2.hw?.play?.v, 1)
        XCTAssertEqual(w2.hw?.play?.video?["video/avc"]?.max_fps, 60)
        XCTAssertEqual(w2.hw?.play?.video?["video/avc"]?.fps, ["1080": 60])
        let v = try SchemaValidator()
        let welcome = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(Message.welcome(w)))
        XCTAssertEqual(v.errors("welcome", welcome), [], "\(welcome)")

        func error(_ raw: String) throws -> ErrorPayload {
            guard case let .error(e) = try JSONDecoder().decode(Message.self, from: Data(raw.utf8)) else {
                XCTFail("not an error: \(raw)"); throw CocoaError(.coderReadCorrupt)
            }
            let back = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(Message.error(e)))
            XCTAssertEqual(v.errors("error", back), [], "\(back)")
            return e
        }
        let e = try error(#"{"t":"error","code":"media_failed","why":"cannot_decode","#
            + #""format":{"codec":"video/x-vnd.on2.vp9","w":"3840","h":2160,"fps":30}}"#)
        XCTAssertEqual(e.why, "cannot_decode")
        XCTAssertEqual(e.format?.codec, "video/x-vnd.on2.vp9")
        XCTAssertNil(e.format?.w)
        XCTAssertEqual(e.format?.h, 2160)
        XCTAssertEqual(e.format?.fps, 30)
        for bad in [#""vp9""#, "{}", #"{"w":3840}"#, #"{"codec":7}"#, #"{"codec":"VP9"}"#] {
            XCTAssertNil(try error(#"{"t":"error","code":"media_failed","format":"# + bad + "}").format, bad)
        }
        let odd = try error(#"{"t":"error","code":"media_failed","why":"Cannot Decode","#
            + #""format":{"codec":"video/avc","w":0,"h":0,"fps":-5}}"#)
        XCTAssertNil(odd.why)
        XCTAssertEqual(odd.format, ErrorFormat(codec: "video/avc"))
    }

    /// The examples' hw.play and format read and write back unchanged: no check of the strict reading drops a valid
    /// value (their `extra` is always empty, so the "nothing left over" test cannot see one).
    func testThePlayAndFormatExamplesRoundTrip() throws {
        for (m, name, path) in [("welcome", "android-tv-4k.json", ["hw", "play"]), ("error", "cannot-decode.json", ["format"])] {
            let example = try XCTUnwrap(try files("examples", m).first { $0.0 == name }?.1)
            let msg = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(example))
            let back = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(msg))
            let pick = { (v: JSONValue) in path.reduce(Optional(v)) { $0?.object?[$1] } }
            XCTAssertNotNil(pick(example), name)
            XCTAssertEqual(pick(back), pick(example), name)
        }
        // A whole number beyond u32 reads as absent, as luch-proto reads it: the codec without its max_fps is left out.
        let raw = #"{"t":"welcome","v":1,"id":"x","name":"TV","hw":{"play":{"video":{"video/avc":{"decoder":"d","#
            + #""hw":true,"max":"","max_fps":5000000000,"fps":{}}}}}}"#
        guard case let .welcome(w) = try JSONDecoder().decode(Message.self, from: Data(raw.utf8)) else {
            return XCTFail("not a welcome")
        }
        XCTAssertEqual(w.hw?.play?.video, [:])
    }

    /// The wrong hw.play, error format and chromaticities of protocol/invalid read as something valid.
    func testWrongPlayFormatAndXyReadAsSomethingValid() throws {
        let v = try SchemaValidator()
        for (m, name) in [("welcome", "play-rate-not-a-step.json"), ("error", "format-with-detail.json"),
                          ("start", "xy-one-number.json"), ("start", "xy-three-numbers.json")] {
            let wrong = try XCTUnwrap(try files("invalid", m).first { $0.0 == name }?.1, "invalid/\(m)/\(name)")
            let msg = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(wrong))
            let back = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(msg))
            XCTAssertEqual(v.errors(m, back), [], "invalid/\(m)/\(name) read back: \(back)")
        }
    }

    /// A chromaticity is exactly two numbers (start.json's xy): one of another length reads as absent, whole, as
    /// luch-proto reads it, so what was read never writes back a third number.
    func testAChromaticityOfAnotherLengthReadsAsAbsent() throws {
        for bad in ["[0.708]", "[0.708, 0.292, 0.1]", "[0.708, \"x\"]"] {
            let raw = #"{"t":"start","mode":"mirror","video":{"codec":"video/hevc","width":1920,"height":1080,"#
                + #""fps":60,"color":{"primaries":"bt2020","transfer":"pq","matrix":"bt2020nc","range":"limited","#
                + #""bits":10,"hdr_meta":{"mastering":{"r":"# + bad + #","g":[0.17,0.797]}}}}}"#
            guard case let .start(s) = try JSONDecoder().decode(Message.self, from: Data(raw.utf8)) else {
                return XCTFail("not a start")
            }
            let m = try XCTUnwrap(s.video?.color?.hdr_meta?.mastering)
            XCTAssertNil(m.r, bad)
            XCTAssertEqual(m.g, [0.17, 0.797], bad)
        }
    }

    private static func leftOver(_ w: WelcomePayload) -> [String] {
        var keys = w.extra.keys.map { "welcome.\($0)" }
        keys += w.hw?.extra.keys.map { "hw.\($0)" } ?? []
        keys += w.hw?.display?.extra.keys.map { "hw.display.\($0)" } ?? []
        keys += w.hw?.device?.extra.keys.map { "hw.device.\($0)" } ?? []
        for (mime, d) in w.hw?.video ?? [:] { keys += d.extra.keys.map { "hw.video.\(mime).\($0)" } }
        keys += w.bench?.extra.keys.map { "bench.\($0)" } ?? []
        for (mime, r) in w.bench?.results ?? [:] { keys += r.extra.keys.map { "bench.\(mime).\($0)" } }
        keys += w.hw?.play?.extra.keys.map { "hw.play.\($0)" } ?? []
        for (mime, c) in w.hw?.play?.video ?? [:] {
            keys += c.extra.keys.map { "hw.play.video.\(mime).\($0)" }
            keys += c.fallback?.extra.keys.map { "hw.play.video.\(mime).fallback.\($0)" } ?? []
        }
        keys += w.limits?.extra.keys.map { "limits.\($0)" } ?? []
        keys += w.sync?.extra.keys.map { "sync.\($0)" } ?? []
        keys += w.volume?.extra.keys.map { "volume.\($0)" } ?? []
        keys += w.show.map(leftOver) ?? []
        return keys.sorted()
    }

    private static func leftOver(_ s: Show) -> [String] {
        s.extra.keys.map { "show.\($0)" } + (s.from?.extra.keys.map { "show.from.\($0)" } ?? [])
    }

    /// What Mac and Windows receivers before 0.7 sent (`hdr: false`) and Android before 0.7 (`volume: null`) reads as
    /// protocol/legacy/welcome/README.md says.
    func testOlderReceiversWelcomesReadAsLegacySays() throws {
        let all = try files("legacy", "welcome")
        XCTAssertGreaterThanOrEqual(all.count, 3)
        for (name, old) in all {
            guard case let .welcome(w) = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(old)) else {
                return XCTFail(name)
            }
            let raw = old.object?["hw"]?.object?["display"]?.object?["hdr"]
            if raw == .bool(false) {
                XCTAssertEqual(w.hw?.display?.hdr, [], "\(name): false is none")
                XCTAssertFalse(ReceiverAbilities(w).hdrScreen, "\(name): no HDR")
            }
            if old.object?["volume"] == .null { XCTAssertNil(w.volume, "\(name): null is left out") }
            XCTAssertEqual(w.hw?.display?.current, old.object?["hw"]?.object?["display"]?.object?["current"]?.string)
            XCTAssertNotNil(ReceiverCaps(welcome: .welcome(w)), name)
        }
        let tv = try XCTUnwrap(try files("examples", "welcome").first { $0.0 == "android-tv-4k.json" })
        guard case let .welcome(w) = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(tv.1)) else {
            return XCTFail("android-tv-4k")
        }
        XCTAssertTrue(ReceiverAbilities(w).hdrScreen, "a TV that lists HDR formats shows HDR")
        XCTAssertEqual(ReceiverCaps(welcome: .welcome(w))?.cap(.hevc)?.uhd60, true)
        XCTAssertEqual(ReceiverCaps(welcome: .welcome(w))?.cap(.hevc)?.benchMs, 5.2)
        XCTAssertEqual(ReceiverCaps(welcome: .welcome(w))?.outputWidth, 3840)
    }
}

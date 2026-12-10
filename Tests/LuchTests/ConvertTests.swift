// Convert.plan, the port of luch-proto's convert.rs (PROTOCOL.md 4b, "What the TV cannot play"): the same cases as
// its own tests; luch-parity spec/convert.json holds the rest for every sender.
// SPDX-License-Identifier: GPL-3.0-or-later
import LuchCast
import LuchProto
import XCTest

final class ConvertTests: XCTestCase {
    let avc = "video/avc", hevc = "video/hevc", vp9 = "video/x-vnd.on2.vp9"
    let enc = Convert.Encoders(hw: ["video/hevc", "video/avc"], tenBit: ["video/hevc"])

    func tv4k(hdr: [String] = ["hdr10"]) -> [String: JSONValue] {
        let rates: [String: Any] = ["2160": 60, "1440": 60, "1080": 60, "720": 60, "480": 60]
        return JSONValue.values([
            "media_types": ["video/mp4", "video/x-matroska", "video/webm", Convert.hls],
            "decoders": [avc, hevc],
            "hw": ["audio": ["audio/opus", "audio/pcm", Convert.aac, Convert.ac3],
                   "display": ["current": "1920x1080@60", "output": "3840x2160@60", "hdr": hdr],
                   "play": ["v": 1, "video": [
                       avc: ["decoder": "a", "hw": true, "max": "4096x2160", "max_fps": 30,
                             "fps": ["2160": 30, "1440": 60, "1080": 60, "720": 60, "480": 60],
                             "profiles": ["baseline", "main", "high"]],
                       hevc: ["decoder": "h", "hw": true, "max": "3840x2160", "max_fps": 60, "10bit": true,
                              "fps": rates, "profiles": ["main", "main10"]]],
                            "audio": [Convert.aac: ["by": "decoder"], Convert.ac3: ["by": "passthrough"]]]],
        ])
    }

    func probe(_ container: String, _ codec: String, _ w: Int, _ h: Int, _ sound: String, fps: Double = 23.976)
        -> Convert.Probe {
        Convert.Probe(container: container, dur: 60, v: .init(codec: codec, w: w, h: h, fps: fps),
                      a: [.init(codec: sound, ch: 6)])
    }

    func sub(_ codec: String, _ lang: String, _ isDefault: Bool, _ forced: Bool) -> Convert.SubTrack {
        Convert.SubTrack(codec: codec, lang: lang, title: "", isDefault: isDefault, forced: forced)
    }

    /// A converted film offers its text subtitle tracks (renditions), one sent as it is none (luchd's
    /// text_subtitles_are_offered_beside_a_conversion).
    func testTextSubtitlesAreOfferedBesideAConversion() {
        var p = probe("video/x-msvideo", avc, 1280, 720, Convert.ac3)
        p.s = [sub("application/x-subrip", "eng", false, false), sub("application/pgs", "eng", false, false),
               sub("text/x-ssa", "rus", true, false), sub("application/x-ffmpeg-eia_608", "", false, false)]
        let plan = Convert.plan(welcome: tv4k(), probe: p, encoders: enc)
        XCTAssertEqual(plan.way, .remux, "\(plan.why)")
        XCTAssertEqual(plan.subs, [0, 2], "the text tracks only")
        XCTAssertNil(plan.burn, "a picture track not shown first stays out")
        XCTAssertEqual(Convert.shownSub(p), 2)
        p.container = "video/x-matroska"
        let direct = Convert.plan(welcome: tv4k(), probe: p, encoders: enc)
        XCTAssertEqual(direct.way, .direct)
        XCTAssertEqual(direct.subs, [])
        XCTAssertNil(direct.burn)
    }

    /// The picture track shown first is burnt in when the file marks it forced (default alone is not enough), which
    /// re-encodes the picture and says so (luchd's a_picture_track_shown_first_is_burnt_in).
    func testAPictureTrackShownFirstIsBurntIn() {
        var p = probe("video/x-msvideo", avc, 1920, 1080, Convert.ac3)
        p.s = [sub("application/x-subrip", "eng", true, false), sub("application/pgs", "eng", false, true)]
        let plan = Convert.plan(welcome: tv4k(), probe: p, encoders: enc)
        XCTAssertEqual(plan.way, .video)
        XCTAssertEqual(plan.burn, 1, "forced before default")
        XCTAssertTrue(plan.why.contains("subtitles application/pgs burnt in (the picture re-encoded)"), "\(plan.why)")
        XCTAssertEqual(plan.subs, [0], "the text track still offered")
        // Forced alone: a DVD's track burnt in too.
        p.s = [sub("application/vobsub", "", false, true)]
        XCTAssertEqual(Convert.plan(welcome: tv4k(), probe: p, encoders: enc).burn, 0)
        // Default, not forced: shown first, yet only a forced track is burnt in; left out, the picture copied.
        p.s = [sub("application/pgs", "eng", true, false), sub("application/x-subrip", "eng", false, false)]
        XCTAssertEqual(Convert.shownSub(p), 0)
        let kept = Convert.plan(welcome: tv4k(), probe: p, encoders: enc)
        XCTAssertEqual(kept.way, .remux)
        XCTAssertNil(kept.burn)
        XCTAssertEqual(kept.subs, [1])
        XCTAssertFalse(kept.why.contains { $0.contains("burnt in") }, "\(kept.why)")
        // Not marked at all: left out, the picture copied.
        p.s = [sub("application/vobsub", "", false, false)]
        let copied = Convert.plan(welcome: tv4k(), probe: p, encoders: enc)
        XCTAssertEqual(copied.way, .remux)
        XCTAssertNil(copied.burn)
        p.s = [sub("text/vtt", "", true, false), sub("application/dvbsubs", "", true, false)]
        XCTAssertNil(Convert.plan(welcome: tv4k(), probe: p, encoders: enc).burn)
    }

    /// A receiver whose welcome lists picture subtitle formats (sub_types) gets those tracks beside the film, nothing
    /// burnt in; a format it does not list is burnt in when forced, as for a TV that lists none (luch-proto's
    /// picture_tracks_go_beside_the_film_to_a_receiver_that_shows_them).
    func testPictureTracksGoBesideTheFilmToAReceiverThatShowsThem() {
        var p = probe("video/x-msvideo", avc, 1920, 1080, Convert.ac3)
        p.s = [sub("application/x-subrip", "eng", true, false), sub("application/pgs", "eng", false, true),
               sub("application/pgs", "rus", false, false), sub("application/x-ffmpeg-eia_608", "", false, false)]
        var tv = tv4k()
        tv["sub_types"] = .array(["application/pgs", "application/vobsub", "application/dvbsubs"].map(JSONValue.string))
        let plan = Convert.plan(welcome: tv, probe: p, encoders: enc)
        XCTAssertEqual(plan.way, .remux, "\(plan.why)")
        XCTAssertNil(plan.video)
        XCTAssertNil(plan.burn)
        XCTAssertEqual(plan.subs, [0])
        XCTAssertEqual(plan.pics, [1, 2])
        XCTAssertFalse(plan.why.contains { $0.contains("burnt in") }, "\(plan.why)")
        let burnt = Convert.plan(welcome: tv4k(), probe: p, encoders: enc)
        XCTAssertEqual(burnt.way, .video)
        XCTAssertEqual(burnt.burn, 1)
        XCTAssertEqual(burnt.pics, [])
        p.s[1].codec = "application/dvbsubs"
        tv["sub_types"] = .array([.string("application/pgs")])
        let mixed = Convert.plan(welcome: tv, probe: p, encoders: enc)
        XCTAssertEqual(mixed.burn, 1)
        XCTAssertEqual(mixed.pics, [2])
        p.container = "video/x-matroska"
        let direct = Convert.plan(welcome: tv, probe: p, encoders: enc)
        XCTAssertEqual(direct.way, .direct)
        XCTAssertEqual(direct.pics, [])
        XCTAssertNil(direct.burn)
        p.container = "video/x-msvideo"
        p.v = nil
        XCTAssertEqual(Convert.plan(welcome: tv, probe: p, encoders: enc).pics, [])
    }

    func testPlaysAsItIs() {
        let p = Convert.plan(welcome: tv4k(), probe: probe("video/x-matroska", hevc, 3840, 2160, Convert.ac3),
                             encoders: enc)
        XCTAssertEqual(p.way, .direct, "\(p.why)")
    }

    func testContainerOnly() {
        let p = Convert.plan(welcome: tv4k(), probe: probe("video/x-msvideo", avc, 1280, 720, Convert.ac3),
                             encoders: enc)
        XCTAssertEqual(p.way, .remux)
        XCTAssertNil(p.video)
        XCTAssertNil(p.sound)
    }

    func testDtsBecomesAc3WithThePictureCopied() {
        let p = Convert.plan(welcome: tv4k(), probe: probe("video/x-matroska", hevc, 1920, 1080, "audio/vnd.dts"),
                             encoders: enc)
        XCTAssertEqual(p.way, .sound)
        XCTAssertEqual(p.sound?.codec, Convert.ac3)
        XCTAssertEqual(p.why, ["sound audio/vnd.dts"])
    }

    func testVp9OnATvWithoutItIsHevcAtTheScreen() {
        let p = Convert.plan(welcome: tv4k(), probe: probe("video/webm", vp9, 3840, 2160, "audio/opus", fps: 60),
                             encoders: enc)
        XCTAssertEqual(p.way, .video)
        XCTAssertEqual(p.video.map { [$0.codec, "\($0.w)x\($0.h)@\($0.fps)"] }, [hevc, "3840x2160@60.0"])
        XCTAssertEqual(p.sound?.codec, Convert.ac3, "Opus 5.1 is not listed by this TV: AC-3, which it passes through")
    }

    func testSizeLadderAndRateHalving() {
        let w = JSONValue.values(["media_types": [Convert.hls, "video/mp4"], "hw": ["play": ["video": [avc: [
            "decoder": "a", "hw": true, "max": "1920x1080", "max_fps": 30,
            "fps": ["1080": 30, "720": 60, "480": 60]]]]]])
        let v = Convert.plan(welcome: w, probe: probe("video/mp4", hevc, 3840, 2160, Convert.aac, fps: 60),
                             encoders: enc).video
        XCTAssertEqual(v.map { [$0.codec, "\($0.w)x\($0.h)@\($0.fps)"] }, [avc, "1280x720@60.0"])
        let w30 = JSONValue.values(["media_types": ["video/mp4", Convert.hls], "hw": ["play": ["video": [avc: [
            "decoder": "a", "hw": true, "fps": ["1080": 30, "720": 30, "480": 30]]]]]])
        let half = Convert.plan(welcome: w30, probe: probe("video/mp4", hevc, 3840, 2160, Convert.aac, fps: 60),
                                encoders: enc).video
        XCTAssertEqual(half.map { [$0.codec, "\($0.w)x\($0.h)@\($0.fps)"] }, [avc, "1920x1080@30.0"])
    }

    func testHdrKeptOnlyWhereShown() {
        var pr = probe("video/mp4", vp9, 3840, 2160, Convert.aac)
        pr.v?.bits = 10
        pr.v?.hdr = "hdr10"
        let out = Convert.plan(welcome: tv4k(), probe: pr, encoders: enc).video
        XCTAssertEqual(out?.bits, 10)
        XCTAssertEqual(out?.tone_map, false)
        let sdr = Convert.plan(welcome: tv4k(hdr: []), probe: pr, encoders: enc).video
        XCTAssertEqual(sdr?.bits, 8)
        XCTAssertEqual(sdr?.tone_map, true)
    }

    func testAfterAFailureAnotherCodec() {
        let p = Convert.plan(welcome: tv4k(), probe: probe("video/mp4", hevc, 3840, 2160, Convert.aac),
                             encoders: enc, failed: hevc)
        XCTAssertEqual(p.way, .video)
        XCTAssertEqual(p.video?.codec, avc)
    }

    func testOlderReceiverWithoutPlay() {
        let w = JSONValue.values(["decoders": [avc], "max": "1920x1080", "media_types": ["video/mp4", Convert.hls]])
        XCTAssertEqual(Convert.plan(welcome: w, probe: probe("video/mp4", avc, 1920, 1080, Convert.aac),
                                    encoders: enc).way, .direct)
        let p = Convert.plan(welcome: w, probe: probe("video/mp4", hevc, 1920, 1080, Convert.ac3), encoders: enc)
        XCTAssertEqual(p.video?.codec, avc)
        XCTAssertEqual(p.sound?.codec, Convert.aac)
    }

    func testNoHlsNoConversion() {
        let w = JSONValue.values(["decoders": [avc], "max": "1920x1080"])
        let p = Convert.plan(welcome: w, probe: probe("video/x-matroska", hevc, 1920, 1080, Convert.ac3), encoders: enc)
        XCTAssertEqual(p.way, .direct)
        XCTAssertEqual(p.why.last, "no HLS to convert to")
    }

    func testNoHardwareIsH264OnTheProcessorAt1080() {
        let p = Convert.plan(welcome: tv4k(), probe: probe("video/webm", vp9, 3840, 2160, "audio/opus", fps: 30),
                             encoders: .init(hw: [], tenBit: []))
        XCTAssertEqual(p.video.map { [$0.codec, "\($0.w)x\($0.h)"] }, [avc, "1920x1080"])
    }

    func testTheProbeReadsAsTheParityTableWritesIt() throws {
        let json = #"{"container":"audio/flac","dur":600,"a":[{"codec":"audio/flac","ch":2}]}"#
        let p = try JSONDecoder().decode(Convert.Probe.self, from: Data(json.utf8))
        XCTAssertNil(p.v)
        XCTAssertEqual(p.a, [.init(codec: "audio/flac", ch: 2)])
    }
}

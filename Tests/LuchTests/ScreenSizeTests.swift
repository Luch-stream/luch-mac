// The size the picture is made for: the mode the receiver's screen really shows (`hw.display.output`, PROTOCOL.md 5)
// when its decoder takes it, else the mode it draws its own menus at (`current`).
// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import LuchEngine

final class ScreenSizeTests: XCTestCase {
    /// A Horizon 20 Pro: menus at 1920x1080 on a 3840x2160 panel.
    private func tv(current: String = "1920x1080@60", output: String? = "3840x2160@60", type: String = "tv",
                    hevc: [String: Any]) -> ReceiverCaps {
        var display: [String: Any] = ["type": type, "current": current, "modes": ["3840x2160@60"]]
        if let output { display["output"] = output }
        return ReceiverCaps(welcome: message([
            "t": "welcome", "name": "tv", "model": "m", "modes": ["mirror"], "decoders": ["video/hevc"],
            "hw": ["video": ["video/hevc": hevc], "display": display],
        ]))!
    }

    private let uhd: [String: Any] = ["decoder": "c2", "max": "4096x2304", "1080p60": true, "2160p30": true,
                                      "2160p60": true, "low_latency": true]

    private func size(_ caps: ReceiverCaps, fps: Int = 60, extend: Bool = false) -> String {
        var o = MirrorOptions()
        o.codec = .hevc
        o.fps = fps
        o.sizeMode = .client
        o.extend = extend
        let plan = CodecPlanner.plan(caps: caps, receiverID: nil, options: o)
        return "\(plan.width)x\(plan.height)"
    }

    func testATvShowing4KGets4KWhenItsDecoderTakesIt() {
        XCTAssertEqual(tv(hevc: uhd).screenSize(mime: "video/hevc", fps: 60).width, 3840)
        XCTAssertEqual(size(tv(hevc: uhd)), "3840x2160")
    }

    func testFourKOnlyAtThirtyKeepsSixtyFramesAtTheMenusSize() {
        var slow = uhd
        slow["2160p60"] = false
        XCTAssertEqual(size(tv(hevc: slow)), "1920x1080")
        XCTAssertEqual(size(tv(hevc: slow), fps: 30), "3840x2160")
    }

    func testNothingSaysFourKPlays() {
        // No 2160p flags at all, a decoder for another codec only, an older receiver with no output.
        XCTAssertEqual(size(tv(hevc: ["decoder": "c2", "max": "4096x2304", "1080p60": true])), "1920x1080")
        XCTAssertEqual(tv(hevc: uhd).screenSize(mime: "video/avc", fps: 60).width, 1920)
        XCTAssertEqual(size(tv(output: nil, hevc: uhd)), "1920x1080")
        // A decoder that stops at 1080p.
        var small = uhd
        small["max"] = "1920x1080"
        XCTAssertEqual(tv(hevc: small).screenSize(mime: "video/hevc", fps: 60).width, 1920)
    }

    func testAnotherShapeKeepsCurrent() {
        XCTAssertEqual(size(tv(output: "4096x2160@60", hevc: uhd)), "1920x1080")
    }

    func testAPhoneDrawingBelowItsPanelGetsThePanel() {
        let phone = tv(current: "1008x2244@120", output: "1344x2992@120", type: "phone", hevc: uhd)
        let s = phone.screenSize(mime: "video/hevc", fps: 60)
        XCTAssertEqual("\(s.width)x\(s.height)", "1344x2992")
    }

    /// The extended desktop is a screen of the Mac's own at the TV's current size: 4K at scale 1 would be tiny text.
    func testTheExtendedDesktopStaysAtCurrent() {
        XCTAssertEqual(size(tv(hevc: uhd), extend: true), "1920x1080")
    }
}

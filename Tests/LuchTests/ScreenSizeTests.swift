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
        o.ownScreen = (width: 5120, height: 2880)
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

/// The rule's edges (the same table as the parity runner's spec/screen.json, PROTOCOL.md 5).
final class ScreenSizeEdgeTests: XCTestCase {
    private func caps(current: String? = "1920x1080@60", output: String? = "3840x2160@60", type: String = "tv",
                      refresh: Int? = nil, video: [String: Any]) -> ReceiverCaps {
        var display: [String: Any] = ["type": type]
        if let current { display["current"] = current }
        if let output { display["output"] = output }
        if let refresh { display["refresh"] = refresh }
        return ReceiverCaps(welcome: message([
            "t": "welcome", "name": "tv", "model": "m", "modes": ["mirror"], "decoders": Array(video.keys),
            "hw": ["video": video, "display": display],
        ]))!
    }

    private let hevc = "video/hevc"
    private let uhd: [String: Any] = ["decoder": "c2", "max": "4096x2304", "1080p60": true, "2160p30": true,
                                      "2160p60": true]

    private func screen(_ c: ReceiverCaps, fps: Int = 60, own: (width: Int, height: Int)? = nil,
                        mime: String = "video/hevc") -> String {
        let s = c.screenSize(mime: mime, fps: fps, own: own)
        return "\(s.width)x\(s.height)"
    }

    func testTheOneThousandEightyAtSixtyBranch() {
        // 1280x720 menus on a 1920x1080 panel: at 60 frames the decoder's 1080p60 decides.
        var d = uhd
        XCTAssertEqual(screen(caps(current: "1280x720@60", output: "1920x1080@60", video: [hevc: d])), "1920x1080")
        d["1080p60"] = false
        XCTAssertEqual(screen(caps(current: "1280x720@60", output: "1920x1080@60", video: [hevc: d])), "1280x720")
        // Up to 30 frames at 1080p or less: the max alone.
        XCTAssertEqual(screen(caps(current: "1280x720@60", output: "1920x1080@60", video: [hevc: d]), fps: 30),
                       "1920x1080")
    }

    func testThirtyAndThirtyOneFrames() {
        var d = uhd
        d["2160p60"] = false
        XCTAssertEqual(screen(caps(video: [hevc: d]), fps: 30), "3840x2160")
        XCTAssertEqual(screen(caps(video: [hevc: d]), fps: 31), "1920x1080")
    }

    func testAboveSixtyFramesNothingVouches() {
        XCTAssertEqual(screen(caps(video: [hevc: uhd]), fps: 60), "3840x2160")
        XCTAssertEqual(screen(caps(video: [hevc: uhd]), fps: 61), "1920x1080")
        XCTAssertEqual(screen(caps(video: [hevc: uhd]), fps: 120), "1920x1080")
    }

    func testAMaxGivenUprightTakesEitherWay() {
        var d = uhd
        d["max"] = "2160x4096"
        XCTAssertEqual(screen(caps(video: [hevc: d])), "3840x2160")
    }

    func testFlagsWithoutAMaxSayNothing() {
        var d = uhd
        d["max"] = nil
        XCTAssertEqual(screen(caps(video: [hevc: d])), "1920x1080")
    }

    func testAShapeWithinAPercentAndJustOutside() {
        // 3840x2150 is 0.5% off 16:9; 3840x2130 1.4%.
        XCTAssertEqual(screen(caps(output: "3840x2150@60", video: [hevc: uhd])), "3840x2150")
        XCTAssertEqual(screen(caps(output: "3840x2130@60", video: [hevc: uhd])), "1920x1080")
    }

    func testOnlyOneSideBiggerOrASmallerOutputKeepsCurrent() {
        XCTAssertEqual(screen(caps(current: "1920x1080@60", output: "1920x2160@60", video: [hevc: uhd])), "1920x1080")
        XCTAssertEqual(screen(caps(current: "3840x2160@60", output: "1920x1080@60", video: [hevc: uhd])), "3840x2160")
    }

    func testAPanelAboveUHDGetsUHDInItsShape() {
        var d = uhd
        d["max"] = "8192x8192"
        XCTAssertEqual(screen(caps(current: "1920x1080@60", output: "5120x2880@60", video: [hevc: d])), "3840x2160")
        XCTAssertEqual(screen(caps(current: "1920x1080@60", output: "7680x4320@60", video: [hevc: d])), "3840x2160")
    }

    func testNeverMorePixelsThanThisMacHas() {
        XCTAssertEqual(screen(caps(video: [hevc: uhd]), own: (width: 2560, height: 1440)), "2560x1440")
        // Upright or on its side, the Mac's screen is taken long side first.
        XCTAssertEqual(screen(caps(video: [hevc: uhd]), own: (width: 1440, height: 2560)), "2560x1440")
        // A 16:10 screen of 1920x1200: UHD's shape in it is 1920x1080, no bigger than current.
        XCTAssertEqual(screen(caps(video: [hevc: uhd]), own: (width: 1920, height: 1200)), "1920x1080")
    }

    func testAnOutputWithoutItsRateCounts() {
        XCTAssertEqual(screen(caps(output: "3840x2160", video: [hevc: uhd])), "3840x2160")
        XCTAssertEqual(screen(caps(output: "3840X2160@60", video: [hevc: uhd])), "3840x2160")
    }

    func testNoCurrentNoRaise() {
        XCTAssertEqual(screen(caps(current: nil, video: [hevc: uhd])), "0x0")
    }

    func testAPhoneUprightGetsItsPanelUpright() {
        let phone = caps(current: "1008x2244@120", output: "2992x1344@120", type: "phone", video: [hevc: uhd])
        XCTAssertEqual(screen(phone), "1344x2992")
    }

    // MARK: - the plan

    private func plan(_ c: ReceiverCaps, fps: Int = 60, chosen: Int? = nil, extend: Bool = false) -> CodecPlan {
        var o = MirrorOptions()
        o.codec = .hevc
        o.fps = fps
        o.chosenFps = chosen
        o.sizeMode = .client
        o.extend = extend
        o.ownScreen = (width: 5120, height: 2880)
        return CodecPlanner.plan(caps: c, receiverID: nil, options: o)
    }

    func testTheMacsOwnScreenHoldsThePlan() {
        var o = MirrorOptions()
        o.codec = .hevc
        o.sizeMode = .client
        o.ownScreen = (width: 2560, height: 1440)
        let p = CodecPlanner.plan(caps: caps(video: [hevc: uhd]), receiverID: nil, options: o)
        XCTAssertEqual("\(p.width)x\(p.height)", "2560x1440")
    }

    func testHeatAtThirtyFramesNeverRaisesTheSize() {
        var d = uhd
        d["2160p60"] = false
        var heat = HeatPolicy(action: .fps)
        XCTAssertTrue(heat.update(headroom: 0.9, thermal: "severe"))
        var o = MirrorOptions()
        o.codec = .hevc
        o.fps = 60
        o.sizeMode = .client
        o.ownScreen = (width: 5120, height: 2880)
        XCTAssertEqual(CodecPlanner.plan(caps: caps(video: [hevc: d]), receiverID: nil, options: o).width, 1920)
        heat.adjust(&o)
        XCTAssertEqual(o.fps, 30)
        let p = CodecPlanner.plan(caps: caps(video: [hevc: d]), receiverID: nil, options: o)
        XCTAssertEqual("\(p.width)x\(p.height)@\(p.fps)", "1920x1080@30")
        XCTAssertEqual(plan(caps(video: [hevc: d]), fps: 30, chosen: 60).width, 1920)
    }

    func testAPanelThatTopsOutAtThirtyIsJudgedAtThirty() {
        var d = uhd
        d["2160p60"] = false
        // Its fastest rate is 30: the session goes at 30, and 4K30 is what its decoder takes.
        let p = plan(caps(current: "1920x1080@30", output: "3840x2160@30", refresh: 30, video: [hevc: d]))
        XCTAssertEqual("\(p.width)x\(p.height)@\(p.fps)", "3840x2160@30")
    }

    func testADecoderWithoutSixtyAtTenEightyIsJudgedAtThirty() {
        // No 1080p60 and no 2160p60: the session is held at 30 anyway, so 4K30 is taken.
        let d: [String: Any] = ["decoder": "c2", "max": "4096x2304", "1080p60": false, "2160p30": true]
        let p = plan(caps(video: [hevc: d]))
        XCTAssertEqual("\(p.width)x\(p.height)@\(p.fps)", "3840x2160@30")
    }

    func testTheExtendedDesktopStaysAtCurrent() {
        let p = plan(caps(video: [hevc: uhd]), extend: true)
        XCTAssertEqual("\(p.width)x\(p.height)", "1920x1080")
    }

    // MARK: - a group

    func testAGroupsPictureIsTheSmallestAnyMemberTakes() {
        let big = caps(video: [hevc: uhd])
        var d = uhd
        d["2160p60"] = false
        let slow = caps(video: [hevc: d])
        var o = MirrorOptions()
        o.codec = .hevc
        o.sizeMode = .client
        o.ownScreen = (width: 5120, height: 2880)
        let alone = GroupSession.planPicture(members: [big], firstID: nil, options: o)
        XCTAssertEqual(alone.map { "\($0.width)x\($0.height)" }, "3840x2160")
        let both = GroupSession.planPicture(members: [big, slow], firstID: nil, options: o)
        XCTAssertEqual(both.map { "\($0.codec.rawValue) \($0.width)x\($0.height)" }, "video/hevc 1920x1080")
        // A member whose decoder stops at 1280x720 holds the group there.
        var small = uhd
        small["max"] = "1280x720"
        let tiny = caps(current: "1280x720@60", output: nil, video: [hevc: small, "video/avc": small])
        let three = GroupSession.planPicture(members: [big, tiny], firstID: nil, options: o)
        XCTAssertEqual(three.map { "\($0.width)x\($0.height)" }, "1280x720")
    }
}

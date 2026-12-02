// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto
import XCTest
@testable import LuchGallery

final class GalleryPlanTests: XCTestCase {
    func testPhotoListIsCentredOnTheTappedPhoto() {
        let video = Array(repeating: false, count: 10)
        let s = ShowPlan.at(video, 5, max: 5)
        XCTAssertEqual(s.positions, [3, 4, 5, 6, 7])
        XCTAssertEqual(s.up, 5)
        XCTAssertFalse(s.video)
    }

    func testListTakesMoreFromOneSideWhereTheOtherEnds() {
        let video = Array(repeating: false, count: 10)
        XCTAssertEqual(ShowPlan.at(video, 0, max: 4).positions, [0, 1, 2, 3])
        let end = ShowPlan.at(video, 9, max: 4)
        XCTAssertEqual(end.positions, [6, 7, 8, 9])
        XCTAssertEqual(end.index, 3)
    }

    func testVideosAreLeftOutOfAPhotoListAndGoAlone() {
        let video = [false, true, false, true, false]
        let s = ShowPlan.at(video, 2)
        XCTAssertEqual(s.positions, [0, 2, 4])
        XCTAssertEqual(s.index, 1)
        let v = ShowPlan.at(video, 3)
        XCTAssertTrue(v.video)
        XCTAssertEqual(v.positions, [3])
    }

    func testAtMostTwoHundredPhotosGo() {
        let s = ShowPlan.at(Array(repeating: false, count: 1000), 500)
        XCTAssertEqual(s.positions.count, 200)
        XCTAssertEqual(s.up, 500)
    }

    func testTurnWithinTheListIsAPhotoIndexElseANewList() {
        let video = [false, false, true, false, false]
        let shown = ShowPlan.at(video, 0, max: 3) // [0, 1, 3]
        XCTAssertEqual(ShowPlan.turn(shown, video, to: 0, max: 3), .nothing)
        XCTAssertEqual(ShowPlan.turn(shown, video, to: 1, max: 3), .index(1))
        XCTAssertEqual(ShowPlan.turn(shown, video, to: 2, max: 3), .send(ShowStep(video: true, positions: [2], index: 0)))
        guard case let .send(next) = ShowPlan.turn(shown, video, to: 4, max: 3) else { return XCTFail() }
        XCTAssertEqual(next.up, 4)
        XCTAssertEqual(ShowPlan.turn(nil, video, to: 1, max: 3), .send(ShowPlan.at(video, 1, max: 3)))
    }
}

final class GalleryFollowTests: XCTestCase {
    private func photos(_ positions: [Int], up: Int) -> ShowStep { ShowStep(video: false, positions: positions, index: up) }

    func testTheTVsTurnIsFollowedOnce() {
        var show = TVShow()
        show.sent(photos([0, 1, 2], up: 0))
        var follow = PageFollow()
        follow.reset(show.tvTurns)
        XCTAssertTrue(show.receive(.photoIndex(PhotoIndexPayload(index: 2))))
        XCTAssertEqual(show.step?.up, 2)
        XCTAssertEqual(follow.follow(tvTurns: show.tvTurns, upAt: 2, at: 0, dragging: false), 2)
        // The same turn seen again is not followed a second time.
        XCTAssertNil(follow.follow(tvTurns: show.tvTurns, upAt: 2, at: 0, dragging: false))
    }

    func testThePhonesOwnTurnIsNotATurnOfTheTV() {
        var show = TVShow()
        show.sent(photos([0, 1, 2], up: 0))
        show.turned(1)
        XCTAssertEqual(show.tvTurns, 0)
        // The receiver confirms the phone's turn with the same index: nothing changes.
        XCTAssertFalse(show.receive(.photoIndex(PhotoIndexPayload(index: 1))))
        XCTAssertEqual(show.tvTurns, 0)
    }

    func testAFingerOnThePagesWins() {
        var follow = PageFollow()
        follow.reset(0)
        XCTAssertNil(follow.follow(tvTurns: 1, upAt: 3, at: 1, dragging: true))
        XCTAssertNil(follow.follow(tvTurns: 1, upAt: 3, at: 1, dragging: false))
    }

    func testAnIndexOutsideTheListIsIgnored() {
        var show = TVShow()
        show.sent(photos([4, 5], up: 0))
        XCTAssertFalse(show.receive(.photoIndex(PhotoIndexPayload(index: 9))))
        XCTAssertEqual(show.step?.up, 4)
    }

    func testMediaStateMovesTheClockAndTracks() {
        var show = TVShow()
        show.sent(ShowStep(video: true, positions: [3], index: 0))
        let t0 = Date(timeIntervalSince1970: 1000)
        let state = MediaStatePayload(by: "receiver", dur: 60, pos: 10, rate: 2, sel: MediaSel(audio: "a1"),
                                      state: "playing",
                                      tracks: MediaTracks(audio: [MediaTrack(id: "a0"), MediaTrack(id: "a1")]))
        XCTAssertTrue(show.receive(.mediaState(state), at: t0))
        XCTAssertEqual(show.clock?.position(at: t0.addingTimeInterval(3)), 16)
        XCTAssertEqual(show.clock?.position(at: t0.addingTimeInterval(100)), 60, "never past the end")
        XCTAssertEqual(show.clock?.by, "receiver")
        XCTAssertEqual(show.tracks?.audio?.count, 2)
        XCTAssertEqual(show.selected?.audio, "a1")
        XCTAssertTrue(show.receive(.mediaState(MediaStatePayload(pos: 20, state: "paused")), at: t0))
        XCTAssertEqual(show.clock?.position(at: t0.addingTimeInterval(30)), 20, "a paused clock stands")
        XCTAssertEqual(show.tracks?.audio?.count, 2, "tracks are kept from the last state that had them")
    }

    func testBackOnTheRemoteEndsTheShowButAReplacedListDoesNot() {
        var show = TVShow()
        show.sent(photos([0, 1], up: 0))
        XCTAssertFalse(show.receive(.stop(StopPayload(by: "receiver", reason: "replaced"))))
        XCTAssertNotNil(show.step)
        XCTAssertTrue(show.receive(.stop(StopPayload(by: "receiver", reason: "back"))))
        XCTAssertNil(show.step)
        XCTAssertEqual(show.endedBy, "back")
    }
}

final class GallerySelectionTests: XCTestCase {
    func testPickedInOrderAndNumbered() {
        var s = Selection<String>()
        s.toggle("c")
        s.toggle("a")
        s.toggle("b")
        XCTAssertEqual(s.ids, ["c", "a", "b"])
        XCTAssertEqual(s.number(of: "a"), 2)
        s.toggle("a")
        XCTAssertEqual(s.ids, ["c", "b"])
        XCTAssertNil(s.number(of: "a"))
        XCTAssertEqual(s.ordered(by: ["a", "b", "c"]), ["b", "c"])
    }

    func testDragPicksOrUnpicksAll() {
        var s = Selection<Int>()
        s.toggle(2)
        s.drag([1, 2, 3], picking: true)
        XCTAssertEqual(s.ids, [2, 1, 3])
        s.drag([2, 3], picking: false)
        XCTAssertEqual(s.ids, [1])
    }

    func testWhatLeftTheLibraryIsForgotten() {
        var s = Selection<Int>()
        [1, 2, 3].forEach { s.toggle($0) }
        s.keep(only: [1, 3, 9])
        XCTAssertEqual(s.ids, [1, 3])
        XCTAssertFalse(s.contains(2))
    }
}

final class GalleryFormatTests: XCTestCase {
    private func receiver(_ json: String) throws -> ReceiverAbilities {
        guard case let .welcome(w) = try JSONDecoder().decode(Message.self, from: Data(json.utf8)) else { throw XCTSkip("not a welcome") }
        return ReceiverAbilities(w)
    }

    /// A 4K TV with HEVC (10-bit, 4K60) and H.264 up to 1080p, as Android receivers say it.
    private var tv4K: String {
        #"{"t":"welcome","v":1,"modes":["photo","media"],"decoders":["video/avc","video/hevc"],"max":"3840x2160","# +
            #""hw":{"video":{"video/hevc":{"max":"3840x2160","2160p30":true,"2160p60":true,"10bit":true},"# +
            #""video/avc":{"max":"1920x1080","2160p30":false,"10bit":false}},"display":{"hdr":true}},"# +
            #""media_types":["video/mp4","video/quicktime"]}"#
    }

    func testHEICIsSentAsItIsOnlyToAReceiverThatListsHEIF() throws {
        let plain = try receiver(tv4K)
        XCTAssertEqual(Formats.photo(uti: "public.heic", for: plain), .jpeg)
        XCTAssertEqual(Formats.photo(uti: "public.jpeg", for: plain), .original(mime: "image/jpeg"))
        XCTAssertEqual(Formats.photo(uti: "public.png", for: plain), .original(mime: "image/png"))
        XCTAssertEqual(Formats.photo(uti: "com.adobe.raw-image", for: plain), .jpeg, "RAW goes as JPEG")
        let heif = try receiver(#"{"t":"welcome","modes":["photo"],"image_types":["image/heif"]}"#)
        XCTAssertEqual(Formats.photo(uti: "public.heic", for: heif), .original(mime: "image/heif"))
        let named = try receiver(#"{"t":"welcome","modes":["photo"],"image_types":["image/heic"]}"#)
        XCTAssertEqual(Formats.photo(uti: "public.heic", for: named), .original(mime: "image/heic"))
    }

    func test4KHDRVideoGoesAsTheOriginalToA4KHDRTV() throws {
        let v = VideoInfo(codec: "hvc1", width: 3840, height: 2160, fps: 60, tenBit: true, hdr: true)
        XCTAssertEqual(Formats.video(v, for: try receiver(tv4K)), .original(mime: "video/quicktime"))
        // Portrait: the same size the other way round.
        let portrait = VideoInfo(codec: "hvc1", width: 2160, height: 3840, fps: 30, tenBit: true)
        XCTAssertEqual(Formats.video(portrait, for: try receiver(tv4K)), .original(mime: "video/quicktime"))
    }

    func testAMovIsNamedMP4ToAReceiverThatDoesNotListQuickTime() throws {
        let r = try receiver(#"{"t":"welcome","modes":["media"],"decoders":["video/avc"],"media_types":["video/mp4"]}"#)
        let v = VideoInfo(codec: "avc1", width: 1920, height: 1080)
        XCTAssertEqual(Formats.video(v, for: r), .original(mime: "video/mp4"))
        let old = try receiver(#"{"t":"welcome","modes":["media"]}"#)
        XCTAssertEqual(Formats.video(v, for: old), .original(mime: "video/mp4"), "no lists: H.264 in MP4")
    }

    func testHEVCToAnH264OnlyTVIsExportedAsH264At1080p() throws {
        let r = try receiver(#"{"t":"welcome","modes":["media"],"decoders":["video/avc"],"max":"1920x1080"}"#)
        let v = VideoInfo(codec: "hvc1", width: 3840, height: 2160, fps: 30, tenBit: true, hdr: true)
        guard case let .export(plan, why) = Formats.video(v, for: r) else { return XCTFail() }
        XCTAssertEqual(plan, ExportPlan(codec: "avc", longSide: 1920, hdr: false))
        XCTAssertTrue(why.contains("video/hevc"))
    }

    func testTenBitToAnEightBitHEVCDecoderLosesHDRButKeeps4K() throws {
        let r = try receiver(#"{"t":"welcome","modes":["media"],"decoders":["video/hevc"],"max":"3840x2160","# +
                             #""hw":{"video":{"video/hevc":{"max":"3840x2160","2160p30":true,"2160p60":false,"10bit":false}}}}"#)
        let hdr = VideoInfo(codec: "hvc1", width: 3840, height: 2160, fps: 30, tenBit: true, hdr: true)
        XCTAssertEqual(Formats.video(hdr, for: r), .export(ExportPlan(codec: "hevc", longSide: 3840, hdr: false),
                                                           why: "no 10-bit video/hevc"))
        let fast = VideoInfo(codec: "hvc1", width: 3840, height: 2160, fps: 60)
        guard case let .export(plan, _) = Formats.video(fast, for: r) else { return XCTFail() }
        XCTAssertEqual(plan.longSide, 1920, "4K60 to a 4K30 decoder: 1080p")
    }

    func testAReceiverWithoutMediaPlaysNoVideo() throws {
        let r = try receiver(#"{"t":"welcome","modes":["photo"]}"#)
        XCTAssertEqual(Formats.video(VideoInfo(codec: "avc1", width: 640, height: 480), for: r), .unplayable)
    }
}

final class GalleryRemoteTests: XCTestCase {
    func testSubtitlesOffIsAnExplicitNull() throws {
        let off = Message.mediaCmd(MediaCommand.subtitles(nil))
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(off)) as? [String: Any]
        XCTAssertEqual(json?["do"] as? String, "sub")
        XCTAssertTrue(json?.keys.contains("id") == true)
        XCTAssertTrue(json?["id"] is NSNull)
        let on = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Message.mediaCmd(MediaCommand.subtitles("s1"))))
        XCTAssertEqual((on as? [String: Any])?["id"] as? String, "s1")
    }

    func testSeekStaysWithinTheVideo() {
        XCTAssertEqual(MediaCommand.seek(-3, dur: 10).pos, 0)
        XCTAssertEqual(MediaCommand.seek(30, dur: 10).pos, 10)
        XCTAssertEqual(MediaCommand.seek(30, dur: nil).pos, 30)
    }

    func testSlideshowWaitsForAVideoToEndAndLoops() {
        let t0 = Date(timeIntervalSince1970: 0)
        var s = Slideshow(interval: 5, loops: true, since: t0)
        XCTAssertNil(s.next(at: t0.addingTimeInterval(4), position: 0, count: 3, isVideo: false, videoEnded: false))
        XCTAssertEqual(s.next(at: t0.addingTimeInterval(5), position: 0, count: 3, isVideo: false, videoEnded: false), 1)
        XCTAssertNil(s.next(at: t0.addingTimeInterval(60), position: 1, count: 3, isVideo: true, videoEnded: false))
        XCTAssertEqual(s.next(at: t0.addingTimeInterval(60), position: 1, count: 3, isVideo: true, videoEnded: true), 2)
        XCTAssertEqual(s.next(at: t0.addingTimeInterval(60), position: 2, count: 3, isVideo: false, videoEnded: false), 0)
        s.loops = false
        XCTAssertNil(s.next(at: t0.addingTimeInterval(60), position: 2, count: 3, isVideo: false, videoEnded: false))
        s.restart(at: t0.addingTimeInterval(60))
        XCTAssertNil(s.next(at: t0.addingTimeInterval(61), position: 0, count: 3, isVideo: false, videoEnded: false))
    }
}

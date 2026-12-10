// Photos as stills on an AirPlay TV that shows none by link, as luch-win's still.rs (luchd's): a picture fitted into
// the TV's screen becomes one H.264 IDR, carried by a mirroring session (AirPlayMirror) with heartbeats between.
//
// - A TV that pairs the HomeKit way gets I_PCM pictures (AirPlayStill.pcmIDR): exact, no encoder.
// - A TV of the old way (XGIMI's projectors: FairPlay SAP, no HomeKit pairing) gets pictures VideoToolbox encodes
//   (`Coder.videoToolbox`): an I_PCM picture of about 3 MB at 1080p is more than XGIMI's decoder takes
//   (`BufferOverflowException`, 2026-12-04). Its SPS says nothing is held back for reordering (H264.lowDelaySPS; the
//   decoder otherwise keeps the picture), no SEI goes ahead of the slice (AirPlayScreen.Packer), and its link is the
//   old way's (AirPlayLink.fairPlay), on the RTSP of its `_raop._tcp` port.
//
// A picture is encoded once, as two IDRs with different `idr_pic_id`s that take turns (an encoder gives every IDR the
// same id, so the second is the first with another id put in, `withIDRPicID`): it goes three times in a row (XGIMI's
// decoder shows a picture once two more have come), again when the TV asks for a keyframe and every 10 s, and two IDRs
// in a row must not share an id. An album turns with `next`, `prev` and `photo_index` (`index`). A TV that ends the
// picture within 4 s (an Android TV behind its screensaver) is woken another way (its Google Cast way: CastV2.wake),
// linked to again and shown it once more; the old way wakes it before the first picture too.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
import CoreVideo
import Foundation
import LuchProto
import VideoToolbox

extension AirPlayStill {
    /// How many times in a row a picture goes each time it is sent.
    static let burst = 3
    /// Every how long the picture goes again (a TV that lost it, a decoder that wants one now and then).
    static let again = 10.0
    /// A session the TV ends sooner than this after its start was ended "at once": no person at it does that.
    static let atOnce = 4.0

    // MARK: - another idr_pic_id for an encoder's IDR

    /// A NAL unit's payload with emulation prevention taken out (00 00 03 becomes 00 00).
    static func unescape(_ b: ArraySlice<UInt8>) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(b.count)
        var zeros = 0
        for x in b {
            if zeros >= 2 && x == 3 {
                zeros = 0
                continue
            }
            out.append(x)
            zeros = x == 0 ? zeros + 1 : 0
        }
        return out
    }

    struct Read {
        let b: [UInt8]
        var pos = 0

        mutating func bit() -> UInt32? {
            guard pos / 8 < b.count else { return nil }
            let v = UInt32(b[pos / 8] >> (7 - UInt8(pos % 8)) & 1)
            pos += 1
            return v
        }

        mutating func u(_ n: Int) -> UInt32? {
            var v: UInt32 = 0
            for _ in 0..<n {
                guard let x = bit() else { return nil }
                v = v << 1 | x
            }
            return v
        }

        mutating func ue() -> UInt32? {
            var zeros = 0
            while true {
                guard let x = bit() else { return nil }
                if x == 1 { break }
                zeros += 1
                if zeros > 31 { return nil }
            }
            guard let rest = u(zeros) else { return nil }
            return UInt32((UInt64(1) << zeros) - 1) + rest
        }
    }

    /// The bits of `ue(v)` for `v`.
    static func ueLen(_ v: UInt32) -> Int { 2 * (31 - (v + 1).leadingZeroBitCount) + 1 }

    /// What of an SPS a slice header needs: log2_max_frame_num, separate_colour_plane_flag, frame_mbs_only_flag. Nil
    /// for one with scaling lists (not read here).
    static func spsFields(_ rbsp: [UInt8]) -> (Int, Bool, Bool)? {
        var r = Read(b: rbsp, pos: 8)
        guard let profile = r.u(8), r.u(16) != nil, r.ue() != nil else { return nil }
        var separate = false
        if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile) {
            guard let chroma = r.ue() else { return nil }
            if chroma == 3 {
                guard let s = r.bit() else { return nil }
                separate = s == 1
            }
            guard r.ue() != nil, r.ue() != nil, r.bit() != nil, let scaling = r.bit(), scaling == 0 else { return nil }
        }
        guard let log2 = r.ue(), let pocType = r.ue() else { return nil }
        switch pocType {
        case 0: guard r.ue() != nil else { return nil }
        case 1:
            guard r.bit() != nil, r.ue() != nil, r.ue() != nil, let n = r.ue() else { return nil }
            for _ in 0..<n { guard r.ue() != nil else { return nil } }
        default: break
        }
        guard r.ue() != nil, r.bit() != nil, r.ue() != nil, r.ue() != nil, let mbsOnly = r.bit() else { return nil }
        return (Int(log2) + 4, separate, mbsOnly == 1)
    }

    /// Where a slice header's `idr_pic_id` is (its first bit, the bit after it) and what it is.
    static func idBits(_ rbsp: [UInt8], _ f: (Int, Bool, Bool)) -> (Int, Int, UInt32)? {
        var r = Read(b: rbsp)
        guard r.ue() != nil, r.ue() != nil, r.ue() != nil else { return nil }
        if f.1 { guard r.u(2) != nil else { return nil } }
        guard r.u(f.0) != nil else { return nil }
        if !f.2 {
            guard let field = r.bit() else { return nil }
            if field == 1 { guard r.bit() != nil else { return nil } }
        }
        let at = r.pos
        guard let id = r.ue() else { return nil }
        return (at, r.pos, id)
    }

    static func fields(_ units: [ArraySlice<UInt8>]) -> (Int, Bool, Bool)? {
        guard let sps = units.first(where: { $0[$0.startIndex] & 0x1f == 7 }) else { return nil }
        return spsFields(unescape(sps))
    }

    /// The `idr_pic_id` of `au`'s first IDR slice.
    static func idrPicID(_ au: [UInt8]) -> UInt32? {
        let units = AirPlayScreen.nalUnits(au)
        guard let f = fields(units), let slice = units.first(where: { $0[$0.startIndex] & 0x1f == 5 }) else { return nil }
        return idBits(unescape(slice.dropFirst()), f)?.2
    }

    /// `au` (Annex B: SPS, PPS, IDR slices) with every IDR slice's `idr_pic_id` made `id`, and the id it had. Only an
    /// id whose code is as long as the old one's or a whole number of bytes longer (0 becomes 15: 1 bit, then 9) is
    /// put in, so the rest of the slice keeps its place within the byte (CABAC's data is byte-aligned) and nothing
    /// else moves. Nil when the stream is not one read here.
    static func withIDRPicID(_ au: [UInt8], _ id: UInt32) -> ([UInt8], UInt32)? {
        let units = AirPlayScreen.nalUnits(au)
        guard let f = fields(units) else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(au.count + 8)
        var old: UInt32?
        for u in units {
            let head = u[u.startIndex]
            guard head & 0x1f == 5 else {
                out += [0, 0, 0, 1] + u
                continue
            }
            let rbsp = unescape(u.dropFirst())
            guard let (at, end, was) = idBits(rbsp, f), old == nil || old == was,
                  (ueLen(id) - (end - at)) % 8 == 0, ueLen(id) >= end - at else { return nil }
            old = was
            var w = Bits()
            var rd = Read(b: rbsp)
            for _ in 0..<at { w.bit(rd.bit() == 1) }
            w.ue(id)
            rd.pos = end
            while let b = rd.bit() { w.bit(b == 1) }
            // The old RBSP ended on a byte; the new one is whole bytes longer.
            guard w.n == 0 else { return nil }
            out += nal(head, w.out)
        }
        guard let old else { return nil }
        return (out, old)
    }

    /// An `idr_pic_id` other than `old` that `withIDRPicID` can put in its place.
    static func otherIDRPicID(_ old: UInt32) -> UInt32 {
        (0...).lazy.map(UInt32.init).first { $0 != old && (ueLen($0) - ueLen(old)) % 8 == 0 && ueLen($0) >= ueLen(old) }!
    }

    // MARK: - an encoded IDR picture

    /// How a still becomes H.264.
    enum Coder: Equatable, CustomStringConvertible {
        /// Every macroblock I_PCM, made here (`pcmIDR`): no encoder needed, but too large for some receivers.
        case pcm
        /// VideoToolbox: one IDR at a high quality, its SPS made for output without delay.
        case videoToolbox

        var description: String { self == .pcm ? "I_PCM" : "VideoToolbox" }

        /// `img` as two IDR access units (Annex B, SPS and PPS in each) with different `idr_pic_id`s.
        func pictures(_ img: I420) throws -> [[UInt8]] {
            switch self {
            case .pcm: return [pcmIDR(img, idrID: 0), pcmIDR(img, idrID: 1)]
            case .videoToolbox:
                var a = try encodeH264(img, quality: 0.85)
                // Kept well under what a receiver's decoder takes in at once.
                if a.count > 1_200_000 { a = try encodeH264(img, quality: 0.6) }
                guard let old = idrPicID(a), let (b, _) = withIDRPicID(a, otherIDRPicID(old)) else {
                    throw TVError("an IDR not read here")
                }
                return [a, b]
            }
        }

        /// `pictures`, falling back to I_PCM (said in the log) when the encoder fails on this one.
        func picturesOrPCM(_ img: I420) -> [[UInt8]] {
            do {
                return try pictures(img)
            } catch {
                log("airplay: stills: \(self) failed (\(error.localizedDescription)), I_PCM for this one")
                return Coder.pcm.picturesOrPCM(img)
            }
        }
    }

    /// One picture as an H.264 IDR access unit (Annex B: SPS, PPS, the slices; no SEI), by VideoToolbox.
    static func encodeH264(_ img: I420, quality: Float) throws -> [UInt8] {
        var pbOut: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        guard CVPixelBufferCreate(nil, img.w, img.h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs,
                                  &pbOut) == kCVReturnSuccess, let pb = pbOut else {
            throw TVError("no picture buffer for the encoder")
        }
        CVPixelBufferLockBaseAddress(pb, [])
        // A buffer without its planes would go out as a picture of nothing: no picture then.
        guard let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self),
              let uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1)?.assumingMemoryBound(to: UInt8.self) else {
            CVPixelBufferUnlockBaseAddress(pb, [])
            throw TVError("the encoder's picture buffer has no planes")
        }
        let (ys, cs) = (CVPixelBufferGetBytesPerRowOfPlane(pb, 0), CVPixelBufferGetBytesPerRowOfPlane(pb, 1))
        img.data.withUnsafeBufferPointer { d in
            for row in 0..<img.h { (y + row * ys).update(from: d.baseAddress! + row * img.w, count: img.w) }
            let (cw, ch) = (img.w / 2, img.h / 2)
            let (u0, v0) = (img.w * img.h, img.w * img.h + cw * ch)
            for row in 0..<ch {
                let line = uv + row * cs
                for x in 0..<cw {
                    line[2 * x] = d[u0 + row * cw + x]
                    line[2 * x + 1] = d[v0 + row * cw + x]
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        var sessionOut: VTCompressionSession?
        guard VTCompressionSessionCreate(allocator: nil, width: Int32(img.w), height: Int32(img.h),
                                         codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                                         imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil,
                                         refcon: nil, compressionSessionOut: &sessionOut) == noErr,
              let session = sessionOut else { throw TVError("VideoToolbox has no H.264 encoder here") }
        defer { VTCompressionSessionInvalidate(session) }
        func set(_ k: CFString, _ v: CFTypeRef) { VTSessionSetProperty(session, key: k, value: v) }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Main_AutoLevel)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, 1 as CFNumber)
        set(kVTCompressionPropertyKey_Quality, quality as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(session)
        let got = Locked<(OSStatus, CMSampleBuffer?)>((noErr, nil))
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pb, presentationTimeStamp: CMTime(value: 0, timescale: 1), duration: .invalid,
            frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary,
            infoFlagsOut: nil) { s, _, sb in got.withLock { $0 = (s, sb) } }
        guard status == noErr else { throw TVError("VideoToolbox did not take the picture (\(status))") }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        let (s, sbOut) = got.withLock { $0 }
        guard s == noErr, let sb = sbOut, let fmt = CMSampleBufferGetFormatDescription(sb),
              let block = CMSampleBufferGetDataBuffer(sb) else { throw TVError("VideoToolbox made no picture (\(s))") }
        var au: [UInt8] = []
        var count = 0, lengthSize: Int32 = 4
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                           parameterSetSizeOut: nil, parameterSetCountOut: &count,
                                                           nalUnitHeaderLengthOut: &lengthSize)
        for i in 0..<count {
            var ptr: UnsafePointer<UInt8>?
            var size = 0
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let ptr else { continue }
            au += [0, 0, 0, 1] + Array(UnsafeBufferPointer(start: ptr, count: size))
        }
        var avcc = [UInt8](repeating: 0, count: CMBlockBufferGetDataLength(block))
        guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: avcc.count, destination: &avcc) == noErr else {
            throw TVError("VideoToolbox's picture could not be read")
        }
        var at = 0
        let ls = Int(lengthSize)
        while at + ls <= avcc.count {
            let n = avcc[at..<at + ls].reduce(0) { $0 << 8 | Int($1) }
            at += ls
            guard n > 0, at + n <= avcc.count else { break }
            // SEI stays out: the IDR's unit comes first.
            if avcc[at] & 0x1f != 6 { au += [0, 0, 0, 1] + avcc[at..<at + n] }
            at += n
        }
        return H264.lowDelayAccessUnit(au) ?? au
    }

    // MARK: - the session

    /// An album of links (a test's, a convenience): photo `index` of `photos` shown first.
    static func album(_ photos: [String], index: Int) -> Media {
        var m = Media()
        m.photo = true
        m.photos = photos.map { u in
            var i = Media()
            i.url = u
            i.photo = true
            return i
        }
        m.photoIndex = index
        m.url = photos.indices.contains(index) ? photos[index] : ""
        return m
    }

    static func showOldWay(_ d: Device, info: AirPlayInfo, photos: [String], index: Int, coder: Coder = .videoToolbox,
                           wake: (() throws -> Void)?, onState: StateSink?) throws -> TVSession {
        try showOldWay(d, info: info, album: album(photos, index: index), coder: coder, wake: wake, onState: onState)
    }

    /// Shows the pictures of `album` (one, several, a PDF's pages) on an AirPlay TV of the old way, keyed by FairPlay;
    /// `wake` wakes it another way first (its Google Cast way), and again when it ends the picture at once.
    static func showOldWay(_ d: Device, info: AirPlayInfo, album m: Media, coder: Coder = .videoToolbox,
                           wake: (() throws -> Void)?, onState: StateSink?) throws -> TVSession {
        let t = AirPlayDNS.oldWayTarget(d, info: info)
        // Woken before the pictures start (luchd 87d891b3): a screensaver ends them at once.
        if let wake {
            do { try wake() } catch {
                log("airplay: \(d.name): could not wake it through Cast (\(error.localizedDescription)); AirPlay anyway")
            }
        }
        let link = try AirPlayLink.fairPlay(t)
        let relink = wake.map { w in
            { () throws -> AirPlayLink in
                try w()
                log("airplay: \(d.name): the TV ended the picture at once; woke it through Cast, again")
                return try AirPlayLink.fairPlay(t)
            }
        }
        do {
            return try run(d, album: m, coder: coder, link: link, relink: relink, onState: onState)
        } catch {
            throw AirPlayFail.from(error)
        }
    }

    /// Shows the pictures of `m` on the TV `link` leads to, mirrored as stills made by `coder`, until stopped; turns
    /// as asked (Album). A TV that ends it at once is linked to again by `relink` (which wakes it) and shown it once
    /// more. `load` reads a picture's bytes (by its link unless given).
    static func run(_ d: Device, album m: Media, coder: Coder, link: AirPlayLink, relink: (() throws -> AirPlayLink)?,
                    onState: StateSink?, load: ((Media) throws -> [UInt8])? = nil) throws -> TVSession {
        let album = Album(m)
        guard !album.shown.url.isEmpty || load != nil else {
            link.close()
            throw TVError("no photo")
        }
        let r = try Runner(d, album: album, coder: coder, link: link, relink: relink, onState: onState,
                           load: load ?? { try AirPlayPlay.fetch($0.url) })
        Thread.detachNewThread { r.run() }
        return r.session
    }

    /// One stills session: its thread sends, turns and ends it.
    final class Runner: @unchecked Sendable {
        let session: TVSession
        let device: Device
        let album: Album
        let coder: Coder
        let relink: (() throws -> AirPlayLink)?
        let load: (Media) throws -> [UInt8]
        let options = AirPlayMirror.Options(size: (1920, 1080), audio: false, fps: 1)
        let size: (Int, Int)
        var mirror: AirPlayMirror
        var img: [[UInt8]]
        /// Which of the picture's two IDRs goes next: they take turns, also across pictures (every pair has the same
        /// two ids, so the one after the other always differs from the one sent before).
        var idr = 0
        var next = 0.0
        /// When the first picture went out (`run`): a mirror that ends soon after was woken too early.
        var began = now()
        var woken = false
        /// What the mirroring session said: a keyframe wanted, its end.
        let said = Locked<(wanted: Bool, ended: String?)>((false, nil))

        init(_ d: Device, album: Album, coder: Coder, link: AirPlayLink, relink: (() throws -> AirPlayLink)?,
             onState: StateSink?, load: @escaping (Media) throws -> [UInt8]) throws {
            device = d
            self.album = album
            self.coder = coder
            self.relink = relink
            self.load = load
            let m = try AirPlayMirror.start(link, options: options)
            do {
                try album.ready(album.index)
                img = coder.picturesOrPCM(try decode(try load(album.shown), into: m.size.0, m.size.1))
            } catch {
                m.stop()
                throw error
            }
            mirror = m
            size = m.size
            session = TVSession(device: d, onState: onState)
            hook(mirror)
            session.tell.asked()
            album.say(session.tell)
        }

        func hook(_ m: AirPlayMirror) {
            let said = said
            m.onKeyframe = { said.withLock { $0.wanted = true } }
            m.onEnd = { why in said.withLock { $0.ended = why } }
        }

        /// The picture, `burst` times in a row.
        func send() {
            for k in 0..<burst {
                if k > 0 { Thread.sleep(forTimeInterval: 0.04) }
                idr = 1 - idr
                mirror.video(Data(img[idr]), key: true, ptsUS: hostMicros())
            }
            next = now() + again
        }

        /// Puts `m` on the TV: decoded, encoded, sent.
        func show(_ m: Media) throws {
            img = coder.picturesOrPCM(try decode(try load(m), into: size.0, size.1))
            send()
        }

        func run() {
            began = now()
            send()
            session.finish(loop())
        }

        private func loop() -> String {
            let tell = session.tell
            while true {
                if let e = said.withLock({ $0.ended }) {
                    if now() - began < atOnce, !woken, let relink {
                        woken = true
                        do {
                            mirror = try AirPlayMirror.start(try relink(), options: options)
                            said.withLock { $0 = (false, nil) }
                            hook(mirror)
                            began = now()
                            send()
                            continue
                        } catch {
                            log("airplay: \(device.name): could not show it again: \(error.localizedDescription)")
                        }
                    }
                    return e == "gone" ? "gone" : "receiver"
                }
                if said.withLock({ let w = $0.wanted; $0.wanted = false; return w }) || now() >= next { send() }
                album.tick(tell: tell) { try show($0) }
                guard let (a, reply) = session.asks.take(until: min(now() + 0.2, album.deadline ?? .infinity)) else {
                    continue
                }
                switch a {
                case .stop, .leave:
                    mirror.stop()
                    reply.send(.success(nil))
                    if case .leave = a { return "replaced" }
                    return "sender"
                case .cmd(let c):
                    tell.asked()
                    reply.send(album.answer(c, tell: tell) { try show($0) }
                        ?? .failure(TVError("a photo takes photo_index, next and prev")))
                case .volume:
                    reply.send(.failure(TVError("a photo has no sound")))
                }
            }
        }
    }
}

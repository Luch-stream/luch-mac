// This screen on a TV without Luch (Cast Streaming, Miracast over MS-MICE): the same capture and encoders a Luch
// receiver gets, fed into the TV's `MirrorLink` instead of Luch's UDP. The link has agreed with the TV on the
// picture and the sound; this end captures the screen at that size, encodes it with the low-latency settings Luch
// uses, and hands each access unit and each frame of sound over with its capture time, which is what the TV plays by.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import LuchEngine
import LuchMedia
import LuchProto
import LuchTV

public final class TVMirror: @unchecked Sendable {
    public let link: MirrorLink
    /// The session ended without being asked (the TV closed it, the capture failed); why, in words.
    public var onStopped: ((String) -> Void)?
    public private(set) var codecLabel = ""

    private let lock = NSLock()
    private var capture: ScreenCapture?
    private var encoder: VideoEncoder?
    private var audio: OpusAudio?
    private var repeater: DispatchSourceTimer?
    private var lastFrame: (buffer: CVPixelBuffer, at: UInt64)?
    private var still = StillRepeat(fps: 1)
    private var stopped = false
    private let wantIDR = KeyframeFlag()

    public init(link: MirrorLink) {
        self.link = link
    }

    /// What to offer a TV: the codecs this Mac encodes in hardware (H.264 first, as every TV takes it, then HEVC),
    /// the screen's shape fitted into 1920x1080 at 60 fps, a bit rate a TV's Wi-Fi keeps up with. `wide`: a 16:9
    /// picture with the screen in it and black bars beside or above it, for a TV that fills its screen with whatever
    /// it gets (a Chromecast would cut a 16:10 Mac's top and bottom), as Chrome does when it mirrors a tab.
    public static func want(display: CGDirectDisplayID = CGMainDisplayID(), audio: Bool, soundOnly: Bool = false,
                            wide: Bool = false) -> MirrorWant {
        if soundOnly {
            return MirrorWant(codecs: [], width: 0, height: 0, fps: 0, kbps: 0, audio: true)
        }
        let mode = CGDisplayCopyDisplayMode(display)
        let screen = (mode?.width ?? 1920, mode?.height ?? 1080)
        let (sw, sh) = wide ? widened(screen) : screen
        let (w, h) = fitPicture(sw, sh, into: (1920, 1080))
        var codecs = [MirrorCodec.avc]
        if VideoEncoder.hasHardwareEncoder(kCMVideoCodecType_HEVC) { codecs.append(MirrorCodec.hevc) }
        let kbps = min(AutoBitrate.videoKbps(width: w, height: h, fps: 60, codec: .h264), 12_000)
        return MirrorWant(codecs: codecs, width: w & ~1, height: h & ~1, fps: 60, kbps: kbps, audio: audio)
    }

    /// The smallest 16:9 picture `size` fits in whole.
    static func widened(_ size: (Int, Int)) -> (Int, Int) {
        let (w, h) = size
        return w * 9 >= h * 16 ? (w, (w * 9 + 15) / 16) : ((h * 16 + 8) / 9, h)
    }

    /// Captures display `display` (nil: the main one) and feeds the link until `stop`.
    public func start(display: CGDirectDisplayID? = nil) async throws {
        link.onKeyframe = { [weak self] in self?.wantIDR.set() }
        link.onEnd = { [weak self] why in
            guard let self else { return }
            Task {
                await self.halt()
                self.onStopped?(why)
            }
        }
        if let p = link.picture {
            let codec: VideoCodec = p.codec == MirrorCodec.hevc ? .hevc : .h264
            guard let e = VideoEncoder(codec: codec, width: p.width, height: p.height, fps: p.fps, kbps: p.kbps,
                                       profile: p.profile.flatMap(VideoProfile.init(rawValue:))) else {
                link.stop()
                throw EngineError.encoder
            }
            codecLabel = "\(codec.label) \(p.width)x\(p.height)"
            e.onPacket = { [weak self] data, key, pts in
                self?.link.video(data, key: key, ptsUS: Self.micros(pts))
            }
            lock.withLock { encoder = e }
        }
        if let sound = link.sound {
            let pcm: Bool
            switch sound {
            case .opus: pcm = false
            case .pcm: pcm = true
            }
            guard let a = OpusAudio(bitrate: 128_000, frameMs: sound.frameMs, pcm: pcm) else {
                link.stop()
                throw EngineError.encoder
            }
            a.onPacket = { [weak self] data, pts in self?.link.audio(data, ptsUS: Self.micros(pts)) }
            lock.withLock { audio = a }
        }

        let capture = ScreenCapture()
        capture.onFrame = { [weak self] buffer, pts in
            guard let self, let e = self.lock.withLock({ self.encoder }) else { return }
            if self.link.wantsConstantRate {
                self.lock.withLock {
                    self.lastFrame = (buffer, Self.micros(pts))
                    // When it came, not its PTS: a late delivery would otherwise look older than it is.
                    self.still.captured(at: hostMicros())
                }
            }
            e.encode(buffer, pts: pts, forceIDR: self.wantIDR.take())
        }
        capture.onAudio = { [weak self] sample in self?.lock.withLock { self?.audio }?.push(sample) }
        capture.onStop = { [weak self] why in
            guard let self else { return }
            Task {
                await self.halt()
                self.link.stop()
                self.onStopped?("capture: \(why)")
            }
        }
        lock.withLock { self.capture = capture }
        let p = link.picture
        // ScreenCaptureKit hands out sound only from a screen stream; for sound only it is a tiny one, unused.
        do {
            try await capture.start(displayIndex: nil, displayID: display, width: p?.width ?? 64, height: p?.height ?? 36,
                                    fps: p?.fps ?? 1, audio: link.sound != nil, fit: .letterbox)
        } catch {
            link.stop()
            await halt()
            throw error
        }
        if link.wantsConstantRate, let p { repeatStill(fps: p.fps) }
        log("tv-mirror: \(codecLabel.isEmpty ? "sound only" : codecLabel), sound \(link.sound.map { "\($0)" } ?? "none")")
    }

    /// A still screen gives no frames, and some sinks (Samsung's Miracast) end a session without pictures: the last
    /// frame is encoded again on each tick of a timer at the mode's rate once no frame was captured for 1.5 frames'
    /// time, and none came since the last tick. The time is the last captured frame's, not the last repeat's: timed
    /// from the repeats, a still screen got every other tick (30 a second at 60). The slack keeps a capture that comes
    /// just after a tick from being doubled.
    public struct StillRepeat {
        let every: UInt64
        var captured: UInt64?
        var fresh = false
        public init(fps: Int) { every = 1_000_000 / UInt64(max(fps, 1)) }
        /// A captured frame, come at `at` (µs, `hostMicros`).
        public mutating func captured(at: UInt64) {
            captured = at
            fresh = true
        }
        /// The repeat timer's tick at `now`, once a frame's time: whether the last frame is encoded again.
        public mutating func tick(now: UInt64) -> Bool {
            defer { fresh = false }
            guard let c = captured, !fresh else { return false }
            return now >= c && now - c >= every * 3 / 2
        }
    }

    private func repeatStill(fps: Int) {
        let every = 1_000_000 / UInt64(max(fps, 1))
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "luch.tv-mirror.repeat", qos: .userInteractive))
        timer.schedule(deadline: .now(), repeating: .microseconds(Int(every)))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = hostMicros()
            guard let (e, last) = self.lock.withLock({ () -> (VideoEncoder, (buffer: CVPixelBuffer, at: UInt64))? in
                guard let e = self.encoder, let f = self.lastFrame, self.still.tick(now: now) else { return nil }
                self.lastFrame = (f.buffer, now)
                return (e, f)
            }) else { return }
            e.encode(last.buffer, pts: CMTime(value: CMTimeValue(now), timescale: 1_000_000), forceIDR: self.wantIDR.take())
        }
        timer.resume()
        lock.withLock { repeater = timer }
    }

    /// Ends it from this side: the TV is told, the capture stops.
    public func stop() async {
        link.stop()
        await halt()
    }

    private func halt() async {
        let (c, r) = lock.withLock { () -> (ScreenCapture?, DispatchSourceTimer?) in
            guard !stopped else { return (nil, nil) }
            stopped = true
            defer {
                capture = nil
                repeater = nil
                encoder = nil
                audio = nil
                lastFrame = nil
            }
            return (capture, repeater)
        }
        r?.cancel()
        await c?.stop()
    }

    static func micros(_ t: CMTime) -> UInt64 {
        let us = CMTimeConvertScale(t, timescale: 1_000_000, method: .roundHalfAwayFromZero).value
        return UInt64(max(0, us))
    }
}

/// A key frame asked for by the TV, taken once by the next encoded frame.
private final class KeyframeFlag: @unchecked Sendable {
    private var value = false
    private let lock = NSLock()
    func set() { lock.withLock { value = true } }
    func take() -> Bool { lock.withLock { defer { value = false }; return value } }
}

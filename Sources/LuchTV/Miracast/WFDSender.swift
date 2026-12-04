// The stream to a Miracast sink: encoded pictures and PCM from the capture, muxed into MPEG-TS and sent as RTP over
// UDP the moment they come, on the thread that made them (no queue, as for a Luch receiver). The same as
// luchd/src/tv/wfd/send.rs.
//
// One clock times everything: the PCR is the host clock, and each frame's capture time is put on it once, at the first
// frame, so the PTS of picture and sound and the PCR all move together. A sink that honours PTS shows a frame `lead`
// after its PCR; most sinks show pictures as they come and buffer a few frames, which is why the session wants 60
// pictures a second coming.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// `@unchecked Sendable`: the mux and its clock are under `lock`; the flags are read and written under it too.
public final class WFDSender: @unchecked Sendable {
    /// At most this long between two PCRs (H.222.0 allows 100 ms, WFD sinks lose their clock beyond 40).
    static let pcrEveryUS: UInt64 = 30_000
    /// At most this long between two PAT/PMT (D.4.2: 100 ms).
    static let psiEveryUS: UInt64 = 80_000
    /// A frame whose capture time is this far off the stream's clock means the capture started again: the clock is
    /// put on it anew instead of sending PTS that are seconds away.
    static let jumpUS: UInt64 = 2_000_000
    /// Sound whose time drifts this far from its sample count is put back on its capture time.
    static let audioSlipUS: UInt64 = 40_000
    /// RTP packets sent back to back before a short pause, so that an IDR does not overflow the Wi-Fi queue.
    static let burst = 16

    /// What the stream needs to know of the session.
    public struct Knobs: Sendable {
        public var video: TS.VideoInfo
        /// LPCM goes to the sink.
        public var audio: Bool
        /// How far each PTS is ahead of the PCR (µs): the sink's buffer, for a sink that honours PTS.
        public var leadUS: UInt64
        /// The least rate of the transport stream (kbit/s): a still screen is padded with null packets up to it.
        public var floorKbps: Int

        public init(video: TS.VideoInfo, audio: Bool, leadUS: UInt64 = 100_000, floorKbps: Int = 4_000) {
            self.video = video
            self.audio = audio
            self.leadUS = leadUS
            self.floorKbps = floorKbps
        }
    }

    /// The numbers of a session's stream, for `Stats`.
    public struct Counters: Equatable {
        public var frames = 0, idr = 0, bytes = 0, nulls = 0, audioPES = 0, resyncs = 0
    }

    let sock: UDPSocket
    let knobs: Knobs
    private let epoch = hostMicros()
    private let lock = NSLock()
    private var mux: TS.Mux
    private var rtp = TS.RTP(ssrc: UInt32.random(in: 1...UInt32.max), seq: UInt16.random(in: 0...UInt16.max))
    /// Capture time + `offset` = our clock (µs since `epoch`).
    private var offset: Int64?
    private var lastPSI: UInt64?
    private var lastPCR: UInt64?
    /// When the last picture went, and the bytes sent since: for the null padding.
    private var sinceVideo: (at: UInt64, sent: Int) = (0, 0)
    /// PCM waiting to make a whole 10 ms PES, big-endian already.
    private var pcm: [UInt8] = []
    /// The sound's start on our clock (µs) and the samples sent since.
    private var audioClock: (start: UInt64, samples: UInt64)?
    private var out: [UInt8] = []
    private var counts = Counters()
    /// The sink's PAUSE: nothing goes out until its PLAY.
    private var isPaused = false
    /// After a PLAY: pictures wait for the keyframe asked for, as the sink has nothing to predict them from.
    private var needIDR = false

    /// A sender to the sink's RTP port from `sock` (bound before the session is agreed on: its port is in the answer
    /// to SETUP).
    init(sock: UDPSocket, to: SockAddr, knobs: Knobs) throws {
        try sock.connect(to)
        self.sock = sock
        self.knobs = knobs
        mux = TS.Mux(video: knobs.video, audio: knobs.audio)
        out.reserveCapacity(256 * 1024)
    }

    public var counters: Counters { lock.withLock { counts } }
    public var paused: Bool { lock.withLock { isPaused } }

    /// The sink paused the stream (RTSP PAUSE): the session stays, the media stops.
    func pause() { lock.withLock { isPaused = true } }

    /// The sink's PLAY after a PAUSE: the stream goes on from the next keyframe (the caller asks for one).
    func resume() {
        lock.withLock {
            needIDR = true
            isPaused = false
        }
    }

    private func now() -> UInt64 { hostMicros() - epoch }

    /// The capture time `pts` on our clock; the clock is set at the first frame and again after a jump.
    private func onClock(_ pts: UInt64, _ now: UInt64) -> UInt64 {
        if let o = offset {
            let at = Int64(pts) + o
            if abs(at - Int64(now)) < Int64(Self.jumpUS) { return UInt64(max(0, at)) }
            counts.resyncs += 1
            audioClock = nil
        }
        offset = Int64(now) - Int64(pts)
        return now
    }

    /// A PCR and PAT/PMT when they are due (`pcr`: a PCR now in any case). PAT/PMT always come with a PCR, so a sink
    /// that joins on them has the clock at once.
    private func timing(_ now: UInt64, pcr: Bool) {
        let psi = lastPSI.map { now - $0 >= Self.psiEveryUS } ?? true
        if pcr || psi || (lastPCR.map { now - $0 >= Self.pcrEveryUS } ?? true) {
            mux.pcr(now * 27, &out)
            lastPCR = now
        }
        if psi {
            mux.tables(&out)
            lastPSI = now
        }
    }

    /// Sends what was muxed, as RTP stamped with the PCR's time.
    private func flush(_ now: UInt64) {
        let ts90 = UInt32(truncatingIfNeeded: now * 9 / 100)
        for (i, p) in rtp.packets(out, ts90: ts90).enumerated() {
            if i > 0 && i % Self.burst == 0 { usleep(250) }
            // A lost datagram costs the sink a picture until the next IDR it asks for; the RTSP session notices a
            // sink that is gone.
            sock.send(p)
        }
        counts.bytes += out.count
        sinceVideo.sent += out.count
        out.removeAll(keepingCapacity: true)
    }

    /// One access unit (Annex B) captured at `ptsUS`.
    public func video(_ au: [UInt8], idr: Bool, ptsUS: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        if isPaused || (!idr && needIDR) { return }
        needIDR = false
        let now = now()
        let t = onClock(ptsUS, now)
        // A keyframe starts with fresh tables, so a sink that just joined has everything in one burst.
        if idr {
            lastPSI = nil
            counts.idr += 1
        }
        timing(now, pcr: true)
        mux.video(au, pts90: (t + knobs.leadUS) * 9 / 100, &out)
        // Null packets up to the floor rate for the time since the last picture (at most two frames' worth).
        let dt = min(now - min(now, sinceVideo.at), 33_333)
        let want = knobs.floorKbps * Int(dt) / 8_000
        let have = sinceVideo.sent + out.count
        if sinceVideo.at > 0 && want > have {
            let n = (want - have) / TS.size
            TS.Mux.nulls(n, &out)
            counts.nulls += n
        }
        flush(now)
        sinceVideo = (now, 0)
        counts.frames += 1
    }

    /// PCM as the capture gives it (48 kHz, stereo, 16-bit little-endian, any length): cut into 10 ms PES, each
    /// stamped from the samples sent so far, so the sound's PTS step exactly 900 ticks.
    public func audio(_ pcmLE: [UInt8], ptsUS: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard knobs.audio, !isPaused else { return }
        let now = now()
        // The time of the first sample still waiting.
        let waiting = UInt64(pcm.count / 4) * 1_000_000 / 48_000
        let c = onClock(ptsUS, now)
        let t = c - min(c, waiting)
        if let a = audioClock, abs(Int64(a.start + a.samples * 1_000 / 48) - Int64(t)) < Int64(Self.audioSlipUS) {
            // On time.
        } else {
            if audioClock != nil { counts.resyncs += 1 }
            audioClock = (t, 0)
        }
        var i = 0
        while i + 1 < pcmLE.count {
            pcm.append(pcmLE[i + 1])
            pcm.append(pcmLE[i])
            i += 2
        }
        while pcm.count >= TS.lpcmBytes, let a = audioClock {
            let pts90 = (a.start + knobs.leadUS) * 9 / 100 + a.samples * 15 / 8
            timing(now, pcr: false)
            mux.lpcm(pcm[0..<TS.lpcmBytes], pts90: pts90, &out)
            pcm.removeFirst(TS.lpcmBytes)
            audioClock = (a.start, a.samples + UInt64(TS.lpcmSamples))
            counts.audioPES += 1
        }
        if !out.isEmpty { flush(now) }
    }

    public func stats() -> [String: Any] {
        let c = counters
        return ["frames": c.frames, "idr": c.idr, "bytes": c.bytes, "nulls": c.nulls, "audio_pes": c.audioPES,
                "resyncs": c.resyncs]
    }
}

// This Mac's sound to an AirPlay device: the capture's 48 kHz PCM (MirrorSound.pcm) resampled to AirPlay's 44.1 kHz,
// cut into packets of 352 frames, sealed, sent, the last 512 kept for resend requests, and a sync each second saying
// which RTP time plays at which moment of our clock. Two kinds of stream, as luchd has them:
//
// - a mirroring session's sound (screen.rs `SoundOut`, tvpipe §8): SSRC 0, sequence numbers from 1, RTP times from
//   352, the nonce a packet counter, syncs with flags 4 naming the newest frame less the lead;
// - a realtime stream to a speaker (session.rs `Media`, type 96): a random SSRC, sequence and RTP start, the first
//   packet marked, the nonce a packet counter as well (the 16-bit sequence number would come round to a nonce already
//   used under the same key after 65536 packets; the nonce travels in the packet's tail, and a resent packet is the
//   same bytes), syncs with flags 7 naming when the newest frame plays: when it was heard plus the delay.
// SPDX-License-Identifier: GPL-3.0-or-later
import AVFAudio
import Foundation

/// 16-bit stereo at 48 kHz, little endian, to 16-bit stereo at 44.1 kHz, big endian (RTP's order), through
/// AudioToolbox's sample-rate converter.
final class AirPlayResampler {
    private let converter: AVAudioConverter
    private let input: AVAudioFormat
    private let output: AVAudioFormat

    init?(from rate: Double = 48_000) {
        guard let i = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 2, interleaved: true),
              let o = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(AirPlayRTP.rate), channels: 2,
                                    interleaved: true),
              let c = AVAudioConverter(from: i, to: o) else { return nil }
        input = i
        output = o
        converter = c
    }

    /// What `le` (whole frames) becomes; the converter keeps a few frames back for the next call.
    func push(_ le: [UInt8]) -> [UInt8] {
        let frames = le.count / 4
        guard frames > 0, let inBuf = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(frames)),
              let outBuf = AVAudioPCMBuffer(pcmFormat: output,
                                            frameCapacity: AVAudioFrameCount(frames * 441 / 480 + 64)) else { return [] }
        inBuf.frameLength = AVAudioFrameCount(frames)
        le.withUnsafeBytes { src in
            inBuf.int16ChannelData![0].withMemoryRebound(to: UInt8.self, capacity: frames * 4) {
                $0.update(from: src.bindMemory(to: UInt8.self).baseAddress!, count: frames * 4)
            }
        }
        var given = false
        var error: NSError?
        converter.convert(to: outBuf, error: &error) { _, status in
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return inBuf
        }
        let n = Int(outBuf.frameLength) * 2
        let samples = UnsafeBufferPointer(start: outBuf.int16ChannelData![0], count: n)
        var out = [UInt8](repeating: 0, count: n * 2)
        for (i, s) in samples.enumerated() {
            let v = UInt16(bitPattern: s)
            out[2 * i] = UInt8(v >> 8)
            out[2 * i + 1] = UInt8(v & 0xff)
        }
        return out
    }
}

/// The packets of one sound stream, as they come; not thread-safe (its owner serializes).
final class AirPlaySoundOut {
    enum Kind {
        /// A mirroring session's sound, `lead` samples ahead.
        case mirror(format: AirPlayScreen.Sound, leadMs: Int)
        /// A realtime stream to a speaker, each frame played `delayMs` after it was heard.
        case realtime(delayMs: Int)
    }

    let kind: Kind
    let key: [UInt8]
    let clock: AirPlayRTP.Clock
    private let send: ([UInt8]) -> Void
    private let sendSync: ([UInt8]) -> Void
    private let resampler: AirPlayResampler?
    private var pending: [UInt8] = []
    private var heard = AirPlayRTP.Heard()
    private var started = false
    private var captured: UInt64 = 0
    private var packed: UInt64 = 0
    private var kept: [(seq: UInt16, packet: [UInt8])] = []
    private(set) var packets: UInt64 = 0
    private(set) var stale = 0
    private(set) var resent = 0
    private(set) var synced = false
    private let ssrc: UInt32
    private let seq0: UInt16
    private let rtp0: UInt32
    private var mark = true

    static let keep = 512

    /// `resample`: the PCM given is the capture's 48 kHz; else it is AirPlay's 44.1 kHz already (big endian).
    init(kind: Kind, key: [UInt8], clock: AirPlayRTP.Clock, resample: Bool = true, ssrc: UInt32 = 0,
         send: @escaping ([UInt8]) -> Void, sendSync: @escaping ([UInt8]) -> Void) {
        self.kind = kind
        self.key = key
        self.clock = clock
        self.send = send
        self.sendSync = sendSync
        resampler = resample ? AirPlayResampler() : nil
        switch kind {
        case .mirror:
            (self.ssrc, seq0, rtp0) = (0, 1, UInt32(AirPlayRTP.frames))
        case .realtime:
            let r = HAP.random(6)
            (self.ssrc, seq0, rtp0) = (ssrc, UInt16(r[0]) << 8 | UInt16(r[1]), r[2..<6].reduce(0) { $0 << 8 | UInt32($1) })
        }
    }

    var leadMs: Int {
        switch kind {
        case .mirror(_, let l): return l
        case .realtime(let d): return d
        }
    }

    /// Some sound captured at host time `us` (its first frame).
    func take(_ pcm: [UInt8], us: UInt64) {
        // Before the first packet, sound already too late to play goes (tvpipe §8.8).
        if !started {
            if us + UInt64(leadMs) * 1000 <= hostMicros() + 5000 {
                stale += 1
                return
            }
            started = true
        }
        let samples = resampler.map { $0.push(pcm) } ?? pcm
        heard.arrived(captured, at: us)
        captured += UInt64(samples.count / AirPlayRTP.frameBytes)
        pending += samples
        while pending.count >= AirPlayRTP.payload {
            let chunk = Array(pending.prefix(AirPlayRTP.payload))
            pending.removeFirst(AirPlayRTP.payload)
            if !synced { sync(first: true) }
            let seq = seq0 &+ UInt16(truncatingIfNeeded: packets)
            let time = rtp0 &+ UInt32(truncatingIfNeeded: packed)
            let p: [UInt8]
            switch kind {
            case .mirror(let format, _):
                p = AirPlayScreen.audioPacket(seq: seq, time: time, format.payload(chunk), key: key, n: packets)
            case .realtime:
                let h = AirPlayRTP.header(first: mark, seq: seq, time: time, ssrc: ssrc)
                mark = false
                p = AirPlayRTP.sealed(h, chunk, key: key, n: packets)
            }
            send(p)
            kept.append((seq, p))
            if kept.count > Self.keep { kept.removeFirst() }
            packets += 1
            packed += UInt64(AirPlayRTP.frames)
        }
    }

    /// The sync naming the newest packed frame; the first one marked.
    func sync(first: Bool = false) {
        guard first || synced, let at = heard.when(packed) else { return }
        let now = rtp0 &+ UInt32(truncatingIfNeeded: packed)
        switch kind {
        case .mirror(_, let lead):
            let samples = UInt32(UInt64(lead) * UInt64(AirPlayRTP.rate) / 1000)
            sendSync(AirPlayRTP.sync(first: first, play: now &- samples, ntp: clock.at(us: at), head: now, flags: 4))
        case .realtime(let delay):
            let ahead = UInt32(UInt64(delay) * UInt64(AirPlayRTP.rate) / 1000)
            sendSync(AirPlayRTP.sync(first: first, play: now, ntp: clock.at(us: at + UInt64(delay) * 1000),
                                     head: now &+ ahead, flags: 7))
        }
        synced = true
    }

    /// The answers to a resend request.
    func answer(_ req: [UInt8]) -> [[UInt8]] {
        let a = AirPlayRTP.resendAnswers(req) { seq in kept.first { $0.seq == seq }?.packet }
        resent += a.filter { $0.count > 8 }.count
        return a
    }
}

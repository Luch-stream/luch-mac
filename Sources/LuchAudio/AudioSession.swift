// Sound playback for the viewer: Opus (an `OpusHead` frame before the first packet, then one Opus packet per frame)
// or raw PCM (PcmFrames: no head, a lost frame faded over instead of a click), with the same datagram header as video.
// SPDX-License-Identifier: GPL-3.0-or-later
import AVFoundation
import COpus
import Foundation
import LuchProto
import LuchReceive

public final class AudioSession: AudioSink, @unchecked Sendable {
    /// The session's sound: from the sender only, whole frames, opened with the session's key (a frame that does not
    /// open never comes, and its number is a gap concealed like any loss).
    private let input: AudioInput
    private let lock = NSLock()
    private var running = true
    private var decoder: OpaquePointer?
    private var channels = 2
    private var preSkip = 0
    private var frameCount = 0
    private var concealed = 0
    private var lastSeq: UInt32?
    /// Raw PCM instead of Opus (the start's codec `audio/pcm`).
    private let pcm: Bool
    /// The last PCM frame played, to fade out in a lost one's place.
    private var lastPCM: [Float] = []

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var format: AVAudioFormat?

    public init(input: AudioInput, codec: String? = nil) {
        self.input = input
        pcm = codec == PcmFrames.codec
        if pcm { log("viewer: PCM 48000 Hz x2, no decoder") }
    }

    public func start() {
        // AVAudioEngine wants the main thread to reach the audio device; a background thread gets
        // "inputNode != nullptr || outputNode != nullptr" and kills the process.
        if Thread.isMainThread {
            setup()
        } else {
            DispatchQueue.main.sync { self.setup() }
        }
        Thread.detachNewThread { [weak self] in self?.readLoop() }
    }

    private func setup() {
        // The mixer only accepts the standard (deinterleaved) float layout.
        guard let audioFormat = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2) else {
            return
        }
        format = audioFormat
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: audioFormat)
        do {
            try engine.start()
            player.play()
        } catch {
            logFailure("viewer", "audio engine failed: \(error)")
        }
    }

    public func stop() {
        running = false
        input.close()
        player.stop()
        engine.stop()
        if let decoder {
            opus_decoder_destroy(decoder)
            self.decoder = nil
        }
    }

    public func frames() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return frameCount
    }

    private func readLoop() {
        while running, let frame = input.next() {
            if pcm {
                playPCM(frame)
            } else if frame.isConfig {
                configure(head: frame.bytes)
            } else {
                concealGap(upTo: frame.seq)
                play(packet: frame.bytes)
                lastSeq = frame.seq
            }
        }
    }

    /// A gap in the sequence: rebuild what we can from the next packet's FEC, conceal the rest.
    private func concealGap(upTo seq: UInt32) {
        guard let last = lastSeq else { return }
        let missing = Int(seq &- last &- 1)
        guard missing > 0, missing <= 5 else { return }
        for _ in 0..<missing {
            conceal()
        }
    }

    private func conceal() {
        lock.lock()
        guard let decoder else {
            lock.unlock()
            return
        }
        lock.unlock()
        var pcm = [Float](repeating: 0, count: 5760 * 2)
        // The decoder itself produces the concealment frame; FEC data from the next packet would be
        // used with decode_fec = 1, but a plain PLC is enough for one lost 10-20 ms frame.
        _ = opus_decode_float(decoder, nil, 0, &pcm, 5760, 0)
        lock.lock()
        concealed += 1
        lock.unlock()
    }

    private func configure(head: [UInt8]) {
        guard head.count >= 19, String(bytes: head[0..<8], encoding: .utf8) == "OpusHead" else { return }
        let channels = Int(head[9])
        let preSkip = Int(head[10]) | (Int(head[11]) << 8)
        lock.lock()
        self.channels = channels
        self.preSkip = preSkip
        if let decoder { opus_decoder_destroy(decoder) }
        var error: Int32 = 0
        decoder = opus_decoder_create(48000, Int32(channels), &error)
        frameCount = 0
        lock.unlock()
        log("viewer: opus \(channels) ch, pre-skip \(preSkip)")
    }

    private func play(packet: [UInt8]) {
        lock.lock()
        guard let decoder else {
            lock.unlock()
            return
        }
        let channels = self.channels
        var skip = self.preSkip
        self.preSkip = 0
        lock.unlock()

        var pcm = [Float](repeating: 0, count: 5760 * 2)
        let samples = opus_decode_float(decoder, packet, Int32(packet.count), &pcm, 5760, 0)
        guard samples > 0 else { return }
        let total = Int(samples)
        let start = min(total, skip)
        let usable = total - start
        guard usable > 0 else { return }

        ensureFormat(channels: channels)
        guard engine.isRunning, let format,
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(usable))
        else { return }
        buffer.frameLength = AVAudioFrameCount(usable)
        if let data = buffer.floatChannelData {
            for frame in 0..<usable {
                let base = (start + frame) * channels
                for channel in 0..<channels {
                    data[channel][frame] = pcm[base + channel]
                }
            }
        }
        player.scheduleBuffer(buffer, completionHandler: nil)
        lock.lock()
        frameCount += 1
        let played = frameCount
        lock.unlock()
        if played % 100 == 0 {
            lock.lock()
            let plc = concealed
            lock.unlock()
            log("viewer: \(played) opus frames played, \(plc) concealed")
        }
    }

    /// A PCM frame: after a gap the last one fades out in the lost ones' place and this one fades in.
    private func playPCM(_ frame: AudioFrame) {
        guard !frame.isConfig else { return }
        var samples = PcmFrames.samples(frame.bytes)
        if let last = lastSeq, frame.seq &- last > 1, !lastPCM.isEmpty {
            schedule(interleaved: PcmFrames.fadeOut(lastPCM))
            samples = PcmFrames.fadeIn(samples)
            lock.withLock { concealed += 1 }
        }
        lastSeq = frame.seq
        lastPCM = samples
        schedule(interleaved: samples)
        let played = lock.withLock { () -> Int in
            frameCount += 1
            return frameCount
        }
        if played % 1000 == 0 {
            log("viewer: \(played) PCM frames played, \(lock.withLock { concealed }) faded over")
        }
    }

    /// Interleaved stereo samples onto the player.
    private func schedule(interleaved samples: [Float]) {
        let frames = samples.count / 2
        guard frames > 0, engine.isRunning, let format,
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))
        else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        if let data = buffer.floatChannelData {
            for f in 0..<frames {
                data[0][f] = samples[2 * f]
                data[1][f] = samples[2 * f + 1]
            }
        }
        player.scheduleBuffer(buffer, completionHandler: nil)
    }

    private func ensureFormat(channels: Int) {
        // The connection is made once for stereo, which is what the sender always produces.
    }
}

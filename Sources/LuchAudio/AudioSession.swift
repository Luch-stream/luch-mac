// Sound playback for the viewer: Opus (an `OpusHead` frame before the first packet, then one Opus packet per frame)
// or raw PCM (PcmFrames), with the same datagram header as video. The packets go through LuchPlayout (order,
// concealment, a target from arrival, the sender's clock followed) and an AVAudioSourceNode pulls the sound out on the
// audio thread. While it plays, this process asks the output device for a 128-frame cycle (2.7 ms) and puts back what
// it had when it stops.
// SPDX-License-Identifier: GPL-3.0-or-later
import AVFoundation
import CoreAudio
import Foundation
import LuchPlayout
import LuchProto
import LuchReceive

public final class AudioSession: AudioSink, @unchecked Sendable {
    /// The session's sound: from the sender only, whole frames, opened with the session's key (a frame that does not
    /// open never comes, and its number is a gap concealed like any loss).
    private let input: AudioInput
    private let lock = NSLock()
    private var running = true
    private var packets = 0
    /// Raw PCM instead of Opus (the start's codec `audio/pcm`).
    private let pcm: Bool
    private let opus: OpusCodec?
    private let playout: Playout

    private let engine = AVAudioEngine()
    private var source: AVAudioSourceNode?
    private var device = DeviceCycle()
    private var observer: NSObjectProtocol?
    private var granted: Output?

    /// What the output device gave this process: its IO cycle, the output node's `presentationLatency` (the
    /// device's own, past the cycle) and the mixer's `outputPresentationLatency` (from the mixer to the ear), seconds.
    public struct Output: Sendable {
        public let frames: Int
        public let presentationLatency: Double
        public let outputLatency: Double
    }

    /// The device's side once the engine runs; nil before.
    public var output: Output? { lock.withLock { granted } }

    /// Sees each cycle's left channel as it goes to the device, on the audio thread: for a test that records what
    /// the playout played. Set before `start`; it must not lock or allocate.
    public var tap: (@Sendable (UnsafePointer<Float>, Int) -> Void)?

    /// The playout's per-packet trace (Playout.trace), for a sound check. Set before `start`.
    public var trace: ((String) -> Void)? {
        get { playout.trace }
        set { playout.trace = newValue }
    }

    public init(input: AudioInput, codec: String? = nil) {
        self.input = input
        pcm = codec == PcmFrames.codec
        if pcm {
            opus = nil
            playout = Playout(codec: PcmCodec())
            log("viewer: PCM 48000 Hz x2, no decoder")
        } else {
            let opus = OpusCodec()
            self.opus = opus
            playout = Playout(codec: opus)
        }
    }

    public func start() {
        // AVAudioEngine wants the main thread to reach the audio device; a background thread gets
        // "inputNode != nullptr || outputNode != nullptr" and kills the process.
        if Thread.isMainThread {
            setup()
        } else {
            DispatchQueue.main.sync { self.setup() }
        }
        // The packets' thread conceals what is due before the device asks: at the default priority it was woken
        // a few ms late now and then, which the playout counted as the network's lateness, or ran dry over.
        let reader = Thread { [weak self] in self?.readLoop() }
        reader.qualityOfService = .userInteractive
        reader.name = "luch.audio.read"
        reader.start()
    }

    private func setup() {
        // The mixer only accepts the standard (deinterleaved) float layout.
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2) else { return }
        let playout = self.playout
        let tap = self.tap
        let source = AVAudioSourceNode(format: format) { _, _, frameCount, list -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            guard let left = buffers.first?.mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            let right = buffers.count > 1 ? buffers[1].mData?.assumingMemoryBound(to: Float.self) : nil
            playout.render(frames: Int(frameCount), left: left, right: right)
            tap?(left, Int(frameCount))
            return noErr
        }
        self.source = source
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            // Another output (headphones in, a display's speakers): the engine stopped; on again with a short cycle.
            MainActor.assumeIsolated { self?.restart() }
        }
        restart()
    }

    private func restart() {
        guard running else { return }
        device.shorten(engine.outputNode.audioUnit)
        do {
            try engine.start()
        } catch {
            logFailure("viewer", "audio engine failed: \(error)")
            return
        }
        let frames = device.frames ?? 512
        playout.trace?(String(format: "engine %.4f %d", Self.now(), frames))
        playout.deviceFrames = frames
        playout.outputLatency = engine.outputNode.presentationLatency + Double(frames) / 48000
        let out = Output(frames: frames, presentationLatency: engine.outputNode.presentationLatency,
                         outputLatency: engine.mainMixerNode.outputPresentationLatency)
        lock.withLock { granted = out }
        log("viewer: audio out, \(frames)-frame cycle, \(Int(playout.outputLatency * 1000)) ms to the ear")
    }

    public func stop() {
        lock.withLock { running = false }
        input.close()
        let finish = {
            if let observer = self.observer { NotificationCenter.default.removeObserver(observer) }
            self.engine.stop()
            self.device.restore()
        }
        if Thread.isMainThread { finish() } else { DispatchQueue.main.async(execute: finish) }
    }

    public func frames() -> Int {
        lock.withLock { packets }
    }

    public var stats: [String: Any]? { playout.stats().json }

    private var isRunning: Bool { lock.withLock { running } }

    private func readLoop() {
        let playout = self.playout
        let tick = { playout.tick(now: Self.now()) }
        // What came while the device started waited in the socket: taken for lateness, it raised the target to the
        // setup's 60 to 100 ms, and the ring was skipped down a few seconds later (a resync on every start).
        for frame in input.backlog() { handle(frame) }
        while isRunning, let frame = input.next(idle: tick, every: playout.config.tickSeconds) {
            handle(frame)
        }
    }

    private func handle(_ frame: AudioFrame) {
        if frame.isConfig {
            if let opus, opus.configure(head: frame.bytes) {
                playout.restart()
                log("viewer: opus, pre-skip \(opus.preSkip)")
            }
            return
        }
        if let opus, !opus.ready { return }
        let now = Self.now()
        // Copies of earlier frames first: one that fills a gap plays before this packet's own frame.
        for c in frame.copies {
            playout.pushCopy(seq: c.seq, pts: c.pts, packet: c.bytes, carrier: frame.seq, now: now)
        }
        playout.push(seq: frame.seq, pts: frame.pts, packet: frame.bytes, now: now)
        let n = lock.withLock { () -> Int in
            packets += 1
            return packets
        }
        if n % 2000 == 0 {
            let s = playout.stats()
            log(String(format: "viewer: %d %@ packets, %.1f/%.1f ms (p50/p99), target %.1f ms, plc %d (stretched %d), " +
                       "accelerated %d, underruns %d, late %d, dropped %d, repeated %d, resyncs %d, repaired %d",
                       n, pcm ? "PCM" : "opus", s.audioMsP50, s.audioMsP99, s.targetMs, s.plc, s.stretched,
                       s.accelerated, s.underruns, s.late, s.dropped, s.repeated, s.resyncs, s.repaired))
        }
    }

    /// Monotonic seconds.
    private static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
}

/// The output device's IO cycle for this process: as short as the device allows from 128 frames while Luch plays,
/// what it was before afterwards.
struct DeviceCycle {
    private var deviceID: AudioObjectID?
    private var before: UInt32?
    private(set) var frames: Int?
    static let wanted: UInt32 = 128

    mutating func shorten(_ unit: AudioUnit?) {
        guard let unit else { return }
        var id = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id,
                                   &size) == noErr, id != 0 else { return }
        if id != deviceID { restore() }
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSize,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var current: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &current) == noErr else { return }
        if deviceID != id { before = current }
        deviceID = id
        var range = AudioValueRange()
        var rangeAddress = address
        rangeAddress.mSelector = kAudioDevicePropertyBufferFrameSizeRange
        size = UInt32(MemoryLayout<AudioValueRange>.size)
        var wanted = Self.wanted
        if AudioObjectGetPropertyData(id, &rangeAddress, 0, nil, &size, &range) == noErr {
            wanted = UInt32(max(range.mMinimum, min(range.mMaximum, Double(wanted))))
        }
        if wanted < current {
            _ = AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &wanted)
        }
        size = UInt32(MemoryLayout<UInt32>.size)
        if AudioObjectGetPropertyData(id, &address, 0, nil, &size, &current) == noErr { frames = Int(current) }
    }

    mutating func restore() {
        guard let id = deviceID, var value = before else { return }
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSize,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        _ = AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
        deviceID = nil
        before = nil
    }
}

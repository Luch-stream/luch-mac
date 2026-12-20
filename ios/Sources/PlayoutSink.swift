// Sound on iOS: the packets go through LuchPlayout (order, concealment, a target from arrival, the sender's clock
// followed) and an AVAudioSourceNode pulls the sound out on the audio thread, which never takes a lock. OpusSink
// decodes Opus (a sender with no PCM: an Android or Linux one), PcmSink plays raw PCM.
// SPDX-License-Identifier: GPL-3.0-or-later
import AVFoundation
import LuchPlayout
import LuchProto
import LuchReceive
import OSLog

class PlayoutSink: AudioSink, @unchecked Sendable {
    /// The session's sound: from the sender only, whole frames, opened with the session's key.
    private let input: AudioInput
    private let opus: OpusCodec?
    private let playout: Playout
    private var engine: AVAudioEngine?
    private var observer: NSObjectProtocol?
    private let lock = NSLock()
    private var running = true
    private let rate: Int
    private var diagFrames = 0
    private var diagRender = 0
    private let audioLog = Logger(subsystem: "dev.luch.ios", category: "audio")

    init(input: AudioInput, opus: Bool, rate: Int = 48_000, frameMs: Double = 5) {
        self.input = input
        self.rate = rate
        var config = Playout.Config()
        config.rate = rate
        config.frameMs = Int(frameMs.rounded())
        // The phone sends 1024-frame buffers in bursts and the Wi-Fi to the simulator has 40-90 ms tails; the
        // default 30 ms network cap left the ring dry. Cover it (the sound can be up to ~100 ms behind the picture).
        config.maxWaitSeconds = 0.1
        if opus {
            let codec = OpusCodec()
            self.opus = codec
            playout = Playout(codec: codec, config: config)
        } else {
            self.opus = nil
            playout = Playout(codec: PcmCodec(), config: config)
        }
    }

    var stats: [String: Any]? { playout.stats().json }

    func start() {
        // The engine must be built on the main thread; a background thread kills the process.
        if Thread.isMainThread { setup() } else { DispatchQueue.main.sync { self.setup() } }
        // At user-interactive priority: this thread conceals what is due before the device asks, and woken late it
        // looks to the playout like a packet the network made late.
        let reader = Thread { [weak self] in self?.readLoop() }
        reader.qualityOfService = .userInteractive
        reader.name = "luch.audio.read"
        reader.start()
    }

    private func setup() {
        NSLog("Luch audio engine rate=%d frameMs=%d", rate, playout.config.frameMs)
        // Without a session the engine has no proper output route, and the sound arrives as clicks.
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        // The simulator's 5 ms buffer at 44.1/48 kHz starved the source callback; 96 kHz output worked. Give the
        // output a real buffer instead of relying on the host's minimum.
        try? session.setPreferredIOBufferDuration(0.02)
        try? session.setActive(true)
        audioLog.error("audio io requestedRate=\(self.rate, privacy: .public) sessionRate=\(session.sampleRate, privacy: .public) ioBuffer=\(session.ioBufferDuration, privacy: .public)")
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2) else { return }
        let engine = AVAudioEngine()
        let playout = self.playout
        let source = AVAudioSourceNode(format: format) { [weak self] _, _, frameCount, list -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            guard let left = buffers.first?.mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            let right = buffers.count > 1 ? buffers[1].mData?.assumingMemoryBound(to: Float.self) : nil
            playout.render(frames: Int(frameCount), left: left, right: right)
            self?.logEngineOutput(left: left, right: right, frames: Int(frameCount))
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        self.engine = engine
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            // A new route (headphones, AirPlay) stopped the engine: on again.
            MainActor.assumeIsolated { self?.run() }
        }
        run()
    }

    private func run() {
        guard lock.withLock({ running }), let engine else { return }
        do {
            try engine.start()
            NSLog("Luch audio engine started")
        } catch {
            NSLog("Luch audio engine failed: %@", error.localizedDescription)
            return
        }
        let session = AVAudioSession.sharedInstance()
        playout.deviceFrames = max(64, Int((session.ioBufferDuration * Double(rate)).rounded()))
        playout.outputLatency = session.outputLatency + session.ioBufferDuration
    }

    func stop() {
        lock.withLock { running = false }
        input.close()
        DispatchQueue.main.async {
            if let observer = self.observer { NotificationCenter.default.removeObserver(observer) }
            self.engine?.stop()
        }
    }

    private func readLoop() {
        let playout = self.playout
        let tick = { playout.tick(now: Double(DispatchTime.now().uptimeNanoseconds) / 1e9) }
        // What came while the engine started waited in the socket: taken for lateness, it raised the target, and
        // the ring was skipped down a few seconds later. Only the config and the newest frame of it are played.
        for frame in input.backlog() { handle(frame) }
        while lock.withLock({ running }), let frame = input.next(idle: tick, every: playout.config.tickSeconds) {
            handle(frame)
        }
    }

    private func logEngineOutput(left: UnsafeMutablePointer<Float>,
                                 right: UnsafeMutablePointer<Float>?, frames: Int) {
        diagRender += 1
        guard diagRender <= 5 || diagRender % 400 == 0 else { return }
        var sum = 0.0
        for i in 0..<frames {
            let l = Double(left[i])
            sum += l * l
            if let right {
                let r = Double(right[i])
                sum += r * r
            }
        }
        let rms = sqrt(sum / Double(frames * 2))
        print("Luch engine out n=\(diagRender) rms=\(rms) \(playout.debugState)")
    }

    private func handle(_ frame: AudioFrame) {
        if frame.isConfig {
            // A new OpusCodec is already attached to this Playout; restarting here cleared jitter/waiting
            // and made every following Opus packet look late, so the sound never started.
            if let opus { _ = opus.configure(head: frame.bytes) }
            NSLog("Luch audio config bytes=%lu ready=%d", frame.bytes.count, opus?.ready == true ? 1 : 0)
            return
        }
        if let opus, !opus.ready { return }
        diagFrames += 1
        if diagFrames <= 5 {
            NSLog("Luch audio frame n=%d seq=%u pts=%u bytes=%lu", diagFrames, frame.seq, frame.pts, frame.bytes.count)
        }
        if diagFrames % 200 == 0 {
            NSLog("Luch audio stats %@", String(describing: playout.stats().json))
        }
        let now = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
        // Copies of earlier frames first: one that fills a gap plays before this packet's own frame.
        for c in frame.copies {
            playout.pushCopy(seq: c.seq, pts: c.pts, packet: c.bytes, carrier: frame.seq, now: now)
        }
        playout.push(seq: frame.seq, pts: frame.pts, packet: frame.bytes, now: now)
    }
}

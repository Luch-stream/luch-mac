// Audio on iOS: raw PCM from the sender, pulled by the audio thread through a ring buffer, so the
// sound never depends on how evenly the packets happened to arrive.
// SPDX-License-Identifier: GPL-3.0-or-later
import AVFoundation
import Darwin
import LuchProto
import LuchReceive

final class PcmSink: AudioSink, @unchecked Sendable {
    /// The session's sound: from the sender only, whole frames, opened with the session's key.
    private let input: AudioInput
    private let sampleRate = 48_000.0
    private let channels = 2
    private var engine: AVAudioEngine?
    private var source: AVAudioSourceNode?
    private var running = true

    private let lock = NSLock()
    private var ring: [Float] = []
    private var readIndex = 0
    private var underruns = 0
    private var played = 0
    private var appended = 0

    /// Counters for the on-screen status line: what arrived, what was rendered, what was missing.
    var counters: (appended: Int, played: Int, underruns: Int, queued: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (appended, played, underruns, (ring.count - readIndex) / 2)
    }

    /// Height of the ring: enough to ride out Wi-Fi jitter without adding a visible delay.
    /// The buffer grows when the network stutters and shrinks back afterwards, like the Android
    /// receiver does: a fixed buffer is either too small for a bad Wi-Fi or too slow for a good one.
    private var targetMs = 50
    private var ringLimit: Int { 48_000 * 2 * targetMs / 1000 }
    private var cleanSeconds = 0
    private var lastUnderrunAt = Date.distantPast
    private var started = false

    init(input: AudioInput) {
        self.input = input
        ring.reserveCapacity(ringLimit * 2)
    }

    func start() {
        // The engine must be built on the main thread; a background thread kills the process.
        let setup = {
            // Without a session the engine has no proper output route, and the sound arrives as clicks.
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try? session.setPreferredIOBufferDuration(0.005)
            try? session.setActive(true)
            guard let format = AVAudioFormat(standardFormatWithSampleRate: self.sampleRate, channels: 2)
            else { return }
            let engine = AVAudioEngine()
            let source = AVAudioSourceNode { [weak self] _, _, frameCount, audioBufferList -> OSStatus in
                guard let self else { return noErr }
                let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
                self.lock.lock()
                var missing = false
                for frame in 0..<Int(frameCount) {
                    let left: Float
                    let right: Float
                    if self.readIndex + 1 < self.ring.count {
                        left = self.ring[self.readIndex]
                        right = self.ring[self.readIndex + 1]
                        self.readIndex += 2
                    } else {
                        left = 0
                        right = 0
                        missing = true
                    }
                    self.played += 1
                    for (channel, buffer) in buffers.enumerated() {
                        guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                        data[frame] = channel == 0 ? left : right
                    }
                }
                // Reclaim what has been played.
                if self.readIndex > 8192 {
                    self.ring.removeFirst(self.readIndex)
                    self.readIndex = 0
                }
                if missing { self.noteUnderrun() }
                self.lock.unlock()
                return noErr
            }
            engine.attach(source)
            engine.connect(source, to: engine.mainMixerNode, format: format)
            self.engine = engine
            self.source = source
        }
        if Thread.isMainThread { setup() } else { DispatchQueue.main.sync(execute: setup) }
        Thread.detachNewThread { [weak self] in self?.readLoop() }
    }

    func stop() {
        running = false
        input.close()
        DispatchQueue.main.async {
            self.source.map { self.engine?.detach($0) }
            self.engine?.stop()
        }
    }

    /// A PCM frame is bigger than one datagram: AudioInput joins the shards before anything is played.
    private func readLoop() {
        while running, let frame = input.next() {
            append(frame.bytes)
        }
    }

    private func noteUnderrun() {
        underruns += 1
        lastUnderrunAt = Date()
        if targetMs < 200 { targetMs = min(200, targetMs + 20) }
        cleanSeconds = 0
    }

    /// Starts the engine on the first audible frame, the way the Android receiver starts its track.
    private func startIfNeeded(peak: Float) {
        guard !started, peak > 0.002, let engine else { return }
        started = true
        let go = {
            do {
                try engine.start()
            } catch {
                NSLog("Luch PCM: engine failed: %@", error.localizedDescription)
            }
        }
        if Thread.isMainThread { go() } else { DispatchQueue.main.async(execute: go) }
    }

    private func append(_ int16: [UInt8]) {
        let frames = int16.count / 4
        guard frames > 0 else { return }
        lock.lock()
        appended += frames
        var peak: Float = 0
        for index in 0..<frames {
            let left = Int16(bitPattern: UInt16(int16[index * 4]) | UInt16(int16[index * 4 + 1]) << 8)
            let right = Int16(bitPattern: UInt16(int16[index * 4 + 2]) | UInt16(int16[index * 4 + 3]) << 8)
            let l = Float(left) / 32768.0
            let r = Float(right) / 32768.0
            peak = max(peak, max(abs(l), abs(r)))
            ring.append(l)
            ring.append(r)
        }
        // A lagging ring would turn into delay, so the oldest samples go first.
        if ring.count - readIndex > ringLimit {
            noteUnderrun()
            readIndex = max(0, ring.count - ringLimit)
        } else if Date().timeIntervalSince(lastUnderrunAt) > 5, targetMs > 50 {
            // A clean run for five seconds: give the latency back.
            targetMs = max(50, targetMs - 10)
            lastUnderrunAt = Date()
        }
        lock.unlock()
        if peak > 0.002 { startIfNeeded(peak: peak) }
    }
}

// This Mac's own speakers in step with a group (PROTOCOL.md 4k): a Core Audio process tap on the default output's
// first stream takes every other process's sound there and mutes it while it is read (macOS 14.2+, "System Audio
// Recording"), and a private aggregate device of that tap and the same output plays it back through a delay line, so
// that what was captured at host time t reaches the air at t + the group's D + this output's correction. Luch's own
// process is left out of the tap: the delayed sound, a calibration's sweeps and Receive on This Mac play as they are.
// ScreenCaptureKit hears the tapped processes as before (measured: the same level with and without the tap), so what
// is sent to the receivers does not change; the tap's buffers are stamped 0.7–1.7 ms after ScreenCaptureKit's pts
// for the same sound, which is left to the calibration. While the tap is read, a process that plays elsewhere than
// the default output is not touched. Once the reading stops (stop(), the app quits or crashes), macOS unmutes.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreAudio
import Foundation
import LuchProto

/// A delay line on one device's sample clock: frames are written at the sample time they were captured and read back
/// from where the caller asks, with a small difference made up one frame at a time and a big one (a new D, a start)
/// as a jump that fades in. Not thread-safe: the device's IO thread alone writes and reads it.
public final class DelayLine {
    public let channels: Int
    public let capacity: Int
    /// A wanted position further than this from where reading goes on is jumped to.
    public let jumpFrames: Int64
    public let fadeFrames: Int
    private let ring: UnsafeMutablePointer<Float>
    private var validFrom: Int64 = 0
    private var writtenTo: Int64?
    private var readAt: Int64?
    private var fade = 0
    /// Frames read that were not captured (yet, or any more): played as silence.
    public private(set) var starved = 0
    public private(set) var jumps = 0

    public init(channels: Int, rate: Double, seconds: Double = 6) {
        self.channels = max(1, channels)
        capacity = max(1024, Int(rate * seconds))
        jumpFrames = Int64(rate * 0.010)
        fadeFrames = max(1, Int(rate * 0.003))
        ring = .allocate(capacity: capacity * self.channels)
        ring.initialize(repeating: 0, count: capacity * self.channels)
    }

    deinit { ring.deallocate() }

    private func slot(_ frame: Int64) -> Int {
        let c = Int64(capacity)
        return Int(((frame % c) + c) % c) * channels
    }

    /// The newest frame written, plus one; nil before the first write.
    public var end: Int64? { writtenTo }

    /// Writes `frames` interleaved frames captured from sample time `at` on. A gap is silence; a time far from the last
    /// write starts the line anew.
    public func write(_ source: UnsafePointer<Float>, frames: Int, at: Int64) {
        guard frames > 0 else { return }
        let fresh: Bool
        if let w = writtenTo, at >= w - Int64(capacity), at <= w + Int64(capacity) {
            fresh = false
            if at > w {
                for f in w..<at { (ring + slot(f)).update(repeating: 0, count: channels) }
            }
        } else {
            fresh = true
            validFrom = at
        }
        for f in 0..<frames { (ring + slot(at + Int64(f))).update(from: source + f * channels, count: channels) }
        writtenTo = fresh ? at + Int64(frames) : max(writtenTo ?? 0, at + Int64(frames))
    }

    /// Reads `frames` interleaved frames into `out`, from about `wanted` (a fractional sample time); returns the
    /// sample time of the first frame read.
    @discardableResult
    public func read(frames: Int, wanted: Double, into out: UnsafeMutablePointer<Float>) -> Int64 {
        let want = Int64(wanted.rounded())
        var start: Int64
        if let r = readAt, abs(want - r) <= jumpFrames {
            // The two clocks agree to a few parts per million: a frame now and then, made up where it is wanted.
            start = r
            if want - r >= 2 { start += 1 } else if want - r <= -2 { start -= 1 }
        } else {
            if readAt != nil { jumps += 1 }
            start = want
            fade = fadeFrames
        }
        let hi = writtenTo ?? Int64.min
        let lo = max(validFrom, hi == Int64.min ? Int64.max : hi - Int64(capacity))
        for f in 0..<frames {
            let at = start + Int64(f)
            let dst = out + f * channels
            guard at >= lo, at < hi else {
                dst.update(repeating: 0, count: channels)
                starved += 1
                continue
            }
            dst.update(from: ring + slot(at), count: channels)
            if fade > 0 {
                let g = 1 - Float(fade) / Float(fadeFrames)
                for c in 0..<channels { dst[c] *= g }
                fade -= 1
            }
        }
        readAt = start + Int64(frames)
        return start
    }

    /// Starts again: nothing written, nothing read.
    public func reset() {
        writtenTo = nil
        readAt = nil
        validFrom = 0
    }
}

/// Sweeps put into the delayed sound at given capture times (a calibration's probe), as a receiver puts them into its
/// own: they replace the sound, crossfaded over their own fades, and each one's first sample is timed as it is played.
final class SweepJob {
    let sweep: [Float]
    let starts: [Double]
    var played: [Double]
    var late = false
    private var finished = false
    private let done: ([Double]?) -> Void

    init(sweep: [Float], startsHost: [Double], done: @escaping ([Double]?) -> Void) {
        self.sweep = sweep
        starts = startsHost
        played = startsHost.map { _ in .nan }
        self.done = done
    }

    /// Over one cycle's frames read from sample time `start`; `frame(host)` maps a capture time to its sample time and
    /// `air(f)` tells when frame f of the cycle reaches the air. True once all were played (and `done` was called).
    func overlay(_ out: UnsafeMutablePointer<Float>, frames: Int, channels: Int, start: Int64,
                 frame: (Double) -> Int64, air: (Int) -> Double) -> Bool {
        guard !finished else { return true }
        let len = Int64(sweep.count)
        let fadeLen = max(1.0, Double(min(sweep.count / 4, 240)))
        var allPlayed = true
        for (i, host) in starts.enumerated() {
            let s = frame(host)
            if played[i].isNaN {
                if start > s {
                    late = true
                } else if s < start + Int64(frames) {
                    played[i] = air(Int(s - start))
                }
            }
            let from = max(start, s), to = min(start + Int64(frames), s + len)
            if from < to {
                for at in from..<to {
                    let k = Int(at - s)
                    // The sweep's own 5 ms fades carry the crossfade: full where it is loud.
                    let w = Float(min(1, Double(min(k, sweep.count - 1 - k)) / fadeLen))
                    let dst = out + Int(at - start) * channels
                    for c in 0..<channels { dst[c] = w * sweep[k] + (1 - w) * dst[c] }
                }
            }
            if played[i].isNaN || start + Int64(frames) < s + len { allPlayed = false }
        }
        if late || allPlayed {
            finished = true
            let result = late ? nil : played
            DispatchQueue.global(qos: .userInitiated).async { [done] in done(result) }
        }
        return finished
    }
}

public final class TappedOutput {
    /// The output played to, as Core Audio names it.
    public struct Device: Equatable {
        public let uid: String
        public let name: String
        /// builtin, bluetooth, usb, hdmi, airplay, other.
        public let route: String
        /// From the time Core Audio says a frame is played to the air: the device's and its stream's latency.
        public let latency: Double
        public let rate: Double
    }

    public enum Failure: Error, LocalizedError {
        case unsupported, noOutput, ownProcess, tap(OSStatus), aggregate(OSStatus), io(OSStatus)

        public var errorDescription: String? {
            switch self {
            case .unsupported: return "this needs macOS 14.2 or newer"
            case .noOutput: return "no sound output"
            case .ownProcess: return "Core Audio does not know this app yet"
            case .tap(let s): return "macOS gave no tap of the sound (\(s))"
            case .aggregate(let s): return "the output could not be opened (\(s))"
            case .io(let s): return "the output would not start (\(s))"
            }
        }
    }

    public static var supported: Bool {
        if #available(macOS 14.2, *) { return true }
        return false
    }

    /// The output changed (the default output was switched); called on a queue of its own.
    public var onDevice: ((Device) -> Void)?
    /// It stopped by itself: the new output could not be opened.
    public var onFailure: ((String) -> Void)?

    private let queue = DispatchQueue(label: "luch.thismac.output")
    private let core = Core()
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?
    private var listener: AudioObjectPropertyListenerBlock?
    private var running = false

    public init() {}

    deinit { stopNow() }

    /// The output played to now; nil when not playing.
    public var device: Device? { core.locked { $0.device } }

    /// Capture to the air, in seconds: the group's D plus the correction. Applied from the next cycle on.
    public func setDelay(_ seconds: Double) { core.locked { $0.delay = max(0, seconds) } }

    /// The least delay this output can play at: its cycle plus its latency, the largest in the last second or so.
    public var needSeconds: Double? { core.locked { $0.needShown } }

    /// The loudest tapped sample since the start: exactly 0 means macOS hands over silence (no permission).
    public var tapPeak: Float { core.locked { $0.peak } }

    /// Frames played as silence for want of sound since the start, and how often the line jumped.
    public var counters: (starved: Int, jumps: Int) { core.locked { ($0.line?.starved ?? 0, $0.line?.jumps ?? 0) } }

    /// Plays `sweep` (mono, at the device's rate) at each capture time in `startsHost`; `done` gets when each one's
    /// first sample reached the air (host seconds), or nil when it came too late to play.
    public func play(sweep: [Float], startsHost: [Double], done: @escaping ([Double]?) -> Void) {
        let job = SweepJob(sweep: sweep, startsHost: startsHost, done: done)
        core.locked { $0.job = job }
    }

    /// Taps the default output's first stream and plays it back delayed. Throws (and leaves the sound as it was) when
    /// macOS is too old or the tap or the output cannot be made.
    public func start() throws {
        guard #available(macOS 14.2, *) else { throw Failure.unsupported }
        try queue.sync {
            guard !running else { return }
            try open()
            running = true
            watchDefaultOutput()
        }
    }

    public func stop() {
        queue.sync { stopNow() }
    }

    private func stopNow() {
        if let listener {
            var a = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, queue, listener)
            self.listener = nil
        }
        close()
        running = false
    }

    // MARK: - Core Audio

    @available(macOS 14.2, *)
    private func open() throws {
        let out: AudioObjectID = Self.get(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
                                          AudioObjectID(kAudioObjectUnknown))
        guard out != kAudioObjectUnknown, let uid = Self.string(out, kAudioDevicePropertyDeviceUID) else {
            throw Failure.noOutput
        }
        var pid = getpid()
        let me: AudioObjectID = Self.get(AudioObjectID(kAudioObjectSystemObject),
                                         kAudioHardwarePropertyTranslatePIDToProcessObject,
                                         AudioObjectID(kAudioObjectUnknown), qualifier: &pid)
        // Without its own process left out, the tap would take this app's delayed sound back in: never.
        guard me != kAudioObjectUnknown else { throw Failure.ownProcess }

        let description = CATapDescription(excludingProcesses: [me], deviceUID: uid, stream: 0)
        description.name = "Luch in step"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        var tap = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(description, &tap)
        guard status == noErr, tap != kAudioObjectUnknown else { throw Failure.tap(status) }
        self.tap = tap

        let settings: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Luch in step",
            kAudioAggregateDeviceUIDKey: "luch.instep." + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: description.uuid.uuidString]],
        ]
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        status = AudioHardwareCreateAggregateDevice(settings as CFDictionary, &aggregate)
        guard status == noErr, aggregate != kAudioObjectUnknown else {
            close()
            throw Failure.aggregate(status)
        }
        self.aggregate = aggregate

        var format = AudioStreamBasicDescription()
        format = Self.get(tap, kAudioTapPropertyFormat, format)
        let rate: Float64 = Self.get(aggregate, kAudioDevicePropertyNominalSampleRate, Float64(0))
        let deviceRate: Float64 = Self.get(out, kAudioDevicePropertyNominalSampleRate, Float64(48_000))
        let device = Device(uid: uid, name: Self.string(out, kAudioObjectPropertyName) ?? "Output",
                            route: Self.route(out), latency: Self.outputLatency(out, rate: deviceRate),
                            rate: rate > 0 ? rate : deviceRate)
        let channels = max(1, Int(format.mChannelsPerFrame))
        core.locked { c in
            c.device = device
            c.line = DelayLine(channels: channels, rate: device.rate)
            c.peak = 0
            c.needNow = 0
            c.needShown = nil
            c.cycles = 0
        }
        let core = self.core
        var proc: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, nil) { _, input, inTime, output, outTime in
            core.cycle(input, inTime, output, outTime)
        }
        guard status == noErr, let proc else {
            close()
            throw Failure.io(status)
        }
        self.proc = proc
        status = AudioDeviceStart(aggregate, proc)
        guard status == noErr else {
            close()
            throw Failure.io(status)
        }
        log(String(format: "this mac: in step on %@ (%@, %.0f Hz, %d ch, latency %.1f ms)", device.name, device.route,
                   device.rate, channels, device.latency * 1000))
    }

    private func close() {
        if aggregate != kAudioObjectUnknown, let proc {
            AudioDeviceStop(aggregate, proc)
            AudioDeviceDestroyIOProcID(aggregate, proc)
        }
        proc = nil
        if aggregate != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregate) }
        aggregate = AudioObjectID(kAudioObjectUnknown)
        if tap != kAudioObjectUnknown, #available(macOS 14.2, *) { AudioHardwareDestroyProcessTap(tap) }
        tap = AudioObjectID(kAudioObjectUnknown)
        core.locked { c in
            c.device = nil
            c.line = nil
            c.job = nil
        }
    }

    /// A new default output: the tap and the output follow it.
    private func watchDefaultOutput() {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.running, #available(macOS 14.2, *) else { return }
            self.close()
            do {
                try self.open()
                if let d = self.device { self.onDevice?(d) }
            } catch {
                self.running = false
                log("this mac: the new output: \(error.localizedDescription)")
                self.onFailure?(error.localizedDescription)
            }
        }
        var a = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, queue, block) == noErr {
            listener = block
        }
    }

    // MARK: - properties

    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func get<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ fallback: T,
                       scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> T {
        var a = address(selector, scope)
        var value = fallback
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(object, &a, 0, nil, &size, &value) == noErr ? value : fallback
    }

    static func get<T, Q>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ fallback: T,
                          qualifier: inout Q) -> T {
        var a = address(selector)
        var value = fallback
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafePointer(to: &qualifier) {
            AudioObjectGetPropertyData(object, &a, UInt32(MemoryLayout<Q>.size), $0, &size, &value)
        }
        return status == noErr ? value : fallback
    }

    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var a = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    /// The device's and its first output stream's latency: what lies between the time an IO cycle's output is stamped
    /// with and the air. The safety offset is already inside that stamp.
    static func outputLatency(_ device: AudioObjectID, rate: Double) -> Double {
        guard rate > 0 else { return 0 }
        let latency: UInt32 = get(device, kAudioDevicePropertyLatency, 0, scope: kAudioObjectPropertyScopeOutput)
        var a = address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        AudioObjectGetPropertyDataSize(device, &a, 0, nil, &size)
        var streams = [AudioStreamID](repeating: 0, count: Int(size) / MemoryLayout<AudioStreamID>.size)
        if !streams.isEmpty { AudioObjectGetPropertyData(device, &a, 0, nil, &size, &streams) }
        let stream: UInt32 = streams.first.map { get($0, kAudioStreamPropertyLatency, UInt32(0)) } ?? 0
        return Double(latency + stream) / rate
    }

    static func route(_ device: AudioObjectID) -> String {
        let t: UInt32 = get(device, kAudioDevicePropertyTransportType, UInt32(0))
        switch t {
        case kAudioDeviceTransportTypeBuiltIn: return "builtin"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "bluetooth"
        case kAudioDeviceTransportTypeUSB: return "usb"
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: return "hdmi"
        case kAudioDeviceTransportTypeAirPlay: return "airplay"
        default: return "other"
        }
    }
}

/// What the IO thread and the others share, under one lock held for a few assignments at a time.
private final class Core {
    private let lock = NSLock()
    var device: TappedOutput.Device?
    var line: DelayLine?
    var delay = 0.15
    var job: SweepJob?
    var peak: Float = 0
    var needNow = 0.0
    var needShown: Double?
    var cycles = 0
    private let scratch = UnsafeMutablePointer<Float>.allocate(capacity: 16_384 * 8)

    deinit { scratch.deallocate() }

    func locked<T>(_ run: (Core) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return run(self)
    }

    private static func seconds(_ host: UInt64) -> Double { Double(AudioConvertHostTimeToNanos(host)) / 1e9 }

    /// One IO cycle of the aggregate device: the tap's frames into the line, the line's frames out.
    func cycle(_ input: UnsafePointer<AudioBufferList>, _ inTime: UnsafePointer<AudioTimeStamp>,
               _ output: UnsafeMutablePointer<AudioBufferList>, _ outTime: UnsafePointer<AudioTimeStamp>) {
        let outs = UnsafeMutableAudioBufferListPointer(output)
        for b in outs { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
        lock.lock()
        defer { lock.unlock() }
        guard let line, let device else { return }
        let valid: AudioTimeStampFlags = [.sampleTimeValid, .hostTimeValid]
        guard inTime.pointee.mFlags.contains(valid), outTime.pointee.mFlags.contains(valid) else { return }
        let sIn = Int64(inTime.pointee.mSampleTime)
        let tIn = Self.seconds(inTime.pointee.mHostTime)
        let tOut = Self.seconds(outTime.pointee.mHostTime)

        // The tap is the aggregate's last input stream (after any inputs of the output device itself).
        let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        if let b = ins.last, let d = b.mData, Int(b.mNumberChannels) == line.channels {
            let n = Int(b.mDataByteSize) / (4 * line.channels)
            let p = d.assumingMemoryBound(to: Float.self)
            if peak == 0 {
                for i in 0..<(n * line.channels) where p[i] != 0 {
                    peak = max(peak, abs(p[i]))
                }
            }
            line.write(p, frames: n, at: sIn)
        }

        guard let first = outs.first, let d = first.mData, first.mNumberChannels > 0 else { return }
        let ch = Int(first.mNumberChannels)
        let frames = min(Int(first.mDataByteSize) / (4 * ch), 16_384)
        let rate = device.rate
        let frame = { (host: Double) -> Int64 in sIn + Int64(((host - tIn) * rate).rounded()) }
        let wanted = Double(sIn) + (tOut + device.latency - delay - tIn) * rate
        let start = line.read(frames: frames, wanted: wanted, into: scratch)
        if let job, job.overlay(scratch, frames: frames, channels: line.channels, start: start, frame: frame,
                                air: { tOut + Double($0) / rate + device.latency }) {
            self.job = nil
        }
        let out = d.assumingMemoryBound(to: Float.self)
        let shared = min(ch, line.channels)
        for f in 0..<frames {
            for c in 0..<shared { out[f * ch + c] = scratch[f * line.channels + c] }
        }

        // The least delay: the newest frame captured is due at the air no sooner than this cycle's output.
        needNow = max(needNow, tOut - tIn + device.latency)
        cycles += 1
        if Double(cycles) * Double(frames) >= rate {
            needShown = needNow
            needNow = 0
            cycles = 0
        }
    }
}

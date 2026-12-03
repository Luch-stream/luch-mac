// A receiver with no window for a sound check on real hardware: the Mac's own receiver path (Receiver, AudioInput,
// LuchPlayout, AVAudioSourceNode) into the real output device, with what the playout plays recorded on the way and
// its numbers written once a second. A sender (`luch mirror --synthetic --tone 997`) sends to it by address.
//
//   LuchSoundCheck --port N --seconds N --wav out.wav [--stats out.jsonl] [--trace out.txt]
//
// The WAV is the left channel as it goes to the device, 32-bit float at 48 kHz; RecordedToneTests reads it with the
// playout tests' discontinuity detector and THD+N. The trace is the playout's every decision, one line each (Playout.trace),
// kept in memory and written at the end. Nothing here mutes the Mac: whoever runs it does.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreAudio
import CoreMedia
import Darwin
import Foundation
import LuchAudio
import LuchProto
import LuchReceive

struct Options {
    var port: UInt16 = 0
    var seconds = 60.0
    var wav = "soundcheck.wav"
    var stats: String?
    var trace: String?
}

func parse() -> Options {
    var o = Options()
    var args = Array(CommandLine.arguments.dropFirst())
    while !args.isEmpty {
        let flag = args.removeFirst()
        let value = args.isEmpty ? "" : args.removeFirst()
        switch flag {
        case "--port": o.port = UInt16(value) ?? 0
        case "--seconds": o.seconds = Double(value) ?? o.seconds
        case "--wav": o.wav = value
        case "--stats": o.stats = value
        case "--trace": o.trace = value
        default:
            FileHandle.standardError.write(Data("usage: LuchSoundCheck --port N --seconds N --wav F [--stats F] [--trace F]\n".utf8))
            exit(2)
        }
    }
    return o
}

/// The picture is decoded and dropped: the check is about the sound.
final class NullSink: VideoSink, @unchecked Sendable {
    func enqueue(_ sample: CMSampleBuffer) {}
    func flush() {}
}

/// Preallocated mono samples, written on the audio thread only (no lock, no allocation), read once it has stopped.
final class Recorder: @unchecked Sendable {
    let capacity: Int
    private let samples: UnsafeMutablePointer<Float>
    private(set) var count = 0
    var recording = true

    init(seconds: Double) {
        capacity = Int(seconds * 48_000)
        samples = .allocate(capacity: capacity)
    }

    func append(_ x: UnsafePointer<Float>, _ n: Int) {
        guard recording else { return }
        let take = min(n, capacity - count)
        guard take > 0 else { return }
        (samples + count).update(from: x, count: take)
        count += take
    }

    /// 32-bit float, mono, 48 kHz.
    func write(to path: String) throws {
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        let bytes = UInt32(count * 4)
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + bytes); d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(3); u16(1); u32(48_000); u32(48_000 * 4); u16(4); u16(32)
        d.append(contentsOf: Array("data".utf8)); u32(bytes)
        d.append(UnsafeBufferPointer(start: samples, count: count))
        try d.write(to: URL(fileURLWithPath: path))
    }
}

/// The default output device as Core Audio describes it, for the report.
func deviceInfo() -> [String: Any] {
    func get<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope,
                _ value: inout T) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr
    }
    var id = AudioObjectID(0)
    guard get(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
              kAudioObjectPropertyScopeGlobal, &id) else { return [:] }
    var out: [String: Any] = [:]
    var name: Unmanaged<CFString>?
    if get(id, kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, &name), let name {
        out["device"] = name.takeRetainedValue() as String
    }
    var rate = 0.0
    if get(id, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, &rate) { out["rate"] = rate }
    var u: UInt32 = 0
    if get(id, kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal, &u) { out["io_frames"] = u }
    if get(id, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput, &u) { out["device_latency_frames"] = u }
    if get(id, kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeOutput, &u) { out["safety_frames"] = u }
    var transport: UInt32 = 0
    if get(id, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal, &transport) {
        out["transport"] = String(bytes: withUnsafeBytes(of: transport.bigEndian) { Array($0) }, encoding: .ascii)
    }
    return out
}

final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// The playout's trace lines (each with its own time), in memory until the end.
final class TraceLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    init() { lines.reserveCapacity(200_000) }

    func append(_ line: String) { lock.withLock { lines.append(line) } }

    var text: String { lock.withLock { lines.joined(separator: "\n") + "\n" } }
}

func cpuSeconds() -> Double {
    var r = rusage()
    getrusage(RUSAGE_SELF, &r)
    return Double(r.ru_utime.tv_sec + r.ru_stime.tv_sec) + Double(r.ru_utime.tv_usec + r.ru_stime.tv_usec) / 1e6
}

let options = parse()
// A few seconds more than asked: the start and the end are trimmed by the analysis.
let recorder = Recorder(seconds: options.seconds + 30)
let current = Locked<AudioSession?>(nil)
let traced = TraceLines()
let receiver = Receiver(name: "Sound Check", sink: NullSink(), audioCodecs: ["audio/opus", "audio/pcm"],
                        port: options.port, announce: false, id: UUID().uuidString)
receiver.makeAudio = { [weak receiver] input in
    let session = AudioSession(input: input, codec: receiver?.audioCodec)
    session.tap = { x, n in recorder.append(x, n) }
    if options.trace != nil { session.trace = { line in traced.append(line) } }
    current.value = session
    return session
}
do {
    try receiver.start()
} catch {
    FileHandle.standardError.write(Data("could not listen: \(error)\n".utf8))
    exit(1)
}
log("soundcheck: control port \(receiver.port), \(options.seconds) s, WAV \(options.wav)")

let statsFile = options.stats.flatMap { path -> FileHandle? in
    FileManager.default.createFile(atPath: path, contents: nil)
    return FileHandle(forWritingAtPath: path)
}
let started = Date()
var lastCPU = cpuSeconds()
var lastTime = started
var askedDevice = false
let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "soundcheck.stats"))
timer.schedule(deadline: .now() + 1, repeating: 1)
timer.setEventHandler {
    let now = Date()
    let cpu = cpuSeconds()
    var line: [String: Any] = ["t": (now.timeIntervalSince(started) * 10).rounded() / 10,
                               "cpu_pct": ((cpu - lastCPU) / now.timeIntervalSince(lastTime) * 1000).rounded() / 10,
                               "codec": receiver.audioCodec ?? "-"]
    lastCPU = cpu
    lastTime = now
    if let session = current.value {
        line["audio"] = session.stats ?? [:]
        if let o = session.output {
            line["output"] = ["frames": o.frames, "presentation_ms": o.presentationLatency * 1000,
                              "output_ms": o.outputLatency * 1000]
        }
    }
    // Core Audio is asked once a session plays and once at the end, not every second: its queries are not free.
    if line["audio"] != nil, !askedDevice || now.timeIntervalSince(started) >= options.seconds {
        askedDevice = true
        line["device"] = deviceInfo()
    }
    line["recorded_s"] = Double(recorder.count) / 48_000
    if let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) {
        statsFile?.write(data + Data("\n".utf8))
    }
    guard now.timeIntervalSince(started) >= options.seconds else { return }
    timer.cancel()
    recorder.recording = false
    DispatchQueue.main.async {
        receiver.stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            do {
                try recorder.write(to: options.wav)
                log("soundcheck: wrote \(Double(recorder.count) / 48_000) s to \(options.wav)")
                if let path = options.trace {
                    try traced.text.write(toFile: path, atomically: true, encoding: .utf8)
                }
            } catch {
                log("soundcheck: could not write the WAV: \(error)")
            }
            exit(0)
        }
    }
}
timer.resume()
// AVAudioEngine and the welcome want the main thread: a run loop keeps it, where dispatchMain would let it go.
CFRunLoopRun()

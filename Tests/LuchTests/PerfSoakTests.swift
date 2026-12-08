// A soak on demand: a paired, sealed Mac sender -> Mac receiver session on loopback, long or started and stopped many
// times, with this process's footprint, threads, fds and sockets written as it goes. Skipped unless LUCH_SOAK_OUT
// names the file to write; LUCH_SOAK_SECONDS, _EVERY, _CYCLES, _HOLD, _FPS, _W, _H, _AUDIO=0 and _PAUSE tune it.
//   LUCH_SOAK_OUT=/tmp/soak.txt LUCH_SOAK_CYCLES=20 swift test --filter PerfSoakTests/testStartStop
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
import Darwin
import Foundation
import LuchAudio
import LuchEngine
@testable import LuchNet
import LuchPlayout
import LuchProto
@testable import LuchReceive
@testable import LuchReceiveUI
import XCTest

/// The playout pulled by a timer instead of the speaker: the same work as AudioSession, no sound.
private final class SilentAudio: AudioSink, @unchecked Sendable {
    private let input: AudioInput
    private let opus = OpusCodec()
    private let playout: Playout
    private let lock = NSLock()
    private var running = true
    private var timer: DispatchSourceTimer?
    private let left = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
    private let right = UnsafeMutablePointer<Float>.allocate(capacity: 4096)

    init(input: AudioInput) {
        self.input = input
        playout = Playout(codec: opus)
    }

    func start() {
        playout.deviceFrames = 128
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: DispatchQueue(label: "soak.render", qos: .userInteractive))
        t.schedule(deadline: .now(), repeating: .microseconds(2667), leeway: .nanoseconds(0))
        let playout = self.playout, l = left, r = right
        t.setEventHandler { playout.render(frames: 128, left: l, right: r) }
        // The buffers go once no handler can run any more.
        t.setCancelHandler {
            l.deallocate()
            r.deallocate()
        }
        t.resume()
        timer = t
        let reader = Thread { [weak self] in self?.readLoop() }
        reader.qualityOfService = .userInteractive
        reader.start()
    }

    func stop() {
        lock.withLock { running = false }
        input.close()
        timer?.cancel()
        timer = nil
    }

    var stats: [String: Any]? { playout.stats().json }

    private func readLoop() {
        let playout = self.playout
        let now = { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
        let tick = { playout.tick(now: now()) }
        while lock.withLock({ running }), let frame = input.next(idle: tick, every: playout.config.tickSeconds) {
            if frame.isConfig {
                if opus.configure(head: frame.bytes) { playout.restart() }
                continue
            }
            if !opus.ready { continue }
            let t = now()
            for c in frame.copies { playout.pushCopy(seq: c.seq, pts: c.pts, packet: c.bytes, carrier: frame.seq, now: t) }
            playout.push(seq: frame.seq, pts: frame.pts, packet: frame.bytes, now: t)
        }
    }

}

enum Usage {
    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
    }

    static func threads() -> Int {
        var list: thread_act_array_t?
        var n: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &n) == KERN_SUCCESS, let list else { return -1 }
        for i in 0..<Int(n) { mach_port_deallocate(mach_task_self_, list[i]) }
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)), vm_size_t(Int(n) * MemoryLayout<thread_t>.stride))
        return Int(n)
    }

    static func fds() -> Int {
        let hint = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nil, 0)
        guard hint > 0 else { return -1 }
        var list = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(hint) / MemoryLayout<proc_fdinfo>.stride + 16)
        let got = list.withUnsafeMutableBytes { proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        return Int(got) / MemoryLayout<proc_fdinfo>.stride
    }

    static func sockets() -> Int {
        let hint = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nil, 0)
        guard hint > 0 else { return -1 }
        var list = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(hint) / MemoryLayout<proc_fdinfo>.stride + 16)
        let got = list.withUnsafeMutableBytes { proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        return list.prefix(Int(got) / MemoryLayout<proc_fdinfo>.stride).filter { $0.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) }.count
    }

    static func line(_ label: String) -> String {
        String(format: "%@ t=%.0f footprint_mb=%.1f threads=%d fds=%d sockets=%d", label, Date().timeIntervalSince1970,
               footprintMB(), threads(), fds(), sockets())
    }
}

final class PerfSoakTests: XCTestCase {
    private var out: FileHandle!

    override func setUpWithError() throws {
        guard let path = ProcessInfo.processInfo.environment["LUCH_SOAK_OUT"] else { throw XCTSkip("soak only on demand") }
        FileManager.default.createFile(atPath: path, contents: nil)
        out = FileHandle(forWritingAtPath: path)
        out.seekToEndOfFile()
    }

    private func write(_ s: String) {
        out.write(Data((s + "\n").utf8))
        print(s)
    }

    private func env(_ k: String, _ d: Double) -> Double {
        Double(ProcessInfo.processInfo.environment[k] ?? "") ?? d
    }

    /// One receiver, paired, and engines started on it.
    private func setUpPair(sink: LayerSink) throws -> (LuchReceive.Receiver, LuchNet.Receiver, Connector) {
        let prompt = TestPrompt()
        var t = try ReceiverTrust.load(dir: try tempDir(), prompt: prompt)
        t.tlsPort = 0
        let rx = LuchReceive.Receiver(name: "Test Mac", sink: sink, port: 0, announce: false, id: UUID().uuidString, trust: t)
        rx.makeAudio = { @Sendable input in SilentAudio(input: input) }
        try rx.start()
        let senderDir = try tempDir()
        let mine = try SenderCertificate.load(dir: senderDir)
        let connector = Connector(dir: senderDir, certificate: { mine })
        t.gate.pair(fp: PairCheck.hex(mine.fp), id: "mac-1", name: "Laptop", now: Gate.now())
        try Pins.pin(rx.id, fp: try XCTUnwrap(rx.fingerprint), name: "Test Mac", dir: connector.dir)
        let target = LuchNet.Receiver(id: rx.id, name: "Test Mac", model: "", address: "127.0.0.1", interfaceName: "lo0",
                                      interfaceIndex: 0, port: rx.port, service: "luch", tlsPort: rx.tlsPort)
        return (rx, target, connector)
    }

    private func options() -> MirrorOptions {
        var o = MirrorOptions()
        o.synthetic = true
        o.audio = ProcessInfo.processInfo.environment["LUCH_SOAK_AUDIO"] != "0"
        o.toneHz = o.audio ? 997 : nil
        o.fps = Int(env("LUCH_SOAK_FPS", 60))
        o.width = Int(env("LUCH_SOAK_W", 1920))
        o.height = Int(env("LUCH_SOAK_H", 1080))
        o.explicitSize = true
        return o
    }

    private func pump(_ seconds: Double) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func startEngine(_ target: LuchNet.Receiver) throws -> Engine {
        let engine = Engine(options: options())
        let done = expectation(description: "start")
        let failure = Slot<Error?>(nil)
        DispatchQueue.global().async {
            do { try runBlocking { try await engine.start(receiver: target) } } catch { failure.value = error }
            done.fulfill()
        }
        wait(for: [done], timeout: 20)
        if let e = failure.value { throw e }
        return engine
    }

    private func stopEngine(_ engine: Engine) {
        let done = expectation(description: "stop")
        DispatchQueue.global().async {
            try? runBlocking { await engine.stop(reason: "soak") }
            done.fulfill()
        }
        wait(for: [done], timeout: 20)
    }

    func testLongSession() throws {
        let seconds = env("LUCH_SOAK_SECONDS", 600)
        let every = env("LUCH_SOAK_EVERY", 10)
        let sink = LayerSink()
        let (rx, target, connector) = try setUpPair(sink: sink)
        let saved = Connector.shared
        Connector.shared = connector
        defer { Connector.shared = saved; rx.stop() }
        write(Usage.line("before"))
        let engine = try startEngine(target)
        let end = Date().addingTimeInterval(seconds)
        var n = 0
        while Date() < end {
            pump(every)
            n += 1
            write(Usage.line("long s=\(Int(Double(n) * every))") + " audio=\(rx.audioCodec ?? "-")")
        }
        stopEngine(engine)
        pump(3)
        write(Usage.line("after-stop"))
    }

    func testStartStop() throws {
        let cycles = Int(env("LUCH_SOAK_CYCLES", 50))
        let hold = env("LUCH_SOAK_HOLD", 3)
        let sink = LayerSink()
        let (rx, target, connector) = try setUpPair(sink: sink)
        let saved = Connector.shared
        Connector.shared = connector
        defer { Connector.shared = saved; rx.stop() }
        write(Usage.line("cycle 0"))
        for i in 1...cycles {
            let engine = try startEngine(target)
            pump(hold)
            stopEngine(engine)
            pump(1)
            write(Usage.line("cycle \(i)"))
        }
        if let s = ProcessInfo.processInfo.environment["LUCH_SOAK_PAUSE"], let p = Double(s) {
            write("pausing \(p) s for leaks, pid \(getpid())")
            pump(p)
        }
    }
}

// This Mac's own speakers as one more member of a group (PROTOCOL.md 4k): its sound plays at pts + D + its own
// correction, as every receiver's does, through TappedOutput's tap and delay line. Its need joins the receivers' when
// D is chosen, its correction is kept per output device as a receiver's per route, and it answers a calibration's
// probe the way a receiver does, so the microphone times it with the others. The picture on this Mac's own screen is
// the source and cannot wait: only the sound is in step.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchMedia
import LuchProto

/// A sounding member of a group that is not a receiver: this Mac's own output.
public protocol GroupSpeaker: AnyObject {
    /// How luchctl, the stats and a calibration name it.
    var id: String { get }
    var name: String { get }
    /// The output it plays to: the key of its correction, as a receiver's output route.
    var route: String { get }
    /// What D must at least be for it (ms); nil until it knows.
    var needMs: Double? { get }
    /// Plays the group's sound this long after it was captured (D plus the correction).
    func setDelay(ms: Double)
    /// A calibration's probe, as a receiver gets it; `answer` gets its probe_done or error.
    func probe(_ message: [String: Any], clockZero: Double, answer: @escaping ([String: Any]) -> Void)
    /// It is told a second has passed: false when it cannot go on (`why` then says what happened).
    func check(sourceHeard: Bool) -> Bool
    var why: String? { get }
    /// The output's own numbers for the stats.
    var json: [String: Any] { get }
    func stop()
}

public final class ThisMac: GroupSpeaker {
    public static let macID = "this-mac"
    /// What luchctl and the local API take for it besides its id.
    public static let names: Set<String> = ["this-mac", "mac", "this mac"]
    /// A need beyond this (AirPlay plays two seconds late) is not let to hold every receiver back: the Mac then plays
    /// late of the others and says so.
    public static let needCapMs = 500.0

    public let id = ThisMac.macID
    public let name = "This Mac"
    /// The output changed, or it stopped by itself: the menu follows. On a queue of its own.
    public var onChange: (() -> Void)?

    private let output = TappedOutput()
    private let lock = NSLock()
    private var started = Date()
    private var delayMs = 0.0
    private var failed: String?

    public init() {
        output.onDevice = { [weak self] d in
            log("this mac: now on \(d.name)")
            self?.onChange?()
        }
        output.onFailure = { [weak self] why in
            self?.fail("the new output: \(why)")
        }
    }

    public static var supported: Bool { TappedOutput.supported }

    /// Opens the tap and the output; throws, with nothing muted, when it cannot.
    public func start() throws {
        try output.start()
        lock.lock()
        started = Date()
        failed = nil
        lock.unlock()
    }

    public func stop() { output.stop() }

    public var device: TappedOutput.Device? { output.device }
    public var route: String { output.device?.uid ?? "unknown" }

    /// The output's latency and cycle, and 3 ms to spare, as a receiver adds to its own.
    public var needMs: Double? { output.needSeconds.map { $0 * 1000 + 3 } }

    public func setDelay(ms: Double) {
        lock.lock()
        delayMs = ms
        lock.unlock()
        output.setDelay(ms / 1000)
    }

    public var why: String? {
        lock.lock()
        defer { lock.unlock() }
        return failed
    }

    private func fail(_ text: String) {
        lock.lock()
        failed = text
        lock.unlock()
        onChange?()
    }

    /// A tap macOS gives no permission for hands over digital silence: when the group's capture heard sound for a few
    /// seconds and the tap not one sample, the original sound is let through again.
    public func check(sourceHeard: Bool) -> Bool {
        lock.lock()
        let age = Date().timeIntervalSince(started)
        let gone = failed != nil
        lock.unlock()
        if gone { return false }
        guard sourceHeard, age > 4, output.tapPeak == 0 else { return true }
        fail("macOS gives Luch none of the sound of this Mac's output: allow Luch in System Settings, Privacy & " +
             "Security, Screen & System Audio Recording (or the sound plays on another output)")
        return false
    }

    public func probe(_ m: [String: Any], clockZero: Double, answer: @escaping ([String: Any]) -> Void) {
        let id = m["id"] ?? ""
        func refuse(_ code: String, _ detail: String) {
            answer(["t": "error", "for": "probe", "id": id, "code": code, "detail": detail])
        }
        guard let device = output.device else { return refuse("not_playing", "this Mac's output is not open") }
        let n = (m["n"] as? NSNumber)?.intValue ?? 0
        let ms = (m["ms"] as? NSNumber)?.intValue ?? 0
        let gap = (m["gap_ms"] as? NSNumber)?.intValue ?? 0
        guard let at = (m["at"] as? NSNumber)?.int64Value, (1...16).contains(n), (10...2000).contains(ms), gap >= 0 else {
            return refuse("bad_request", "a probe of 1 to 16 sweeps")
        }
        let gain = min(0.5, max(0, (m["gain"] as? NSNumber)?.doubleValue ?? 0.3))
        let f0 = (m["f0"] as? NSNumber)?.doubleValue ?? AcousticProbe.f0
        let f1 = (m["f1"] as? NSNumber)?.doubleValue ?? AcousticProbe.f1
        let sweep = AcousticProbe.sweep(rate: Int(device.rate.rounded()), f0: f0, f1: f1, ms: Double(ms), gain: gain)
        let starts = (0..<n).map { clockZero + Double(at + Int64($0 * (ms + gap)) * 1000) / 1e6 }
        output.play(sweep: sweep, startsHost: starts) { played in
            guard let played else { return refuse("late", "the probe came too late for this Mac's sound") }
            answer(["t": "probe_done", "id": id, "src": "timestamp",
                    "played": played.map { Int64((($0 - clockZero) * 1e6).rounded()) }])
        }
    }

    public var json: [String: Any] {
        var j: [String: Any] = ["id": id, "name": name, "route": route]
        if let d = output.device {
            j["device"] = d.name
            j["kind"] = d.route
            j["latency_ms"] = (d.latency * 10_000).rounded() / 10
        }
        if let need = needMs { j["need_ms"] = (need * 10).rounded() / 10 }
        lock.lock()
        j["delay_ms"] = (delayMs * 10).rounded() / 10
        if let failed { j["why"] = failed }
        lock.unlock()
        let c = output.counters
        j["starved"] = c.starved
        j["jumps"] = c.jumps
        return j
    }
}

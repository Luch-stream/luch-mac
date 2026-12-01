// A group's acoustic calibration (docs/research/sync-multiroom.md 6.7, PROTOCOL.md 4k): each member plays short
// sweeps at times on the group's pts clock, in turn; this Mac's microphone records them, and each member's correction
// is set so that all are heard together. It measures what no receiver can see of itself: a soundbar's or a projector's
// processing after its DAC. The arithmetic is luchd's (sync.rs), with its test vectors.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
import Foundation
import LuchProto

/// What each member plays: `n` sweeps of `ms`, `gapMs` apart, at `gain` of full scale.
public struct ProbeSignal {
    public var n = 4
    public var ms = 200
    public var gapMs = 500
    public var gain = 0.3

    /// A value type: each caller gets its own copy, so there is nothing to share.
    public static var standard: ProbeSignal { ProbeSignal() }

    public init(n: Int = 4, ms: Int = 200, gapMs: Int = 500, gain: Double = 0.3) {
        (self.n, self.ms, self.gapMs, self.gain) = (n, ms, gapMs, gain)
    }

    /// One member's turn: its sweeps, then half a second of quiet before the next one sounds.
    public var slotUS: Int64 { Int64(n * (ms + gapMs)) * 1000 + 500_000 }

    /// When each of a member's sweeps is due to start, from its `at`.
    public func sweepStarts(at: Int64) -> [Int64] { (0..<n).map { at + Int64($0 * (ms + gapMs)) * 1000 } }

    /// The `probe` message for one member.
    public func message(id: String, at: Int64, gain: Double) -> Message {
        .probe(ProbePayload(at: Int(at), f0: Int(AcousticProbe.f0), f1: Int(AcousticProbe.f1), gain: gain,
                            gap_ms: gapMs, id: id, ms: Double(ms), n: n, signal: "sweep"))
    }
}

public enum Calibration {
    /// Each sweep is looked for from this long before to this long after its member says it reached the DAC: sound
    /// only comes later, and a projector's own processing held it back 179 ms (the next sweep starts 700 ms on).
    public static let beforeMs = 50.0, afterMs = 400.0
    /// A member whose sweeps the detector refused is asked once more, louder: 0.6 in the design, but a receiver
    /// plays at most 0.5 of full scale.
    public static let retryGain = 0.5

    /// The first member's start, a pts of the audio stream: past D (a receiver has written the group's sound up to
    /// about now + D, and a sweep at a pts already written is `late`) and a second more for the message to arrive.
    public static func firstAt(nowUS: Int64, dMs: Double) -> Int64 {
        nowUS + Int64(((max(dMs, 0) + 1000) * 1000).rounded())
    }

    /// Member k's start, time-divided so that only one sounds at a time.
    public static func memberStarts(at: Int64, count: Int, signal: ProbeSignal) -> [Int64] {
        (0..<count).map { at + Int64($0) * signal.slotUS }
    }

    /// One member's calibration: when each sweep reached its DAC by its own reckoning (its offset included) and when
    /// the microphone heard it, both on the sender's clock (µs), nil where the detector did not trust an arrival.
    public struct Heard {
        public let id: String
        public let played: [Int64]
        public let heard: [Int64?]

        public init(id: String, played: [Int64], heard: [Int64?]) {
            (self.id, self.played, self.heard) = (id, played, heard)
        }

        /// The median of heard − played in ms, when every sweep was trusted and they agree within 0.5 ms.
        public var delayMs: Double? {
            guard !played.isEmpty, played.count == heard.count else { return nil }
            var d: [Double] = []
            for (p, a) in zip(played, heard) {
                guard let a else { return nil }
                d.append(Double(a - p) / 1000)
            }
            d.sort()
            let n = d.count
            let median = n % 2 == 1 ? d[n / 2] : (d[n / 2 - 1] + d[n / 2]) / 2
            return d[n - 1] - d[0] <= AcousticProbe.agreeMs ? median : nil
        }
    }

    /// Each member's new correction (ms, all made as late as the slowest), or nil for one not measured. It is
    /// absolute, the new offset itself: the one in use is inside `played`. The microphone's own capture latency is
    /// the same for all and cancels (luchd: offsets_from_heard).
    public static func offsets(fromHeard all: [Heard]) -> [(id: String, ms: Double?)] {
        let c = all.map(\.delayMs)
        let slowest = c.compactMap { $0 }.max()
        return zip(all, c).map { h, c in
            guard let c, let slowest else { return (h.id, nil) }
            return (h.id, ((slowest - c) * 10).rounded() / 10)
        }
    }
}

/// A microphone's recording: mono at the device's own rate, and the host-clock time of the first sample of each
/// buffer it came in.
public struct MicRecording {
    public var samples: [Float]
    public var rate: Double
    public var anchors: [(sample: Int, host: Double)]
    /// How long before its buffer's host time a sound reached the microphone (s): the device's own path, 31.5 ms on
    /// a MacBook's built-in array. Taken off every time heard, so "heard − played" is what the TV adds, plus the air.
    public var captureLatency: Double

    public init(samples: [Float], rate: Double, anchors: [(sample: Int, host: Double)], captureLatency: Double = 0) {
        (self.samples, self.rate, self.anchors, self.captureLatency) = (samples, rate, anchors, captureLatency)
    }

    /// sample = a + slope · (host − t0), fitted over all buffers: one buffer's time jitters, and the microphone's
    /// crystal is not the host's (100 ppm is 1 ms over 10 s). A fit far from the nominal rate is not trusted.
    private var line: (t0: Double, a: Double, slope: Double)? {
        guard let first = anchors.first else { return nil }
        let t0 = first.host
        let n = Double(anchors.count)
        let mx = anchors.reduce(0) { $0 + ($1.host - t0) } / n
        let my = anchors.reduce(0) { $0 + Double($1.sample) } / n
        var sxx = 0.0, sxy = 0.0
        for p in anchors {
            let dx = p.host - t0 - mx
            sxx += dx * dx
            sxy += dx * (Double(p.sample) - my)
        }
        var slope = sxx > 0 ? sxy / sxx : rate
        if abs(slope / rate - 1) > 0.005 { slope = rate }
        return (t0, my - slope * mx, slope)
    }

    /// Where in `samples` a sound that reached the microphone at a host-clock time lies (fractional).
    public func position(host: Double) -> Double? {
        line.map { $0.a + $0.slope * (host + captureLatency - $0.t0) }
    }

    /// When the sound at a (fractional) sample reached the microphone, on the host clock.
    public func host(position: Double) -> Double? {
        line.map { $0.t0 + (position - $0.a) / $0.slope - captureLatency }
    }

    /// The loudest sample: a muted or forbidden microphone records digital silence.
    public var peak: Float { samples.reduce(0) { max($0, abs($1)) } }
}

/// The microphone as the calibration uses it; the app's is AVAudioEngine's input, the tests' a synthesised room.
public protocol CalibrationMic: AnyObject {
    /// Opens the microphone (macOS asks the person the first time) and records until `stop`.
    func start() throws
    /// Everything recorded so far.
    func recording() -> MicRecording
    func stop()
}

public struct CalibrationError: Error, LocalizedError {
    public let errorDescription: String?
    public init(_ text: String) { errorDescription = text }
}

/// Runs one calibration of a playing group: the probes, the recording, the detector, the corrections.
public final class Calibrator {
    /// One member's outcome.
    public struct Outcome {
        public let id: String
        public let name: String
        public let measured: Bool
        /// heard − played (the median), ms: what the member adds after its DAC, plus the travel and the microphone's
        /// own latency, which is the same for all.
        public let delayMs: Double?
        /// The correction it plays with now: the new one when measured, else the one it had.
        public let offsetMs: Double
        /// The weakest sweep's peak over the noise before it, and how far apart the sweeps landed.
        public let psrDb: Double?
        public let spreadMs: Double?
        public let retried: Bool
        /// How the member knew when its sweeps reached the DAC: "timestamp", or "head" (a guess, trusted less).
        public let src: String?
        /// "ok", or why it was not measured.
        public let why: String

        public var json: [String: Any] {
            var j: [String: Any] = ["id": id, "name": name, "measured": measured, "offset_ms": offsetMs,
                                    "retried": retried, "why": why]
            if let delayMs { j["delay_ms"] = (delayMs * 100).rounded() / 100 }
            if let psrDb { j["psr_db"] = (psrDb * 10).rounded() / 10 }
            if let spreadMs { j["spread_ms"] = (spreadMs * 100).rounded() / 100 }
            if let src { j["src"] = src }
            return j
        }
    }

    /// A receiver answers once it played its last sweep; this long after its turn it counts as not answering.
    static let answerS = 3.0
    /// After the last sweep a recording runs on this long: the window, the sweep and its reverberation.
    static let tailUS: Int64 = 800_000

    private let group: GroupSession
    private let mic: CalibrationMic
    private let store: SyncStore
    private let signal: ProbeSignal
    private let inbox = Inbox()

    public init(group: GroupSession, mic: CalibrationMic, store: SyncStore = .shared, signal: ProbeSignal = .standard) {
        self.group = group
        self.mic = mic
        self.store = store
        self.signal = signal
    }

    /// How long it takes for `members` sounding receivers, in seconds: for the person waiting.
    public static func seconds(members: Int, signal: ProbeSignal = .standard) -> Double {
        Double(Int64(members) * signal.slotUS) / 1e6 + 1.5
    }

    /// Plays, records, measures and sets each sounding member's correction. Throws when it cannot start at all.
    public func run() async throws -> [Outcome] {
        // The receivers that play sound, and this Mac's own speakers when they play along.
        let members = group.sounding
        guard members.count >= 2 else {
            throw CalibrationError("calibration needs two or more receivers playing sound in the group")
        }
        group.onMessage = { [inbox] id, msg in await inbox.put(id, msg) }
        defer { group.onMessage = nil }
        try mic.start()
        defer { mic.stop() }

        var answers = await pass(members, gain: signal.gain)
        var results = detect(answers)
        if let rec = results.recording, rec.peak == 0 {
            throw CalibrationError("the microphone hears nothing: is it muted, or not allowed (System Settings, " +
                                   "Privacy & Security, Microphone)?")
        }
        // Who played but was not heard well enough is asked once more, louder; who refused is not.
        let again = members.filter { results.measured[$0.id]?.accepted == false }
        if !again.isEmpty {
            let retry = await pass(again, gain: Calibration.retryGain)
            for (id, a) in retry { answers[id] = a }
            let second = detect(retry)
            for (id, r) in second.measured { results.measured[id] = r }
        }
        return await finish(members, answers: answers, results: results.measured,
                            retried: Set(again.map(\.id)))
    }

    // MARK: - one pass

    private enum Answer {
        case played([Int64], src: String?)
        case refused(String)
    }

    private struct Detected {
        let result: AcousticProbe.Result
        let heard: [Int64?]
        var accepted: Bool { result.accepted }
    }

    private func nowUS() -> Int64 {
        Int64(((CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock())) - group.clockZero) * 1e6).rounded())
    }

    /// Sends each member its probe, its turn after the one before, and waits for every answer (or its time).
    private func pass(_ members: [(id: String, name: String)], gain: Double) async -> [String: Answer] {
        let probe = UUID().uuidString
        let now = nowUS()
        let d = group.delay
        let starts = Calibration.memberStarts(at: Calibration.firstAt(nowUS: now, dMs: max(d.video, d.audio)),
                                              count: members.count, signal: signal)
        var answers: [String: Answer] = [:]
        for (m, at) in zip(members, starts) {
            guard await group.send(signal.message(id: probe, at: at, gain: gain), to: m.id) else {
                answers[m.id] = .refused("not connected")
                continue
            }
        }
        let waiting = Set(members.map(\.id)).subtracting(answers.keys)
        // Each sweep is heard at its pts + D + the member's offset; probe_done comes after its last one.
        let end = (starts.last ?? now) + signal.slotUS + Int64(max(d.video, d.audio) * 1000)
        let got = await inbox.wait(probe: probe, from: waiting,
                                   until: Date() + Double(end - now) / 1e6 + Self.answerS)
        for id in waiting {
            answers[id] = got[id].map(Self.answer) ?? .refused("no answer to the probe")
        }
        // The recording must reach past the last sweep heard, wherever its member says it played.
        let last = answers.values.compactMap { a -> Int64? in
            if case .played(let p, _) = a { return p.max() }
            return nil
        }.max() ?? end
        let wait = Double(last + Self.tailUS - nowUS()) / 1e6
        if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
        return answers
    }

    private static func answer(_ msg: Message) -> Answer {
        if case let .probeDone(done) = msg {
            if done.extra["dry_run"]?.bool == true { return .refused("it only answered a dry run: update the receiver") }
            let played = (done.played ?? []).map(Int64.init)
            return played.isEmpty ? .refused("it played nothing") : .played(played, src: done.src)
        }
        guard case let .error(e) = msg else { return .refused("refused") }
        switch e.code ?? "" {
        case "probe_off": return .refused("it plays no sound here, or calibration is off in its settings")
        case "not_playing": return .refused("it is not playing this group's sound")
        case "not_synced": return .refused("its clock is not in step yet: try again in a few seconds")
        case "late": return .refused("the probe came too late for its sound: try again")
        case let code: return .refused(e.detail ?? (code.isEmpty ? "refused" : code))
        }
    }

    /// The detector over the recording so far, for every member that played.
    private func detect(_ answers: [String: Answer]) -> (recording: MicRecording?, measured: [String: Detected]) {
        let rec = mic.recording()
        let zero = group.clockZero
        let probe = AcousticProbe(rate: Int(rec.rate.rounded()))
        var out: [String: Detected] = [:]
        for (id, a) in answers {
            guard case .played(let played, _) = a else { continue }
            let positions = played.compactMap { rec.position(host: zero + Double($0) / 1e6) }
            guard positions.count == played.count else {
                let none = AcousticProbe.Result(accepted: false, delaySamples: .nan, arrivals: [],
                                                why: "the microphone gave no timestamps")
                out[id] = Detected(result: none, heard: played.map { _ in nil })
                continue
            }
            let r = probe.measure(rec.samples, scheduled: positions, beforeMs: Calibration.beforeMs, afterMs: Calibration.afterMs)
            let heard = played.indices.map { i -> Int64? in
                guard i < r.arrivals.count, r.accepted || r.arrivals[i].trusted, let t = rec.host(position: r.arrivals[i].at) else {
                    return nil
                }
                return Int64(((t - zero) * 1e6).rounded())
            }
            out[id] = Detected(result: r, heard: heard)
            notes.append(Self.note(id: id, played: played, positions: positions, result: r, rec: rec, probe: probe))
        }
        lastRecording = rec
        return (rec, out)
    }

    // MARK: - what was heard, kept for a look afterwards

    // The notes and `Outcome.json` are the diagnostic files the person (and `luchctl calibrate --save`) reads, not
    // control messages: they stay plain JSON, written as the values they are.
    private var notes: [HeardNote] = []
    private var lastRecording: MicRecording?

    /// What one pass of one member expected and found: a line of `heard.json` (`save`).
    struct HeardNote: Encodable {
        /// One sweep: where it was heard, in ms after it played (`null` when it was not found), and how sure that is.
        struct Arrival: Encodable {
            let delayMs: Double?
            let psrDb: Double
            let trusted: Bool
            let why: String

            enum CodingKeys: String, CodingKey { case delayMs = "delay_ms", psrDb = "psr_db", trusted, why }

            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                // A sweep that was not found is `null` in the file, not a missing key.
                if let delayMs { try c.encode(delayMs, forKey: .delayMs) } else { try c.encodeNil(forKey: .delayMs) }
                try c.encode(psrDb, forKey: .psrDb)
                try c.encode(trusted, forKey: .trusted)
                try c.encode(why, forKey: .why)
            }
        }

        let id: String
        let playedUs: [Int64]
        let position: [Double]
        let found: [Arrival]
        let wide: [Arrival]
        let why: String

        enum CodingKeys: String, CodingKey {
            case id, playedUs = "played_us", position, found, wide, why
        }
    }

    /// What `save` writes: the recording's rate and clock, and every pass.
    private struct HeardFile: Encodable {
        let rate: Double
        let clockZero: Double
        let passes: [HeardNote]

        enum CodingKeys: String, CodingKey { case rate, clockZero = "clock_zero", passes }
    }

    /// One member in one pass: where its sweeps were expected and found, and a wider look (100 ms before to 450 ms
    /// after) that shows where a sweep the window missed really was.
    private static func note(id: String, played: [Int64], positions: [Double], result r: AcousticProbe.Result,
                             rec: MicRecording, probe: AcousticProbe) -> HeardNote {
        let ms = { (samples: Double) in (samples * 1000 / rec.rate * 100).rounded() / 100 }
        let wide = positions.map { p in
            let a = probe.find(rec.samples, from: Int(p) - Int(rec.rate * 0.1), to: Int(p) + Int(rec.rate * 0.45))
            return HeardNote.Arrival(delayMs: a.at.isNaN ? nil : ms(a.at - p),
                                     psrDb: (a.psrDb * 10).rounded() / 10, trusted: a.trusted, why: a.why)
        }
        let found = zip(r.arrivals, positions).map { a, p in
            HeardNote.Arrival(delayMs: a.at.isNaN ? nil : ms(a.at - p),
                              psrDb: (a.psrDb * 10).rounded() / 10, trusted: a.trusted, why: a.why)
        }
        return HeardNote(id: id, playedUs: played, position: positions, found: found, wide: wide, why: r.why)
    }

    /// Writes the last recording (16-bit WAV) and what each pass expected and found (JSON) into `directory`.
    public func save(to directory: URL) throws {
        guard let rec = lastRecording else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Self.wav(rec.samples, rate: Int(rec.rate.rounded())).write(to: directory.appendingPathComponent("mic.wav"))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let meta = HeardFile(rate: rec.rate, clockZero: group.clockZero, passes: notes)
        try encoder.encode(meta).write(to: directory.appendingPathComponent("heard.json"))
    }

    static func wav(_ samples: [Float], rate: Int) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        let bytes = UInt32(samples.count * 2)
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + bytes); d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 2))
        u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(bytes)
        for s in samples { u16(UInt16(bitPattern: Int16(max(-1, min(1, s)) * 32767))) }
        return d
    }

    // MARK: - the corrections

    private func finish(_ members: [(id: String, name: String)], answers: [String: Answer], results: [String: Detected],
                        retried: Set<String>) async -> [Outcome] {
        var heard: [Calibration.Heard] = []
        for m in members {
            let id = m.id
            if case .played(let played, _) = answers[id], let r = results[id] {
                heard.append(Calibration.Heard(id: id, played: played, heard: r.heard))
            }
        }
        let offsets = Dictionary(Calibration.offsets(fromHeard: heard).map { ($0.id, $0.ms) }) { a, _ in a }
        var outcomes: [Outcome] = []
        for m in members {
            let id = m.id
            let h = heard.first { $0.id == id }
            let r = results[id]
            var src: String?
            if case .played(_, let s)? = answers[id] { src = s }
            let psr = r?.result.arrivals.map(\.psrDb).min()
            let spread: Double? = h.flatMap { h -> Double? in
                let d = zip(h.played, h.heard).compactMap { p, a in a.map { Double($0 - p) / 1000 } }
                return d.count == h.played.count ? (d.max() ?? 0) - (d.min() ?? 0) : nil
            }
            if let ms = offsets[id] ?? nil {
                store.setOffset(ms, key: Sync.offsetKey(id, route: store.route(id)))
                await group.setOffset(ms, for: id)
                outcomes.append(Outcome(id: id, name: m.name, measured: true, delayMs: h?.delayMs,
                                        offsetMs: ms, psrDb: psr, spreadMs: spread, retried: retried.contains(id),
                                        src: src, why: "ok"))
                continue
            }
            let why: String
            switch answers[id] {
            case .refused(let text)?: why = text
            default: why = r.map { $0.accepted ? "the sweeps disagree" : $0.result.why } ?? "not heard"
            }
            outcomes.append(Outcome(id: id, name: m.name, measured: false, delayMs: nil,
                                    offsetMs: store.currentOffset(id), psrDb: psr, spreadMs: spread,
                                    retried: retried.contains(id), src: src, why: why))
        }
        return outcomes
    }
}

/// The members' answers to a probe, as they come on their control channels. An actor: the calibration waits on it
/// with `await` while the sessions' events put the answers in.
private actor Inbox {
    private var got: [String: [Message]] = [:]

    func put(_ id: String, _ msg: Message) {
        switch msg {
        case .probeDone, .error: break
        default: return
        }
        got[id, default: []].append(msg)
    }

    /// Each member's answer to `probe` (its probe_done, or an error about probing), once all are in or at `until`.
    func wait(probe: String, from ids: Set<String>, until: Date) async -> [String: Message] {
        while true {
            var found: [String: Message] = [:]
            for id in ids {
                found[id] = got[id]?.first { m in
                    if case let .probeDone(p) = m { return p.id == probe }
                    // An error about probing; one without an id is about a probe it could not read.
                    guard case let .error(e) = m else { return false }
                    return e.for == "probe" && (e.id.map { $0 == probe } ?? true)
                }
            }
            if found.count == ids.count || Date() >= until {
                for id in found.keys { got[id] = nil }
                return found
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}

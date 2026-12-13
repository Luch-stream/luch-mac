// The words of a Wi-Fi Display session, without any I/O: RTSP messages as they come off the wire, the
// `text/parameters` bodies, and what the sink's parameters mean (WFD Technical Specification v2.1, sections 6.1 and
// 5.1.5; MS-WFDPE for the `microsoft_*` ones). The choice of what to send is made here too, so that it can be tested
// on the sinks' real answers alone. The same as luchd/src/tv/wfd/proto.rs.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum WFD {
    // MARK: - RTSP

    /// One RTSP message: its first line, headers in their order, and a body (WFD bodies are text).
    public struct Message: Equatable {
        public enum Start: Equatable {
            case request(method: String, uri: String)
            case response(code: Int, reason: String)
        }

        public var start: Start
        public var headers: [(String, String)] = []
        public var body = ""

        public static func == (a: Message, b: Message) -> Bool {
            a.start == b.start && a.body == b.body && a.headers.map(\.0) == b.headers.map(\.0)
                && a.headers.map(\.1) == b.headers.map(\.1)
        }

        public static func request(_ method: String, _ uri: String) -> Message {
            Message(start: .request(method: method, uri: uri))
        }

        public static func response(_ code: Int, _ reason: String) -> Message {
            Message(start: .response(code: code, reason: reason))
        }

        public func header(_ k: String, _ v: String) -> Message {
            var m = self
            m.headers.append((k, v))
            return m
        }

        /// A `text/parameters` body.
        public func body(_ b: String) -> Message {
            var m = self
            m.body = b
            return m
        }

        /// A header's value, its name in any case (sinks write `Cseq`, `CSeq` and `CSEQ`).
        public func get(_ k: String) -> String? {
            headers.first { $0.0.caseInsensitiveCompare(k) == .orderedSame }?.1.trimmingCharacters(in: .whitespaces)
        }

        public var cseq: Int? { self.get("CSeq").flatMap { Int($0) } }

        public var method: String? {
            if case .request(let m, _) = start { return m }
            return nil
        }

        public var code: Int? {
            if case .response(let c, _) = start { return c }
            return nil
        }

        /// The session id of a `Session` header, without its `;timeout=`.
        public var session: String? {
            self.get("Session").map { $0.split(separator: ";", omittingEmptySubsequences: false)[0].trimmingCharacters(in: .whitespaces) }
        }

        /// The bytes on the wire: CRLF line ends, and Content-Type and Content-Length for a body.
        public var bytes: Data {
            var s: String
            switch start {
            case let .request(m, uri): s = "\(m) \(uri) RTSP/1.0\r\n"
            case let .response(c, r): s = "RTSP/1.0 \(c) \(r)\r\n"
            }
            for (k, v) in headers { s += "\(k): \(v)\r\n" }
            if !body.isEmpty {
                s += "Content-Type: text/parameters\r\nContent-Length: \(body.utf8.count)\r\n"
            }
            s += "\r\n" + body
            return Data(s.utf8)
        }
    }

    /// Cuts a byte stream into messages: a head up to an empty line (CRLF or a bare LF, which some sinks send), then
    /// `Content-Length` bytes of body.
    public struct Decoder {
        var buf: [UInt8] = []
        static let maxHead = 16 * 1024
        static let maxBody = 64 * 1024

        public init() {}

        public mutating func feed(_ b: Data) { buf += b }

        /// The next whole message, nil until one is in; an error for bytes that are no RTSP.
        public mutating func next() throws -> Message? {
            // Keep-alive blank lines between messages are skipped.
            let lead = buf.prefix { $0 == 13 || $0 == 10 }.count
            buf.removeFirst(lead)
            guard let (headEnd, bodyAt) = Self.headEnd(buf) else {
                if buf.count > Self.maxHead { throw TVError("an RTSP head without its end") }
                return nil
            }
            guard let head = String(bytes: buf[..<headEnd], encoding: .utf8) else {
                throw TVError("an RTSP head that is not text")
            }
            var lines = head.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
            let first = lines.removeFirst().trimmingCharacters(in: .whitespaces)
            guard let start = Self.parseStart(first) else { throw TVError("not RTSP: \(first)") }
            var headers: [(String, String)] = []
            for l in lines {
                guard let colon = l.firstIndex(of: ":") else { continue }
                headers.append((l[..<colon].trimmingCharacters(in: .whitespaces),
                                l[l.index(after: colon)...].trimmingCharacters(in: .whitespaces)))
            }
            var len = 0
            if let v = headers.first(where: { $0.0.caseInsensitiveCompare("Content-Length") == .orderedSame })?.1 {
                guard let n = Int(v), n >= 0 else { throw TVError("bad Content-Length \(v)") }
                len = n
            }
            guard len <= Self.maxBody else { throw TVError("an RTSP body of \(len) bytes") }
            guard buf.count >= bodyAt + len else { return nil }
            let body = String(decoding: buf[bodyAt..<bodyAt + len], as: UTF8.self)
            buf.removeFirst(bodyAt + len)
            return Message(start: start, headers: headers, body: body)
        }

        /// Where the head ends and where the body starts.
        static func headEnd(_ b: [UInt8]) -> (Int, Int)? {
            var i = 0
            while i < b.count {
                if b[i] == 10 {
                    if i + 1 < b.count, b[i + 1] == 10 { return (i, i + 2) }
                    if i + 2 < b.count, b[i + 1] == 13, b[i + 2] == 10, i > 0, b[i - 1] == 13 { return (i - 1, i + 3) }
                }
                i += 1
            }
            return nil
        }

        static func parseStart(_ l: String) -> Message.Start? {
            if l.hasPrefix("RTSP/1.0 ") {
                let rest = l.dropFirst(9)
                let parts = rest.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
                guard let code = Int(parts[0]) else { return nil }
                return .response(code: code, reason: parts.count > 1 ? String(parts[1]) : "")
            }
            let f = l.split(whereSeparator: \.isWhitespace)
            guard f.count >= 3, f[2] == "RTSP/1.0" else { return nil }
            return .request(method: String(f[0]), uri: String(f[1]))
        }
    }

    // MARK: - text/parameters

    /// A `text/parameters` body: `name: value` lines, or names alone in a GET_PARAMETER. Names keep their order.
    public struct Params: Equatable {
        public var items: [(String, String)] = []

        public init(_ items: [(String, String)] = []) {
            self.items = items
        }

        public static func == (a: Params, b: Params) -> Bool {
            a.items.map(\.0) == b.items.map(\.0) && a.items.map(\.1) == b.items.map(\.1)
        }

        public static func parse(_ body: String) -> Params {
            Params(body.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }.map { l in
                    guard let c = l.firstIndex(of: ":") else { return (l, "") }
                    return (l[..<c].trimmingCharacters(in: .whitespaces),
                            l[l.index(after: c)...].trimmingCharacters(in: .whitespaces))
                })
        }

        public func get(_ k: String) -> String? {
            items.first { $0.0.caseInsensitiveCompare(k) == .orderedSame }?.1
        }

        public var names: [String] { items.map(\.0) }

        public func has(_ k: String) -> Bool { get(k) != nil }

        /// The body, CRLF after every line.
        public var body: String {
            items.map { $0.1.isEmpty ? "\($0.0)\r\n" : "\($0.0): \($0.1)\r\n" }.joined()
        }

        public func set(_ k: String, _ v: String) -> Params {
            var p = self
            p.items.append((k, v))
            return p
        }
    }

    /// A body of names, for a GET_PARAMETER.
    public static func namesBody(_ names: [String]) -> String {
        names.map { "\($0)\r\n" }.joined()
    }

    // MARK: - video formats

    public enum Codec: Equatable, Sendable {
        case h264, h265
    }

    /// Which table a resolution bit is in (Tables 34-36, and 71-73 for WFD R2).
    public enum Table: Equatable, Sendable {
        case cea, vesa, hh
    }

    /// One resolution and refresh rate of the tables.
    public struct Mode: Equatable, CustomStringConvertible, Sendable {
        public var table: Table
        public var bit: Int
        public var width: Int
        public var height: Int
        public var fps: Int
        public var interlaced: Bool

        public var description: String { "\(width)x\(height)\(interlaced ? "i" : "p")\(fps)" }
    }

    /// Table 34 (R1, bits 0-16) and Table 71 (R2 adds 4K, bits 17-26).
    public static let cea: [Mode] = [
        (640, 480, 60, false), (720, 480, 60, false), (720, 480, 60, true), (720, 576, 50, false),
        (720, 576, 50, true), (1280, 720, 30, false), (1280, 720, 60, false), (1920, 1080, 30, false),
        (1920, 1080, 60, false), (1920, 1080, 60, true), (1280, 720, 25, false), (1280, 720, 50, false),
        (1920, 1080, 25, false), (1920, 1080, 50, false), (1920, 1080, 50, true), (1280, 720, 24, false),
        (1920, 1080, 24, false), (3840, 2160, 24, false), (3840, 2160, 25, false), (3840, 2160, 30, false),
        (3840, 2160, 50, false), (3840, 2160, 60, false), (4096, 2160, 24, false), (4096, 2160, 25, false),
        (4096, 2160, 30, false), (4096, 2160, 50, false), (4096, 2160, 60, false),
    ].enumerated().map { Mode(table: .cea, bit: $0.offset, width: $0.element.0, height: $0.element.1,
                              fps: $0.element.2, interlaced: $0.element.3) }

    /// Each size at 30 and 60, bit by bit.
    static func pairs(_ table: Table, _ sizes: [(Int, Int)], count: Int) -> [Mode] {
        (0..<count).map { i in
            Mode(table: table, bit: i, width: sizes[i / 2].0, height: sizes[i / 2].1, fps: i % 2 == 0 ? 30 : 60,
                 interlaced: false)
        }
    }

    /// Table 35: VESA sizes, each at 30 and 60 (but 1920x1200, only 30).
    public static let vesa = pairs(.vesa, [
        (800, 600), (1024, 768), (1152, 864), (1280, 768), (1280, 800), (1360, 768), (1366, 768), (1280, 1024),
        (1400, 1050), (1440, 900), (1600, 900), (1600, 1200), (1680, 1024), (1680, 1050), (1920, 1200),
    ], count: 29)

    /// Table 36: handheld sizes, each at 30 and 60.
    public static let hh = pairs(.hh, [(800, 480), (854, 480), (864, 480), (640, 360), (960, 540), (848, 480)],
                                 count: 12)

    /// The H.264 profiles of the WFD bitmaps: CBP (bit 0) and CHP/RHP (bit 1). For H.265 bit 0 is Main.
    public static let cbp: UInt8 = 1
    public static let chp: UInt8 = 2

    /// One codec tuple of a sink's video formats: a profile (one bit, as the spec says; Roku sets two), its highest
    /// level (a bit), and the modes it shows.
    public struct Format: Equatable, Sendable {
        public var codec: Codec
        public var profiles: UInt8
        public var level: UInt16
        public var cea: UInt64
        public var vesa: UInt64
        public var hh: UInt64

        var modes: [Mode] {
            WFD.cea.filter { cea & (1 << UInt64($0.bit)) != 0 } + WFD.vesa.filter { vesa & (1 << UInt64($0.bit)) != 0 }
                + WFD.hh.filter { hh & (1 << UInt64($0.bit)) != 0 }
        }
    }

    /// `wfd_video_formats` or `wfd2_video_formats` of an M3 answer.
    public struct VideoFormats: Equatable, Sendable {
        public var native: UInt8
        public var formats: [Format]
        /// From `wfd2_video_formats`: 48-bit tables, a codec per tuple, 16-bit levels.
        public var r2: Bool
    }

    static func hex<T: FixedWidthInteger>(_ s: Substring) -> T? {
        guard let v = UInt64(s, radix: 16) else { return nil }
        return T(exactly: v)
    }

    /// `wfd_video_formats`: `native preferred profile level CEA VESA HH latency min-slice slice-enc frc max-h max-v`,
    /// further codec tuples after commas. "none" (a secondary sink) is nil.
    public static func videoFormats(_ s: String) -> VideoFormats? {
        let s = s.trimmingCharacters(in: .whitespaces)
        guard s.lowercased() != "none" else { return nil }
        let tuples = s.split(separator: ",", omittingEmptySubsequences: false)
        let first = tuples[0].split(whereSeparator: \.isWhitespace)
        guard first.count >= 11, let native: UInt8 = hex(first[0]) else { return nil }
        func r1(_ f: ArraySlice<Substring>) -> Format? {
            let f = Array(f)
            guard let p: UInt8 = hex(f[0]), let l: UInt16 = hex(f[1]), let c: UInt64 = hex(f[2]),
                  let v: UInt64 = hex(f[3]), let h: UInt64 = hex(f[4]) else { return nil }
            return Format(codec: .h264, profiles: p, level: l, cea: c, vesa: v, hh: h)
        }
        guard let head = r1(first[2...]) else { return nil }
        var formats = [head]
        for t in tuples.dropFirst() {
            let f = t.split(whereSeparator: \.isWhitespace)
            if f.count >= 9, let x = r1(f[...]) { formats.append(x) }
        }
        return VideoFormats(native: native, formats: formats, r2: false)
    }

    /// `wfd2_video_formats`: `native codec profile level CEA VESA HH latency min-slice slice-enc frc`, further tuples
    /// after commas, `non-transcoding` at the end of the last.
    public static func wfd2VideoFormats(_ s: String) -> VideoFormats? {
        let s = s.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty, s.lowercased() != "none" else { return nil }
        let tuples = s.split(separator: ",", omittingEmptySubsequences: false)
        let first = tuples[0].split(whereSeparator: \.isWhitespace)
        guard first.count >= 11, let native: UInt8 = hex(first[0]) else { return nil }
        func r2(_ f: ArraySlice<Substring>) -> Format? {
            let f = Array(f)
            guard let c: UInt8 = hex(f[0]), let p: UInt8 = hex(f[1]), let l: UInt16 = hex(f[2]),
                  let cea: UInt64 = hex(f[3]), let v: UInt64 = hex(f[4]), let h: UInt64 = hex(f[5]) else { return nil }
            let codec: Codec
            switch c {
            case 1: codec = .h264
            case 2: codec = .h265
            default: return nil
            }
            return Format(codec: codec, profiles: p, level: l, cea: cea, vesa: v, hh: h)
        }
        var formats = r2(first[1...]).map { [$0] } ?? []
        for t in tuples.dropFirst() {
            let f = t.split(whereSeparator: \.isWhitespace)
            if f.count >= 10, let x = r2(f[...]) { formats.append(x) }
        }
        return formats.isEmpty ? nil : VideoFormats(native: native, formats: formats, r2: true)
    }

    /// H.264 levels of the WFD bitmaps (Tables 39 and 78), as `level_idc` (31 is 3.1).
    static let h264Levels = [31, 32, 40, 41, 42, 50, 51, 52]
    /// H.265 levels of Table 78, as `general_level_idc / 3` (41 is 4.1).
    static let h265Levels = [31, 40, 41, 50, 51]

    static func levels(_ c: Codec) -> [Int] { c == .h264 ? h264Levels : h265Levels }

    /// The lowest level that carries `mode` at our bit rates, as a level number like 42 (4.2).
    static func neededLevel(_ codec: Codec, _ mode: Mode) -> Int {
        switch codec {
        case .h264:
            // Macroblocks per second, the limit that decides here (H.264 Table A-1).
            let mbs = ((mode.width + 15) / 16) * ((mode.height + 15) / 16) * mode.fps
            switch mbs {
            case ...108_000: return 31
            case ...216_000: return 32
            case ...245_760: return 40
            case ...522_240: return 42
            case ...983_040: return 51
            default: return 52
            }
        case .h265:
            // Luma samples per second (H.265 Table A.8).
            switch mode.width * mode.height * mode.fps {
            case ...33_177_600: return 31
            case ...66_846_720: return 40
            case ...133_693_440: return 41
            case ...267_386_880: return 50
            default: return 51
            }
        }
    }

    /// The level a sink's bitmap says (its highest bit), as a level number; nil for a bitmap with no known bit.
    static func levelOf(_ codec: Codec, _ bitmap: UInt16) -> Int? {
        let t = levels(codec)
        return (0..<t.count).reversed().first { bitmap & (1 << $0) != 0 }.map { t[$0] }
    }

    static func levelBit(_ codec: Codec, _ level: Int) -> UInt16 {
        levels(codec).firstIndex(of: level).map { 1 << $0 } ?? 0
    }

    /// What we can send: the codecs this Mac encodes, the biggest picture we want, our frame rate.
    public struct Ours: Equatable, Sendable {
        public var codecs: [Codec]
        public var max: (Int, Int)
        /// The capture's frame rate: modes at it come first (`choose`); a lower one chosen is captured at its own rate.
        public var fps: Int
        /// Prefer CBP even where the sink takes CHP (a quirk of the sink).
        public var baselineOnly: Bool

        public init(codecs: [Codec], max: (Int, Int), fps: Int, baselineOnly: Bool = false) {
            self.codecs = codecs
            self.max = max
            self.fps = fps
            self.baselineOnly = baselineOnly
        }

        public static func == (a: Ours, b: Ours) -> Bool {
            a.codecs == b.codecs && a.max == b.max && a.fps == b.fps && a.baselineOnly == b.baselineOnly
        }
    }

    /// The format chosen for the session.
    public struct Choice: Equatable, Sendable {
        public var codec: Codec
        /// One profile bit.
        public var profile: UInt8
        /// The level used, as a level number (42 is 4.2).
        public var level: Int
        public var mode: Mode
        /// Said in `wfd2_video_formats` (the sink's R2 tuple was used).
        public var r2: Bool

        /// The value for M4: R1 `wfd_video_formats` or R2 `wfd2_video_formats`, one tuple with one mode bit.
        public var m4: String {
            let bit = UInt64(1) << UInt64(mode.bit)
            let (c, v, h) = mode.table == .cea ? (bit, UInt64(0), UInt64(0))
                : mode.table == .vesa ? (0, bit, 0) : (0, 0, bit)
            let level = WFD.levelBit(codec, self.level)
            func x(_ v: UInt64, _ w: Int) -> String { String(format: "%0\(w)llx", v) }
            if r2 {
                return "00 \(x(codec == .h264 ? 1 : 2, 2)) \(x(UInt64(profile), 2)) \(x(UInt64(level), 4)) "
                    + "\(x(c, 12)) \(x(v, 12)) \(x(h, 12)) 00 0000 0000 00 00"
            }
            return "00 00 \(x(UInt64(profile), 2)) \(x(UInt64(level), 2)) \(x(c, 8)) \(x(v, 8)) \(x(h, 8)) "
                + "00 0000 0000 00 none none"
        }
    }

    /// Below this many pixels at our frame rate, a lower rate's bigger picture is taken instead: 1280x720.
    public static let smallAtOurRate = 1280 * 720

    /// The lowest frame rate taken (24 and 25 a second judder on a screen).
    public static let minFps = 30

    /// The best format both sides have, progressive and up to `ours.max`: the most pixels at our frame rate (60: a
    /// sink buffers frames, not time, so more frames is less delay) when that is 720p or more; otherwise the most
    /// pixels at any rate from 30 up to ours, the higher rate first for the same picture (a sink that offers 1080p30
    /// but at 60 only the mandatory 640x480 gets 1080p30; 720p60 is still taken over 1080p30). H.265 only where it
    /// gives a bigger picture than H.264 does (the 4K sinks), CHP before CBP for the same picture. luchd's
    /// `proto::choose` takes the same.
    public static func choose(_ r1: VideoFormats?, _ r2: VideoFormats?, _ ours: Ours) -> Choice? {
        let atOurRate = choose(r1, r2, ours) { $0 == ours.fps }
        if let c = atOurRate, c.mode.width * c.mode.height >= smallAtOurRate { return c }
        // Below 30 of our own there is no lower rate to take (luchd's range is empty there too).
        guard ours.fps >= minFps else { return atOurRate }
        return choose(r1, r2, ours) { (minFps...ours.fps).contains($0) } ?? atOurRate
    }

    /// `choose` among the modes whose rate `rateOK` takes: the most pixels, then the higher rate, then the codec
    /// and profile.
    static func choose(_ r1: VideoFormats?, _ r2: VideoFormats?, _ ours: Ours,
                       rateOK: (Int) -> Bool) -> Choice? {
        var best: (key: (Int, Int, Int), choice: Choice)?
        for vf in [r1, r2].compactMap({ $0 }) {
            for f in vf.formats where ours.codecs.contains(f.codec) {
                guard let maxLevel = levelOf(f.codec, f.level) else { continue }
                // CHP where a tuple of its own offers it; CBP otherwise. A tuple with both bits (a Roku's, against
                // the spec's one bit) gets CBP, which is what such sinks have been seen to take (rokast).
                let profile: UInt8
                if f.codec == .h264 && f.profiles == chp && !ours.baselineOnly {
                    profile = chp
                } else if f.profiles & cbp != 0 {
                    profile = cbp
                } else {
                    continue
                }
                for mode in f.modes where !mode.interlaced && rateOK(mode.fps) && mode.width <= ours.max.0
                    && mode.height <= ours.max.1 {
                    let level = neededLevel(f.codec, mode)
                    guard level <= maxLevel else { continue }
                    // Ties: H.264 first (every sink decodes it best), then the higher profile.
                    let pref = (f.codec == .h264 ? 2 : 0) + (profile == chp ? 1 : 0)
                    let key = (mode.width * mode.height, mode.fps, pref)
                    if best.map({ key > $0.key }) ?? true {
                        best = (key, Choice(codec: f.codec, profile: profile, level: level, mode: mode, r2: vf.r2))
                    }
                }
            }
        }
        return best?.choice
    }

    // MARK: - audio and the rest of M3

    /// One tuple of `wfd_audio_codecs`: `LPCM 00000003 00`.
    public struct Audio: Equatable {
        public var format: String
        public var modes: UInt32
        public var latency: UInt8
    }

    public static func audioCodecs(_ s: String) -> [Audio] {
        s.split(separator: ",").compactMap { t in
            let f = t.split(whereSeparator: \.isWhitespace)
            guard f.count == 3, let m: UInt32 = hex(f[1]), let l: UInt8 = hex(f[2]) else { return nil }
            return Audio(format: f[0].uppercased(), modes: m, latency: l)
        }
    }

    /// LPCM 48 kHz, 16 bit, stereo: mode bit 1 of Table 43, the format every sink must play.
    public static let lpcm48k = "LPCM 00000002 00"
    /// What M4 names when we send no sound: Samsung ends the session after SETUP when M4 names no codec at all.
    public static let noSound = "AAC 00000001 00"

    /// Whether the sink plays our sound: LPCM at 48 kHz (we make no AAC).
    public static func playsLPCM(_ list: [Audio]) -> Bool {
        list.contains { $0.format == "LPCM" && $0.modes & 2 != 0 }
    }

    /// The first RTP port of `wfd_client_rtp_ports` (`RTP/AVP/UDP;unicast 19000 0 mode=play`); nil for TCP or a
    /// missing port.
    public static func rtpPort(_ s: String) -> UInt16? {
        let f = s.split(whereSeparator: \.isWhitespace)
        guard f.count >= 2, f[0].uppercased().hasPrefix("RTP/AVP/UDP"), let p = UInt16(f[1]), p != 0 else { return nil }
        return p
    }

    /// `wfd_uibc_capability`: the categories the sink would send input in ("GENERIC", "HIDC"); empty for "none".
    public static func uibcCategories(_ s: String) -> [String] {
        guard let l = s.split(separator: ";").lazy.map({ $0.trimmingCharacters(in: .whitespaces) })
            .first(where: { $0.hasPrefix("input_category_list=") }) else { return [] }
        return l.dropFirst("input_category_list=".count).split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && $0 != "none" }
    }

    /// `wfd_content_protection`: whether the sink has HDCP at all ("HDCP2.1 port=9999"); we send none either way.
    public static func hasHDCP(_ s: String) -> Bool {
        s.trimmingCharacters(in: .whitespaces).uppercased().hasPrefix("HDCP")
    }
}

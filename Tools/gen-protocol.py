#!/usr/bin/env python3
"""Generates Sources/LuchProto/ControlProtocol.swift from docs/PROTOCOL.md and the type evidence.

Field types are a consensus across the implementations: luch-android (Java opt*), luchd (Rust as_* and
json! literals), their Swift (as?), and the protocol's own JSON examples. A key that means different
things in different messages is typed per (message, field). Anything without evidence stays JSONValue.

Run from the package root:  python3 Tools/gen-protocol.py
"""
import collections
import json
import os
import re

MAX_LINE = 64 * 1024
KW = set('''do for in by at is case default class func var let if else while return switch where operator protocol
struct enum extension import static public private init deinit self super true false nil throw throws try catch
repeat guard defer fallthrough continue break associatedtype typealias subscript inout internal fileprivate open
override final lazy mutating nonmutating optional required convenience dynamic indirect prefix postfix infix as
await async actor any some'''.split())

# Per (message, field) types where one key means different things in different messages.
OVERRIDES = {
    ("pointer", "x"): "Double",
    ("pointer", "y"): "Double",
    ("ink", "width"): "Double",
    ("ink", "points"): "[?]",
    ("logs", "part"): "Int",
    ("logs", "parts"): "Int",
    ("hello", "want"): "[String]",
    ("start", "video"): "StartVideo",
    ("start", "audio"): "StartAudio",
    # `n` is the ping counter, but the pairing nonce on pair_open (luchd/src/pair.rs: as_str + unhex).
    ("ping", "n"): "Int",
    ("pong", "n"): "Int",
    ("pair_open", "n"): "String",
    # `pages` is a count in present's hello/doc_ready, an array of notes in a document.
    ("hello", "pages"): "Int",
    ("doc_ready", "pages"): "Int",
    # Counters the receiver reports (Android MirrorSession.stats: long/int).
    ("stats", "lost"): "Int",
    ("stats", "dropped"): "Int",
    ("stats", "shown_seq"): "Int",
    ("stats", "video_hold_ms"): "Int",
    ("reports", "frames_in"): "Int",
    ("reports", "rendered"): "Int",
    ("reports", "last_time"): "Int",
    # A probe is timed on the group's points clock, in microseconds (PROTOCOL.md 4k).
    ("probe", "at"): "Int",
    # media.src is a list of sources: src[0].url, src[0].mime (luchd/src/cast.rs).
    ("media", "src"): "[?]",
    # Ports are u16 in every implementation (luch-proto ready_ports: as_u64 then range check).
    ("ready", "audio_port"): "Int",
    ("ready", "video_port"): "Int",
    ("error", "audio_port"): "Int",
    ("error", "video_port"): "Int",
    # Playback speed is fractional: media_state "rate":1.0 (PROTOCOL.md 4b).
    ("media", "rate"): "Double",
    ("media_cmd", "rate"): "Double",
    ("media_state", "rate"): "Double",
    ("probe", "n"): "Int",
    ("probe_done", "src"): "String",
    ("reports", "lost"): "Int",
    ("direct", "port"): "Int",
    ("welcome", "decoders"): "[String]",
    ("welcome", "modes"): "[String]",
    ("reports_taken", "ids"): "[String]",
    ("probe_done", "played"): "[Int]",
    ("input", "devices"): "[String]",
    ("media", "headers"): "[String: String]",
    ("ink", "points"): "[Double]",
    ("media", "src"): "MediaSource",
    ("media", "subs"): "MediaSubtitle",
    ("media_state", "tracks"): "MediaTracks",
    ("media_state", "sel"): "MediaSel",
    ("reports", "items"): "ReportItem",
    ("reports", "details"): "ReportDetails",
    ("photo", "items"): "PhotoItem",
    # Caught by running luch-proto in a dummy: input.accept is a bool, ink.id is a number.
    ("input", "accept"): "Bool",
    ("ink", "id"): "Int",
    # input.area is a rect of four numbers (live dump: [0,0,1,1]); devices and can are lists of names.
    ("input", "area"): "[Double]",
    ("input_request", "devices"): "[String]",
    ("now_playing", "can"): "[String]",
}

# Keys my first catalog attributed to the wrong message: the live luchd output has no such field on
# these messages (start has rate only inside audio; media_state has no audio; reports no top-level
# audio; error no pages). See docs/PROTOCOL-LIVE.md.
REMOVE_FIELDS = {
    "start": {"rate"},
    "media_state": {"audio", "sub"},
    "reports": {"audio"},
    "error": {"pages"},
}

# Fields luchd and the Android receiver send that PROTOCOL.md's examples do not show.
EXTRA_FIELDS = {
    "ready": {"codec": "String"},
    "stats": {"thermal_headroom": "Double"},
}

# Nested structures the protocol spells out. Each becomes a struct with the same dictionary/Codable shape.
STRUCTS = {
    "MediaSource": [("url", "String"), ("mime", "String"), ("w", "Int"), ("h", "Int"), ("codec", "String")],
    "MediaSubtitle": [("id", "String"), ("url", "String"), ("mime", "String"), ("lang", "String"), ("label", "String")],
    "MediaTrack": [("id", "String"), ("lang", "String"), ("label", "String")],
    "MediaTracks": [("audio", "[MediaTrack]"), ("sub", "[MediaTrack]")],
    "MediaSel": [("audio", "String"), ("sub", "String")],
    "PhotoItem": [("url", "String"), ("mime", "String"), ("name", "String")],
    "ReportDetails": [("codec", "String"), ("width", "Int"), ("height", "Int"), ("fps", "Int"),
                      ("decoder", "String"), ("audio", "Bool"), ("frames_in", "Int"),
                      ("rendered", "Int"), ("lost", "Int")],
    "ReportItem": [("id", "String"), ("kind", "String"), ("time", "Int"), ("last_time", "Int"),
                   ("count", "Int"), ("what", "String"), ("thread", "String"), ("stack", "String"),
                   ("details", "ReportDetails"), ("app", "String"), ("android", "String"),
                   ("sdk", "Int"), ("device", "String"), ("hardware", "String"), ("signature", "String")],
}

TYPE_REF = {
    "MediaSource": "[MediaSource]?", "MediaSubtitle": "[MediaSubtitle]?", "MediaTracks": "MediaTracks?",
    "MediaSel": "MediaSel?", "PhotoItem": "[PhotoItem]?", "ReportDetails": "ReportDetails?",
    "ReportItem": "[ReportItem]?", "[String]": "[String]?", "[Int]": "[Int]?",
    "[Double]": "[Double]?", "[String: String]": "[String: String]?",
}

ENC_REF = {
    "MediaSource": ".array(v.map { .object($0.dictionary) })",
    "MediaSubtitle": ".array(v.map { .object($0.dictionary) })",
    "MediaTracks": ".object(v.dictionary)",
    "MediaSel": ".object(v.dictionary)",
    "PhotoItem": ".array(v.map { .object($0.dictionary) })",
    "ReportDetails": ".object(v.dictionary)",
    "ReportItem": ".array(v.map { .object($0.dictionary) })",
    "[String]": ".array(v.map { .string($0) })",
    "[Int]": ".array(v.map { .int($0) })",
    "[Double]": ".array(v.map { .double($0) })",
    "[String: String]": ".object(v.mapValues { .string($0) })",
}

DEC_REF = {
    "MediaSource": "[MediaSource]", "MediaSubtitle": "[MediaSubtitle]", "MediaTracks": "MediaTracks",
    "MediaSel": "MediaSel", "PhotoItem": "[PhotoItem]", "ReportDetails": "ReportDetails",
    "ReportItem": "[ReportItem]", "[String]": "[String]", "[Int]": "[Int]",
    "[Double]": "[Double]", "[String: String]": "[String: String]",
}



STYPE = {
    "String": "String?",
    "Int": "Int?",
    "Bool": "Bool?",
    "Double": "Double?",
    "[?]": "[JSONValue]?",
    "Object": "[String: JSONValue]?",
    "[String]": "[String]?",
    "StartVideo": "StartVideoPayload?",
    "StartAudio": "StartAudioPayload?",
}
STYPE.update(TYPE_REF)

ENCODE = {
    "String": ".string(v)",
    "Int": ".int(v)",
    "Bool": ".bool(v)",
    "Double": ".double(v)",
    "[?]": ".array(v)",
    "Object": ".object(v)",
    "[String]": ".array(v.map { .string($0) })",
    "StartVideo": ".object(v.dictionary)",
    "StartAudio": ".object(v.dictionary)",
}
ENCODE.update(ENC_REF)

DECODE_TYPE = {
    "StartVideo": "StartVideoPayload",
    "StartAudio": "StartAudioPayload",
    "[String]": "[String]",
    "[?]": "[JSONValue]",
    "Object": "[String: JSONValue]",
}
DECODE_TYPE.update(DEC_REF)



def load_types():
    with open(".superpowers/key-types.json", encoding="utf-8") as f:
        return json.load(f)


def catalog():
    txt = open("docs/PROTOCOL.md", encoding="utf-8").read()
    lines = txt.split("\n")
    cat = collections.defaultdict(set)
    for i, line in enumerate(lines):
        for m in re.finditer(r'"t"\s*:\s*"([a-z_]+)"', line):
            t = m.group(1)
            for k in re.findall(r'"([a-z_0-9]+)"\s*:', line):
                cat[t].add(k)
            if "{" in line:
                depth = line.count("{") - line.count("}")
                j = i + 1
                while depth > 0 and j < len(lines):
                    depth += lines[j].count("{") - lines[j].count("}")
                    for k in re.findall(r'"([a-z_0-9]+)"\s*:', lines[j]):
                        cat[t].add(k)
                    j += 1
    return cat



def emit_structs():
    out = []
    for name, fields in STRUCTS.items():
        out.append(f"/// A nested structure of the protocol: `{name}`.")
        out.append(f"public struct {name}: Codable, Sendable, Equatable {{")
        for f, t in fields:
            out.append(f"    public var {f}: {t}?")
        out.append("    public var extra: [String: JSONValue] = [:]")
        args = ", ".join(f"{f}: {t}? = nil" for f, t in fields)
        out.append(f"    public init({args}) {{")
        for f, _ in fields:
            out.append(f"        self.{f} = {f}")
        out.append("    }")
        known = ", ".join(f'"{f}"' for f, _ in fields)
        out.append(f"    private static let known: Set<String> = [{known}]")
        out.append("    public var dictionary: [String: JSONValue] {")
        out.append("        var d = extra")
        for f, t in fields:
            if t == "String":
                out.append(f'        if let v = {f} {{ d["{f}"] = .string(v) }}')
            elif t == "Int":
                out.append(f'        if let v = {f} {{ d["{f}"] = .int(v) }}')
            elif t == "Bool":
                out.append(f'        if let v = {f} {{ d["{f}"] = .bool(v) }}')
            elif t.startswith("[") and t.endswith("]"):
                inner = t[1:-1]
                out.append(f'        if let v = {f} {{ d["{f}"] = .array(v.map {{ .object($0.dictionary) }}) }}')
            else:
                out.append(f'        if let v = {f} {{ d["{f}"] = .object(v.dictionary) }}')
        out.append("        return d")
        out.append("    }")
        out.append("    public init(from decoder: Decoder) throws {")
        out.append("        let c = try decoder.singleValueContainer()")
        out.append("        let d = try c.decode([String: JSONValue].self)")
        out.append("        extra = d.filter { !Self.known.contains($0.key) }")
        for f, t in fields:
            out.append(f'        self.{f} = d["{f}"]?.decode({t}.self)')
        out.append("    }")
        out.append("    public func encode(to encoder: Encoder) throws {")
        out.append("        var c = encoder.singleValueContainer()")
        out.append("        try c.encode(dictionary)")
        out.append("    }")
        out.append("}")
        out.append("")
    return out

def camel(t):
    return "".join(p.capitalize() for p in t.split("_"))


def case(t):
    c = camel(t)
    return c[0].lower() + c[1:]


def nm(f):
    g = f.replace("-", "_")
    return f"`{g}`" if g in KW else g


def main():
    kt = load_types()
    cat = catalog()

    def ty(t, f):
        return OVERRIDES.get((t, f)) or EXTRA_FIELDS.get(t, {}).get(f) or kt.get(f)

    def typ(t, f):
        v = ty(t, f)
        return STYPE[v] if v else "JSONValue?"

    def enc(t, f):
        return ENCODE.get(ty(t, f), "v")

    def dec(t, f):
        v = ty(t, f)
        if not v:
            return "JSONValue"
        return DECODE_TYPE.get(v, v)

    out = ['''// The control protocol as a typed, Codable, Sendable model — PROTOCOL.md, all 51 message types.
// Generated by Tools/gen-protocol.py; field types come from the implementations (see docs/PROTOCOL-TYPES.md).
// Fields with no evidence in any implementation stay `JSONValue`; unknown keys survive a round trip.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Every message type the protocol names (PROTOCOL.md 3, 4a-4m, 5, 6).
public enum MessageType: String, Codable, Sendable, CaseIterable {''']
    out += [f'    case {case(t)} = "{t}"' for t in sorted(cat)]
    out += ['''}

/// A message the protocol does not know: kept as fields so a newer peer can still be read.
public struct UnknownMessage: Codable, Sendable, Equatable {
    public let fields: [String: JSONValue]
    public init(fields: [String: JSONValue]) { self.fields = fields }
}

/// The `video` object of `start` (PROTOCOL.md 4): the codec and the picture the sender picked.
/// Same shape as `luch-proto`'s `Video` (codec as in `decoders`: "video/hevc", "video/avc").
public struct StartVideoPayload: Codable, Sendable, Equatable {
    public var codec: String?
    public var width: Int?
    public var height: Int?
    public var fps: Int?
    public var extra: [String: JSONValue] = [:]

    public init(codec: String? = nil, width: Int? = nil, height: Int? = nil, fps: Int? = nil) {
        self.codec = codec
        self.width = width
        self.height = height
        self.fps = fps
    }

    private static let known: Set<String> = ["codec", "width", "height", "fps"]

    public var dictionary: [String: JSONValue] {
        var d = extra
        if let codec { d["codec"] = .string(codec) }
        if let width { d["width"] = .int(width) }
        if let height { d["height"] = .int(height) }
        if let fps { d["fps"] = .int(fps) }
        return d
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        let d = try c.decode([String: JSONValue].self)
        extra = d.filter { !Self.known.contains($0.key) }
        codec = d["codec"]?.string
        width = d["width"]?.decode(Int.self)
        height = d["height"]?.decode(Int.self)
        fps = d["fps"]?.decode(Int.self)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(dictionary)
    }
}

/// The `audio` object of `start` (PROTOCOL.md 4): Opus, 48 kHz, the sender's frame.
public struct StartAudioPayload: Codable, Sendable, Equatable {
    public var codec: String?
    public var rate: Int?
    public var channels: Int?
    public var frame_ms: Int?
    public var extra: [String: JSONValue] = [:]

    public init(codec: String? = nil, rate: Int? = nil, channels: Int? = nil, frame_ms: Int? = nil) {
        self.codec = codec
        self.rate = rate
        self.channels = channels
        self.frame_ms = frame_ms
    }

    private static let known: Set<String> = ["codec", "rate", "channels", "frame_ms"]

    public var dictionary: [String: JSONValue] {
        var d = extra
        if let codec { d["codec"] = .string(codec) }
        if let rate { d["rate"] = .int(rate) }
        if let channels { d["channels"] = .int(channels) }
        if let frame_ms { d["frame_ms"] = .int(frame_ms) }
        return d
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        let d = try c.decode([String: JSONValue].self)
        extra = d.filter { !Self.known.contains($0.key) }
        codec = d["codec"]?.string
        rate = d["rate"]?.decode(Int.self)
        channels = d["channels"]?.decode(Int.self)
        frame_ms = d["frame_ms"]?.decode(Int.self)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(dictionary)
    }
}

/// One message of the protocol: every type has its own payload struct.
public enum Message: Codable, Sendable, Equatable {''']
    out += [f'    case {case(t)}({camel(t)}Payload)' for t in sorted(cat)]
    out += ['    case unknown(UnknownMessage)\n', '    public var type: String {', '        switch self {']
    out += [f'        case .{case(t)}: return "{t}"' for t in sorted(cat)]
    out += ['        case let .unknown(u): return u.fields["t"]?.string ?? ""', '        }\n    }\n']
    out += ['''    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        let fields = try c.decode([String: JSONValue].self)
        let t = fields["t"]?.string ?? ""
        switch t {''']
    out += [f'        case "{t}": self = .{case(t)}(try {camel(t)}Payload(from: decoder))' for t in sorted(cat)]
    out += ['''        default: self = .unknown(UnknownMessage(fields: fields))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(dictionary)
    }

    /// The flat object of the wire form: the payload's fields plus `t`.
    public var dictionary: [String: JSONValue] {
        var fields: [String: JSONValue]
        switch self {''']
    out += [f'        case let .{case(t)}(p): fields = p.dictionary' for t in sorted(cat)]
    out += ['''        case let .unknown(u): fields = u.fields
        }
        fields["t"] = .string(type)
        return fields
    }
}

''']
    for t in sorted(cat):
        fs = sorted((set(f for f in cat[t] if f != "t") | set(EXTRA_FIELDS.get(t, {})))
                    - REMOVE_FIELDS.get(t, set()))
        name = camel(t) + "Payload"
        out.append(f'/// `{t}`.')
        out.append(f'public struct {name}: Codable, Sendable, Equatable {{')
        out.append('    /// Unknown keys the peer sent, kept for a round trip.')
        out.append('    public var extra: [String: JSONValue] = [:]')
        for f in fs:
            out.append(f'    public var {nm(f)}: {typ(t, f)}')
        if fs:
            args = ", ".join(f'{nm(f)}: {typ(t, f)} = nil' for f in fs)
            out.append(f'    public init({args}) {{')
            for f in fs:
                out.append(f'        self.{nm(f)} = {nm(f)}')
            out.append('    }')
        else:
            out.append('    public init() {}')
        out.append('')
        out.append('    private static let known: Set<String> = [' + ", ".join(f'"{f}"' for f in fs) + ']')
        out.append('')
        out.append('    public var dictionary: [String: JSONValue] {')
        out.append('        var d = extra')
        for f in fs:
            out.append(f'        if let v = {nm(f)} {{ d["{f}"] = {enc(t, f)} }}')
        out.append('        return d\n    }\n')
        out.append('    public init(from decoder: Decoder) throws {')
        out.append('        let c = try decoder.singleValueContainer()')
        out.append('        let d = try c.decode([String: JSONValue].self)')
        out.append('        self.extra = d.filter { !Self.known.contains($0.key) && $0.key != "t" }')
        for f in fs:
            out.append(f'        self.{nm(f)} = d["{f}"]?.decode({dec(t, f)}.self)')
        out.append('    }\n')
        out.append('    public func encode(to encoder: Encoder) throws {')
        out.append('        var c = encoder.singleValueContainer()')
        out.append('        try c.encode(dictionary)')
        out.append('    }\n}')

    text = "\n".join(out)
    text = text.replace("/// One message of the protocol",
                        "\n".join(emit_structs()) + "/// One message of the protocol", 1)
    path = "Sources/LuchProto/ControlProtocol.swift"
    with open(path, "w") as f:
        f.write(text)
    print(f"wrote {path}: {len(cat)} message types")


if __name__ == "__main__":
    main()

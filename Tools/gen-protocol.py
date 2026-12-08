#!/usr/bin/env python3
"""Generates Sources/LuchProto/ControlProtocol.swift from docs/PROTOCOL.md, protocol/schema and the type evidence.

The messages protocol/schema writes down (luch-android's JSON Schemas, copied here with its sync.sh) take their fields
and types from it, nested objects included: SCHEMA_MESSAGES. The others come from the evidence below.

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
    # The mode the screen really shows (PROTOCOL.md 4a, 5), as `current`.
    ("display", "output"): "String",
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
    # How far the sound trails the picture; `audio_latency_ms` beside it is arrival to ear (PROTOCOL.md 3).
    ("stats", "audio_after_video_ms"): "Int",
    # The sound's own numbers, the same names on every receiver plus each one's own (PROTOCOL.md 4, sound stats).
    ("stats", "audio"): "Object",
    # How far into the photo up the TV looks: fractions and a factor (PROTOCOL.md 4a).
    ("photo_view", "zoom"): "Double",
    ("photo_view", "cx"): "Double",
    ("photo_view", "cy"): "Double",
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
    # `media_cmd.by` is seconds to skip, negative back (PROTOCOL.md 4b), not `stop.by`'s word.
    ("media_cmd", "by"): "Double",
    # `volume.step` is 1 or -1 (PROTOCOL.md 4d), not `pair.step`'s word.
    ("volume", "step"): "Int",
    # `accept` is what this sender can inject now, a list of kinds (PROTOCOL.md 4i: "accept":["touch","pointer",…]).
    ("input", "accept"): "[String]",
    # Caught by running luch-proto in a dummy: ink.id is a number.
    ("ink", "id"): "Int",
    # input.area is a rect of four numbers (live dump: [0,0,1,1]); devices and can are lists of names.
    ("input", "area"): "[Double]",
    ("input_request", "devices"): "[String]",
    # Sealed input (PROTOCOL.md 4i, version 1): the grant says the sender takes it.
    ("input", "sealed"): "Bool",
    ("now_playing", "can"): "[String]",
}

# Keys my first catalog attributed to the wrong message: the live luchd output has no such field on
# these messages (start has rate only inside audio; media_state has no audio; reports no top-level
# audio; error no pages). See docs/PROTOCOL-LIVE.md.
REMOVE_FIELDS = {
    # Only inside `video` and `audio` (protocol/schema/start.json); PROTOCOL.md's example lines put them nearby.
    "start": {"rate", "channels", "codec", "fps", "frame_ms", "height", "width", "sync"},
    "media_state": {"audio", "sub"},
    "reports": {"audio"},
    "error": {"pages"},
}

# Fields luchd and the Android receiver send that PROTOCOL.md's examples do not show.
# The nested blocks of `stats` (PROTOCOL.md 4k, "Stats") and of `start` (its `group`, 4k) are spelled out in prose
# rather than in the message examples, so they are named here.
EXTRA_FIELDS = {
    "ready": {"codec": "String"},
    # `stats` carries the device's state too, event-driven (PROTOCOL.md 5).
    "stats": {"thermal_headroom": "Double", "need_ms": "Double", "sync_err_ms": "Double",
              "clock": "StatsClock", "out": "StatsOut", "battery": "Int", "charging": "Bool",
              "thermal": "String", "power_save": "Bool", "interactive": "Bool"},
    "start": {"group": "StartGroup", "watch_device": "Bool"},
    # The sender's own "it stopped" state carries why (CastSession, the TVs): receivers send `stop.reason`, not this.
    "media_state": {"reason": "String"},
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
    # `start.group`, the block a receiver of a group plays by (PROTOCOL.md 4k).
    "StartGroup": [("id", "String"), ("timeline", "Int"), ("role", "String"), ("mode", "String"),
                   ("tolerance_ms", "Double"), ("offset_ms", "Double")],
    # What a receiver of a group reports in its `stats` (PROTOCOL.md 4k, "Stats").
    "StatsClock": [("err_us", "Double")],
    "StatsOut": [("audio_ms", "Double"), ("video_ms", "Double"), ("video_pts_ms", "Double"),
                 ("video_err_ms", "Double"), ("route", "String")],
    # The `welcome`'s blocks (Hardware, HardwareDisplay, Bench...) come from protocol/schema/welcome.json.
}

TYPE_REF = {
    "MediaSource": "[MediaSource]?", "MediaSubtitle": "[MediaSubtitle]?", "MediaTracks": "MediaTracks?",
    "MediaSel": "MediaSel?", "PhotoItem": "[PhotoItem]?", "ReportDetails": "ReportDetails?",
    "ReportItem": "[ReportItem]?", "[String]": "[String]?", "[Int]": "[Int]?",
    "[Double]": "[Double]?", "[String: String]": "[String: String]?",
    "StartGroup": "StartGroup?", "StatsClock": "StatsClock?", "StatsOut": "StatsOut?",
    "Hardware": "Hardware?", "Bench": "Bench?", "Limits": "Limits?", "WelcomeSync": "WelcomeSync?",
    "VolumePayload": "VolumePayload?",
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
    "StartGroup": ".object(v.dictionary)", "StatsClock": ".object(v.dictionary)",
    "StatsOut": ".object(v.dictionary)", "Hardware": ".object(v.dictionary)", "Bench": ".object(v.dictionary)",
    "Limits": ".object(v.dictionary)", "WelcomeSync": ".object(v.dictionary)",
    "VolumePayload": ".object(v.dictionary)",
}

DEC_REF = {
    "MediaSource": "[MediaSource]", "MediaSubtitle": "[MediaSubtitle]", "MediaTracks": "MediaTracks",
    "MediaSel": "MediaSel", "PhotoItem": "[PhotoItem]", "ReportDetails": "ReportDetails",
    "ReportItem": "[ReportItem]", "[String]": "[String]", "[Int]": "[Int]",
    "[Double]": "[Double]", "[String: String]": "[String: String]",
    "StartGroup": "StartGroup", "StatsClock": "StatsClock", "StatsOut": "StatsOut",
    "Hardware": "Hardware", "Bench": "Bench", "Limits": "Limits", "WelcomeSync": "WelcomeSync",
    "VolumePayload": "VolumePayload",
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



# ---- protocol/schema ----

SCHEMA_DIR = "protocol/schema"
# Messages whose fields and types come from protocol/schema.
SCHEMA_MESSAGES = ["welcome", "hello", "display", "error"]
# The Swift name of each object the schemas name (their `title`): the names this model had before the schemas.
SWIFT_TYPES = {
    "Hardware": "Hardware", "Display": "HardwareDisplay", "Device": "HardwareDevice", "VideoDecoder": "VideoDecoder",
    "Bench": "Bench", "BenchResult": "BenchResult", "Limits": "Limits", "WelcomeSync": "WelcomeSync",
    # The same block a `volume` message answers with (PROTOCOL.md 4d): that message's payload.
    "Volume": "VolumePayload",
}
# Already generated as a message's payload.
NOT_EMITTED = {"VolumePayload"}
# JSON names that are no Swift names.
SWIFT_FIELDS = {"1080p60": "p1080_60", "1080p120": "p1080_120", "2160p30": "p2160_30", "2160p60": "p2160_60",
                "10bit": "ten_bit"}
# What older peers sent that a field still reads (protocol/legacy): Swift turning the JSONValue `v` into the field.
LEGACY = {
    # Mac and Windows receivers before 0.7: a Boolean. false is none, true HDR10, which every HDR screen shows.
    ("HardwareDisplay", "hdr"): 'if case let .bool(b) = v { return b ? ["hdr10"] : [] }; return v.decode([String].self)',
}
SCALARS = {"string": "String", "integer": "Int", "number": "Double", "boolean": "Bool"}


def load_schema(name):
    with open(os.path.join(SCHEMA_DIR, name + ".json"), encoding="utf-8") as f:
        return json.load(f)


class SchemaTypes:
    """Swift types for the properties of a message's schema, and the nested structs they need, in order."""

    def __init__(self):
        self.common = load_schema("common")
        self.structs = collections.OrderedDict()

    def target(self, ref, root):
        if ref.startswith("#/$defs/"):
            return root["$defs"][ref[len("#/$defs/"):]], root
        if ref.startswith("common.json#/$defs/"):
            return self.common["$defs"][ref[len("common.json#/$defs/"):]], self.common
        raise SystemExit(f"unknown $ref {ref}")

    def type_of(self, node, root):
        """The Swift type of a value this schema node describes."""
        if "$ref" in node:
            target, troot = self.target(node["$ref"], root)
            if "title" in target:
                return self.struct(target, troot)
            return self.type_of(target, troot)
        if "oneOf" in node or "anyOf" in node:
            alts = [a for a in node.get("oneOf", node.get("anyOf")) if a.get("type") != "null"]
            types = {self.type_of(a, root) for a in alts}
            if len(types) != 1:
                raise SystemExit(f"no one Swift type for {node}")
            return types.pop()
        if "const" in node:
            return {bool: "Bool", str: "String", int: "Int"}[type(node["const"])]
        if "enum" in node:
            kinds = {type(v) for v in node["enum"]}
            return {frozenset([str]): "String", frozenset([int]): "Int"}[frozenset(kinds)]
        t = node.get("type")
        if t in SCALARS:
            return SCALARS[t]
        if t == "array":
            return "[" + self.type_of(node["items"], root) + "]"
        if t == "object" and isinstance(node.get("additionalProperties"), dict) and "properties" not in node:
            return "[String: " + self.type_of(node["additionalProperties"], root) + "]"
        raise SystemExit(f"no Swift type for {node}")

    def struct(self, node, root):
        """A titled object: its struct, made once."""
        name = SWIFT_TYPES[node["title"]]
        if name in self.structs or name in NOT_EMITTED:
            return name
        self.structs[name] = None  # taken, for an object that holds itself
        self.structs[name] = self.fields(node, root, name)
        return name

    def fields(self, node, root, owner):
        """[(json name, swift name, swift type)] of an object, or of every object of a oneOf, and its map of
        patternProperties as (prefix, swift type) or None."""
        props = collections.OrderedDict()
        for alt in node.get("oneOf", [node]):
            for k, sub in alt.get("properties", {}).items():
                if k != "t":
                    props.setdefault(k, sub)
        out = [(k, SWIFT_FIELDS.get(k, k), self.type_of(sub, root)) for k, sub in props.items()]
        results = None
        for pattern, sub in node.get("patternProperties", {}).items():
            results = (pattern.lstrip("^"), self.type_of(sub, root))
        return out, results


def encode_expr(t):
    """How a field of Swift type `t` in `v` becomes a JSONValue."""
    if t in ("String", "Int", "Double", "Bool"):
        return "." + t.lower() + "(v)"
    if t.startswith("[String: "):
        inner = t[len("[String: "):-1]
        return ".object(v.mapValues { " + encode_expr(inner).replace("(v)", "($0)").replace("v.dictionary", "$0.dictionary") + " })"
    if t.startswith("["):
        inner = t[1:-1]
        return ".array(v.map { " + encode_expr(inner).replace("(v)", "($0)").replace("v.dictionary", "$0.dictionary") + " })"
    return ".object(v.dictionary)"


def emit_schema_struct(name, spec, doc, payload=False):
    fields, results = spec
    out = [f"/// {doc}", f"public struct {name}: Codable, Sendable, Equatable {{"]
    if payload:
        out.append("    /// Unknown keys the peer sent, kept for a round trip.")
    out.append("    public var extra: [String: JSONValue] = [:]")
    fields = sorted(fields, key=lambda f: f[0]) if payload else fields
    for _, sw, t in fields:
        out.append(f"    public var {nm(sw)}: {t}?")
    if results:
        out.append(f"    /// Keyed by `{results[0]}...` (patternProperties).")
        out.append(f"    public var results: [String: {results[1]}] = [:]")
    args = ", ".join(f"{nm(sw)}: {t}? = nil" for _, sw, t in fields)
    if results:
        args += (", " if args else "") + f"results: [String: {results[1]}] = [:]"
    out.append(f"    public init({args}) {{")
    for _, sw, _ in fields:
        out.append(f"        self.{nm(sw)} = {nm(sw)}")
    if results:
        out.append("        self.results = results")
    out.append("    }")
    known = ", ".join(f'"{j}"' for j, _, _ in fields)
    out.append(f"    private static let known: Set<String> = [{known}]")
    out.append("    public var dictionary: [String: JSONValue] {")
    out.append("        var d = extra")
    if results:
        out.append("        for (k, v) in results { d[k] = " + encode_expr(results[1]) + " }")
    for j, sw, t in fields:
        out.append(f'        if let v = {nm(sw)} {{ d["{j}"] = {encode_expr(t)} }}')
    out.append("        return d")
    out.append("    }")
    out.append("    public init(from decoder: Decoder) throws {")
    out.append("        let c = try decoder.singleValueContainer()")
    out.append("        let d = try c.decode([String: JSONValue].self)")
    skip = ' && $0.key != "t"' if payload else ""
    if results:
        skip += f' && !$0.key.hasPrefix("{results[0]}")'
        out.append(f'        results = d.filter {{ $0.key.hasPrefix("{results[0]}") }}'
                   f".compactMapValues {{ $0.decode({results[1]}.self) }}")
    out.append(f"        extra = d.filter {{ !Self.known.contains($0.key){skip} }}")
    for j, sw, t in fields:
        legacy = LEGACY.get((name, j))
        if legacy:
            out.append(f'        self.{nm(sw)} = d["{j}"].flatMap {{ v -> {t}? in {legacy} }}')
        else:
            out.append(f'        self.{nm(sw)} = d["{j}"]?.decode({t}.self)')
    out.append("    }")
    out.append("    public func encode(to encoder: Encoder) throws {")
    out.append("        var c = encoder.singleValueContainer()")
    out.append("        try c.encode(dictionary)")
    out.append("    }")
    out.append("}")
    out.append("")
    return out


def schema_model():
    """The payloads of SCHEMA_MESSAGES and the structs they need, from protocol/schema."""
    types = SchemaTypes()
    payloads = {}
    for t in SCHEMA_MESSAGES:
        root = load_schema(t)
        payloads[t] = types.fields(root, root, t)
    return payloads, types.structs


def load_types():
    with open("Tools/key-types.json", encoding="utf-8") as f:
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



def emit_structs(schema_structs):
    out = []
    for name, spec in schema_structs.items():
        out += emit_schema_struct(name, spec, f"A nested structure of the protocol (protocol/schema): `{name}`.")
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
            elif t == "Double":
                out.append(f'        if let v = {f} {{ d["{f}"] = .double(v) }}')
            elif t.startswith("[") and t.endswith("]"):
                inner = t[1:-1]
                scalar = {"String": ".string", "Int": ".int", "Double": ".double"}.get(inner)
                if scalar:
                    out.append(f'        if let v = {f} {{ d["{f}"] = .array(v.map {{ {scalar}($0) }}) }}')
                else:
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
// Generated by Tools/gen-protocol.py: welcome, hello, display and error from protocol/schema (luch-android's JSON
// Schemas), the other messages' field types from the implementations (see docs/PROTOCOL-TYPES.md).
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
    /// The receiver's decoder asked to run flat out (an experiment of the receiver's).
    public var operating_rate: Bool?
    public var extra: [String: JSONValue] = [:]

    public init(codec: String? = nil, width: Int? = nil, height: Int? = nil, fps: Int? = nil,
                operating_rate: Bool? = nil) {
        self.codec = codec
        self.width = width
        self.height = height
        self.fps = fps
        self.operating_rate = operating_rate
    }

    private static let known: Set<String> = ["codec", "width", "height", "fps", "operating_rate"]

    public var dictionary: [String: JSONValue] {
        var d = extra
        if let codec { d["codec"] = .string(codec) }
        if let width { d["width"] = .int(width) }
        if let height { d["height"] = .int(height) }
        if let fps { d["fps"] = .int(fps) }
        if let operating_rate { d["operating_rate"] = .bool(operating_rate) }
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
        operating_rate = d["operating_rate"]?.decode(Bool.self)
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
    /// The receiver holds each picture back to match its sound (PROTOCOL.md 4, "Audio modes").
    public var sync: Bool?
    public var extra: [String: JSONValue] = [:]

    public init(codec: String? = nil, rate: Int? = nil, channels: Int? = nil, frame_ms: Int? = nil,
                sync: Bool? = nil) {
        self.codec = codec
        self.rate = rate
        self.channels = channels
        self.frame_ms = frame_ms
        self.sync = sync
    }

    private static let known: Set<String> = ["codec", "rate", "channels", "frame_ms", "sync"]

    public var dictionary: [String: JSONValue] {
        var d = extra
        if let codec { d["codec"] = .string(codec) }
        if let rate { d["rate"] = .int(rate) }
        if let channels { d["channels"] = .int(channels) }
        if let frame_ms { d["frame_ms"] = .int(frame_ms) }
        if let sync { d["sync"] = .bool(sync) }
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
        sync = d["sync"]?.decode(Bool.self)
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
    schema_payloads, schema_structs = schema_model()
    payload_fields = 0
    for t in sorted(cat):
        if t in schema_payloads:
            payload_fields += len(schema_payloads[t][0])
            out += emit_schema_struct(camel(t) + "Payload", schema_payloads[t],
                                      f"`{t}` (protocol/schema/{t}.json).", payload=True)[:-1]
            continue
        fs = sorted((set(f for f in cat[t] if f != "t") | set(EXTRA_FIELDS.get(t, {})))
                    - REMOVE_FIELDS.get(t, set()))
        payload_fields += len(fs)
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
                        "\n".join(emit_structs(schema_structs)) + "/// One message of the protocol", 1)
    path = "Sources/LuchProto/ControlProtocol.swift"
    with open(path, "w") as f:
        f.write(text)
    nested = sum(len(f) for f in STRUCTS.values()) + sum(len(f[0]) for f in schema_structs.values())
    print(f"wrote {path}: {len(cat)} message types, {len(cat)} payload field lists, "
          f"{payload_fields} payload fields, {nested} nested-structure fields, "
          f"{len(STRUCTS) + len(schema_structs)} nested structures")


if __name__ == "__main__":
    main()

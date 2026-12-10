// A JSON Schema (draft 2020-12) validator for protocol/schema, knowing exactly the keywords protocol/check.py lets
// the schemas use (protocol/README.md): enough to check what this app sends without a library. SchemaTests sees it
// agree with check.py on every example, wrong message and older version's message.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto

struct SchemaValidator {
    /// protocol/ at the top of the package.
    static let protocolDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("protocol")

    private let schemas: [String: JSONValue]

    init(dir: URL = SchemaValidator.protocolDir.appendingPathComponent("schema")) throws {
        var all: [String: JSONValue] = [:]
        for file in try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        where file.pathExtension == "json" {
            all[file.deletingPathExtension().lastPathComponent] = try Self.read(file)
        }
        schemas = all
    }

    static func read(_ file: URL) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: file))
    }

    /// What is wrong with `value` as a `message` ("welcome"): one line per fault; empty when it validates.
    func errors(_ message: String, _ value: JSONValue) -> [String] {
        guard let schema = schemas[message] else { return ["no schema for \(message)"] }
        var out: [String] = []
        check(schema, value, root: message, at: "", &out)
        return out
    }

    private func check(_ s: JSONValue, _ v: JSONValue, root: String, at: String, _ out: inout [String]) {
        guard case let .object(k) = s else {
            if case .bool(false) = s { out.append("\(at): not allowed") }
            return
        }
        if let ref = k["$ref"]?.string {
            let (file, path) = ref.hasPrefix("#") ? (root, ref) : (String(ref.split(separator: "#")[0].dropLast(5)),
                                                                     "#" + (ref.split(separator: "#").last ?? ""))
            var node = schemas[file] ?? .null
            for part in path.dropFirst(2).split(separator: "/") { node = node.object?[String(part)] ?? .null }
            check(node, v, root: file, at: at, &out)
        }
        if let t = k["type"], !Self.types(t).contains(where: { Self.isType(v, $0) }) {
            out.append("\(at): \(Self.describe(v)) is not of type \(Self.types(t).joined(separator: "/"))")
        }
        if let c = k["const"], !Self.same(c, v) { out.append("\(at): \(Self.describe(v)) is not \(Self.describe(c))") }
        if let e = k["enum"]?.array, !e.contains(where: { Self.same($0, v) }) {
            out.append("\(at): \(Self.describe(v)) is not one of \(Self.describe(.array(e)))")
        }
        if case let .string(str) = v {
            if let p = k["pattern"]?.string, str.range(of: p, options: .regularExpression) == nil {
                out.append("\(at): \"\(str)\" does not match \(p)")
            }
            if let n = k["minLength"]?.int, str.count < n { out.append("\(at): shorter than \(n)") }
            if let n = k["maxLength"]?.int, str.count > n { out.append("\(at): longer than \(n)") }
        }
        if let n = Self.number(v) {
            if let m = k["minimum"].flatMap(Self.number), n < m { out.append("\(at): \(n) < \(m)") }
            if let m = k["maximum"].flatMap(Self.number), n > m { out.append("\(at): \(n) > \(m)") }
            if let m = k["exclusiveMinimum"].flatMap(Self.number), n <= m { out.append("\(at): \(n) <= \(m)") }
        }
        if case let .object(o) = v {
            for r in k["required"]?.array ?? [] where o[r.string ?? ""] == nil {
                out.append("\(at): \(r.string ?? "") is required")
            }
            let props = k["properties"]?.object ?? [:]
            let patterns = k["patternProperties"]?.object ?? [:]
            for (key, value) in o {
                var matched = false
                if let p = props[key] {
                    matched = true
                    check(p, value, root: root, at: "\(at)/\(key)", &out)
                }
                for (pattern, p) in patterns where key.range(of: pattern, options: .regularExpression) != nil {
                    matched = true
                    check(p, value, root: root, at: "\(at)/\(key)", &out)
                }
                if !matched, let more = k["additionalProperties"] {
                    if case .bool(false) = more {
                        out.append("\(at): \(key) is not allowed")
                    } else {
                        check(more, value, root: root, at: "\(at)/\(key)", &out)
                    }
                }
                if let names = k["propertyNames"] { check(names, .string(key), root: root, at: "\(at)/\(key)", &out) }
            }
        }
        if case let .array(a) = v {
            if let items = k["items"] {
                for (i, item) in a.enumerated() { check(items, item, root: root, at: "\(at)/\(i)", &out) }
            }
            if let n = k["minItems"]?.int, a.count < n { out.append("\(at): fewer than \(n) items") }
            if let n = k["maxItems"]?.int, a.count > n { out.append("\(at): more than \(n) items") }
            if k["uniqueItems"]?.bool == true {
                for i in a.indices where a[..<i].contains(where: { Self.same($0, a[i]) }) {
                    out.append("\(at)/\(i): a repeat")
                }
            }
        }
        let passes = { (sub: JSONValue) -> Bool in
            var e: [String] = []
            check(sub, v, root: root, at: at, &e)
            return e.isEmpty
        }
        if let all = k["allOf"]?.array { for sub in all { check(sub, v, root: root, at: at, &out) } }
        if let any = k["anyOf"]?.array, !any.contains(where: passes) { out.append("\(at): matches none of anyOf") }
        if let one = k["oneOf"]?.array {
            let n = one.filter(passes).count
            if n != 1 { out.append("\(at): matches \(n) of oneOf, not one") }
        }
        if let not = k["not"], passes(not) { out.append("\(at): matches what it must not") }
        if let cond = k["if"], passes(cond), let then = k["then"] { check(then, v, root: root, at: at, &out) }
    }

    private static func types(_ t: JSONValue) -> [String] {
        if let s = t.string { return [s] }
        return t.array?.compactMap(\.string) ?? []
    }

    private static func number(_ v: JSONValue) -> Double? {
        switch v {
        case let .int(i): return Double(i)
        case let .double(d): return d
        default: return nil
        }
    }

    private static func isType(_ v: JSONValue, _ t: String) -> Bool {
        switch (t, v) {
        case ("null", .null), ("boolean", .bool), ("string", .string), ("array", .array), ("object", .object),
             ("integer", .int), ("number", .int), ("number", .double): return true
        case let ("integer", .double(d)): return d.rounded() == d
        default: return false
        }
    }

    /// Equal as JSON: 2 and 2.0 are the same number.
    private static func same(_ a: JSONValue, _ b: JSONValue) -> Bool {
        if let x = number(a), let y = number(b) { return x == y }
        switch (a, b) {
        case let (.array(x), .array(y)): return x.count == y.count && zip(x, y).allSatisfy { same($0, $1) }
        case let (.object(x), .object(y)):
            return x.keys == y.keys && x.allSatisfy { key, value in y[key].map { same(value, $0) } ?? false }
        default: return a == b
        }
    }

    private static func describe(_ v: JSONValue) -> String {
        (try? String(decoding: JSONEncoder().encode(v), as: UTF8.self)) ?? "?"
    }
}

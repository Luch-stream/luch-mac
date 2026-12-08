// A JSON value as a Sendable, Codable tree: what a control message is made of.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// One JSON value. `Codable` reads and writes it without `JSONSerialization`, and being an enum of
/// value types it is `Sendable`, so a message can cross actors.
public enum JSONValue: Codable, Sendable, Equatable, Hashable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null; return }
        if let b = try? c.decode(Bool.self) { self = .bool(b); return }
        if let i = try? c.decode(Int.self) { self = .int(i); return }
        if let d = try? c.decode(Double.self) { self = .double(d); return }
        if let s = try? c.decode(String.self) { self = .string(s); return }
        if let a = try? c.decode([JSONValue].self) { self = .array(a); return }
        self = .object(try c.decode([String: JSONValue].self))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case let .bool(b): try c.encode(b)
        case let .int(i): try c.encode(i)
        case let .double(d): try c.encode(d)
        case let .string(s): try c.encode(s)
        case let .array(a): try c.encode(a)
        case let .object(o): try c.encode(o)
        }
    }

    // MARK: - reading

    public var string: String? {
        if case let .string(s) = self { return s }
        return nil
    }

    public var int: Int? {
        switch self {
        case let .int(i): return i
        // A double beyond Int (or not a number) is none, not a trap.
        case let .double(d): return Int(exactly: d.rounded(.towardZero))
        case let .string(s): return Int(s)
        default: return nil
        }
    }

    public var double: Double? {
        switch self {
        case let .double(d): return d
        case let .int(i): return Double(i)
        case let .string(s): return Double(s)
        default: return nil
        }
    }

    public var bool: Bool? {
        switch self {
        case let .bool(b): return b
        case let .int(i): return i != 0
        default: return nil
        }
    }

    public var array: [JSONValue]? {
        if case let .array(a) = self { return a }
        return nil
    }

    public var object: [String: JSONValue]? {
        if case let .object(o) = self { return o }
        return nil
    }

    /// Re-decodes this value into a typed model; used by the generated protocol payloads.
    public func decode<T: Decodable>(_ type: T.Type) -> T? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    // MARK: - building

    /// A message's dictionary, as values.
    public static func values(_ d: [String: Any]) -> [String: JSONValue] {
        d.mapValues { value in
            switch value {
            case let s as String: return .string(s)
            // A number JSONSerialization read (the local socket's requests) is an NSNumber, and `as Bool` takes a
            // 0 or 1 for false or true: only a real boolean is one ("season":1 stays 1).
            // An integer is read as one: through a double, 2^53+1 became 2^53. Beyond Int (an unsigned one past
            // Int.max, or the NSDecimalNumber JSONSerialization makes past 64 bits) it is a double, as JSONDecoder
            // reads it. Numbers go on as they came: a limit where one matters is the reader's (EpisodeNav.swift keeps
            // an episode's numbers within 2^53−1); a global one would also turn large ids or timestamps into null.
            case let n as NSNumber where CFGetTypeID(n) != CFBooleanGetTypeID():
                let type = String(cString: n.objCType)
                if n is NSDecimalNumber || type == "f" || type == "d" { return .double(n.doubleValue) }
                if "CSILQ".contains(type) {
                    let u = n.uint64Value
                    return u <= UInt64(Int.max) ? .int(Int(u)) : .double(n.doubleValue)
                }
                return .int(Int(n.int64Value))
            case let b as Bool: return .bool(b)
            case let i as Int: return .int(i)
            case let i as Int32: return .int(Int(i))
            case let i as UInt32: return .int(Int(i))
            case let d as Double: return .double(d)
            case let n as NSNumber: return .double(n.doubleValue)
            case let a as [Any]: return .array(a.map { JSONValue.values(["v": $0])["v"] ?? .null })
            case let o as [String: Any]: return .object(values(o))
            default: return .null
            }
        }
    }

    /// The value as `JSONSerialization` knows it: the local API's answers to luchctl are dictionaries of Foundation
    /// objects, and a typed field crosses to them here.
    public var jsonObject: Any {
        switch self {
        case .null: return NSNull()
        case let .bool(b): return b
        case let .int(i): return i
        case let .double(d): return d
        case let .string(s): return s
        case let .array(a): return a.map(\.jsonObject)
        case let .object(o): return o.mapValues(\.jsonObject)
        }
    }
}

extension Dictionary where Key == String, Value == JSONValue {
    /// The fields as `JSONSerialization` knows them (see `JSONValue.jsonObject`).
    public var jsonObject: [String: Any] { mapValues(\.jsonObject) }
}

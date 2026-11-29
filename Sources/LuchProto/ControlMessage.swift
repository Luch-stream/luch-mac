// One control message: the JSON object of PROTOCOL.md 3, as a Codable, Sendable value.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// A control message. The wire form is a flat JSON object, so the model is a typed dictionary of
/// `JSONValue` with a `t` (type) — not 250 stored properties. Readers use `msg.string("cmd")`,
/// `msg.int("n")`, `msg.object("start")`; unknown fields survive a round trip untouched.
public struct ControlMessage: Codable, Sendable, Equatable {
    /// Every field, `t` included.
    public private(set) var fields: [String: JSONValue]

    /// The message type: `hello`, `welcome`, `mirror`, `stats`, …
    public var t: String { fields["t"]?.string ?? "" }
    public var type: String { t }

    public init(t: String, _ fields: [String: JSONValue] = [:]) {
        self.fields = fields
        self.fields["t"] = .string(t)
    }

    public init(fields: [String: JSONValue]) {
        self.fields = fields
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        fields = try c.decode([String: JSONValue].self)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(fields)
    }

    // MARK: - reading

    public subscript(key: String) -> JSONValue? {
        get { fields[key] }
        set { fields[key] = newValue }
    }

    public func string(_ key: String) -> String? { fields[key]?.string }
    public func int(_ key: String) -> Int? { fields[key]?.int }
    public func double(_ key: String) -> Double? { fields[key]?.double }
    public func bool(_ key: String) -> Bool? { fields[key]?.bool }
    public func array(_ key: String) -> [JSONValue]? { fields[key]?.array }
    public func object(_ key: String) -> [String: JSONValue]? { fields[key]?.object }

    public var command: String? { string("cmd") }
    public var errorText: String? { string("error") }
    public var reason: String? { string("reason") }

    // MARK: - building

    public mutating func set(_ key: String, _ value: JSONValue?) {
        fields[key] = value
    }

    public mutating func set(_ key: String, _ value: String) {
        fields[key] = .string(value)
    }

    public mutating func set(_ key: String, _ value: Int) {
        fields[key] = .int(value)
    }

    public mutating func set(_ key: String, _ value: Bool) {
        fields[key] = .bool(value)
    }
}

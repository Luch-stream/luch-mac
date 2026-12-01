// A typed message from a test's dictionary: the wire form, decoded as the channel decodes it.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto

/// `message(["t": "welcome", ...])`: the JSON a test writes, read as the typed model reads a line.
func message(_ fields: [String: Any]) -> Message {
    let data = try! JSONEncoder().encode(JSONValue.object(JSONValue.values(fields)))
    return try! JSONDecoder().decode(Message.self, from: data)
}

extension Message {
    /// A field of the wire object, as a test reads what a receiver sees: `m["t"] as? String`, `m["src"] as? [[String: Any]]`.
    subscript(_ key: String) -> Any? { dictionary[key]?.jsonObject }
}

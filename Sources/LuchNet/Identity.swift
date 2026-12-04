// Who this sender is in every hello: an id made once and kept, and the machine's name. Here rather than in the
// engine so that what only casts (LuchCast, the iOS gallery) does not need the engine.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto

/// Stable sender identity, `~/Library/Application Support/Luch/id`.
public func senderIdentity() -> (id: String, name: String) {
    let file = Home.support.appendingPathComponent("id")
    if let s = try? String(contentsOf: file, encoding: .utf8), !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return (s.trimmingCharacters(in: .whitespacesAndNewlines), hostName())
    }
    let id = UUID().uuidString
    try? (id + "\n").write(to: file, atomically: true, encoding: .utf8)
    return (id, hostName())
}

public func hostName() -> String {
    #if os(macOS)
    let n = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    #else
    let n = ProcessInfo.processInfo.hostName
    #endif
    return n.split(separator: ".").first.map(String.init) ?? "mac"
}

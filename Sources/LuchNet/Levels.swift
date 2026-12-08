// The short query for the TV's levels (PROTOCOL.md 4e): when the menu opens, each Luch TV is asked with the probe
// hello of section 1b on its plain port (it shows nothing, keeps nothing, runs no bench), all together, each given a
// short while; every answer is handed on as it comes, a silent TV is given up quietly.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto

extension TVLevels {
    /// How long the menu's query waits for one TV's welcome, connecting included.
    public static let queryTimeout: TimeInterval = 1.5

    /// The levels the Luch receiver at `host:port` tells in its welcome, or nil when it does not answer in `timeout`.
    public static func query(host: String, port: UInt16, interfaceIndex: UInt32 = 0,
                             timeout: TimeInterval = queryTimeout) async -> TVLevels? {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                done.resume(returning: querySync(host: host, port: port, interfaceIndex: interfaceIndex,
                                                 timeout: timeout))
            }
        }
    }

    /// Blocking: for a caller already off the main thread.
    public static func querySync(host: String, port: UInt16, interfaceIndex: UInt32 = 0,
                                 timeout: TimeInterval = queryTimeout) -> TVLevels? {
        guard let ip = parseIPv4(host) else { return nil }
        let me = senderIdentity()
        let start = Date()
        let ifindex = interfaceIndex != 0 ? interfaceIndex : interfaceFor(ip)?.index ?? 0
        // Connecting and the welcome share the one deadline.
        guard let w = probe(ip, port, ifindex: ifindex, me: ProbeIdentity(id: me.id, name: me.name),
                            connectTimeout: timeout,
                            welcomeTimeout: max(0.05, timeout - Date().timeIntervalSince(start))),
              w["t"] as? String == "welcome" else { return nil }
        var levels = TVLevels()
        levels.apply(welcome: w)
        return levels
    }

    /// Asks every `(id, host, port)` at once; `each` is called once per TV that answered, as soon as it did. Returns
    /// when all have answered or been given up.
    public static func query(_ tvs: [(id: String, host: String, port: UInt16)], timeout: TimeInterval = queryTimeout,
                             each: @escaping @Sendable (String, TVLevels) -> Void) async {
        await withTaskGroup(of: Void.self) { group in
            for tv in tvs {
                group.addTask {
                    if let levels = await query(host: tv.host, port: tv.port, timeout: timeout) { each(tv.id, levels) }
                }
            }
        }
    }
}

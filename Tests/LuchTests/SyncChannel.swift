// A sender's control channel as the receiver tests drive it, one line after another: the typed async channel
// (AsyncControlChannel) behind the dictionaries those tests write and read, waited for on the calling thread.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchNet
import LuchProto

final class SyncChannel: @unchecked Sendable {
    let channel: AsyncControlChannel

    private init(_ channel: AsyncControlChannel) { self.channel = channel }

    /// The plain port, as an older sender (or a probe) reaches it.
    static func open(ip: String, port: UInt16, interfaceIndex: UInt32) -> SyncChannel? {
        (try? runBlocking { await AsyncControlChannel.open(ip: ip, port: port, interfaceIndex: interfaceIndex) })?
            .flatMap { $0 }.map(SyncChannel.init)
    }

    /// The TLS port, as a paired sender reaches it.
    static func openTLS(port: UInt16, me: SenderCertificate, pinned: Fingerprint) throws -> SyncChannel {
        SyncChannel(try runBlocking {
            try await AsyncControlChannel.openTLS(ip: "127.0.0.1", port: port, interfaceIndex: 0, me: me, pinned: pinned).0
        })
    }

    func send(_ fields: [String: Any]) {
        let m = message(fields)
        _ = try? runBlocking { [channel] in await channel.send(m) }
    }

    /// The next message whose `t` is one of `types`, as the dictionary on the wire.
    func waitForAny(_ types: Set<String>, timeout: TimeInterval) -> [String: Any]? {
        (try? runBlocking { [channel] in await channel.waitFor(types, timeout: timeout) })?
            .flatMap { $0 }.map { $0.dictionary.jsonObject }
    }

    var isClosed: Bool { (try? runBlocking { [channel] in await channel.isClosed }) ?? true }

    func closeChannel(_ why: String) {
        _ = try? runBlocking { [channel] in await channel.closeChannel(why) }
    }
}

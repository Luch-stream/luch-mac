// TLV8, the format of HomeKit's pairing messages (AirPlay 2's `/pair-setup` and `/pair-verify` bodies): a type byte,
// a length byte and up to 255 bytes; a longer value is split into items of the same type one after another, joined
// again when read. As luchd's airplay/tlv.rs.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

enum TLV8 {
    static let method: UInt8 = 0x00
    static let identifier: UInt8 = 0x01
    static let salt: UInt8 = 0x02
    static let publicKey: UInt8 = 0x03
    static let proof: UInt8 = 0x04
    static let encryptedData: UInt8 = 0x05
    static let state: UInt8 = 0x06
    static let error: UInt8 = 0x07
    /// With `errBackoff`: how many seconds the device refuses new tries (an integer, little endian).
    static let retryDelay: UInt8 = 0x08
    static let signature: UInt8 = 0x0a
    static let flags: UInt8 = 0x13

    /// `flags`: pair for this session only, with the fixed code 3939 (no code shown, nothing kept).
    static let transient: UInt8 = 0x10

    /// Error codes a device answers with.
    static let errAuthentication: UInt8 = 0x02
    static let errBackoff: UInt8 = 0x03
    static let errMaxPeers: UInt8 = 0x04
    static let errMaxTries: UInt8 = 0x05
    static let errUnavailable: UInt8 = 0x06
    static let errBusy: UInt8 = 0x07

    typealias Items = [(type: UInt8, value: [UInt8])]

    static func write(_ items: [(UInt8, [UInt8])]) -> [UInt8] {
        var out: [UInt8] = []
        for (t, v) in items {
            if v.isEmpty { out += [t, 0] }
            var i = 0
            while i < v.count {
                let n = min(255, v.count - i)
                out += [t, UInt8(n)] + v[i..<(i + n)]
                i += n
            }
        }
        return out
    }

    /// The items of a message, in order, the parts of a long value joined.
    static func read(_ b: [UInt8]) throws -> Items {
        var out: Items = []
        var i = 0
        var lastFull = false
        while i < b.count {
            guard i + 1 < b.count else { throw TVError("pairing message cut short") }
            let (t, n) = (b[i], Int(b[i + 1]))
            guard i + 2 + n <= b.count else { throw TVError("pairing message cut short") }
            let v = Array(b[(i + 2)..<(i + 2 + n)])
            if lastFull, let last = out.last, last.type == t {
                out[out.count - 1].value += v
            } else {
                out.append((t, v))
            }
            lastFull = n == 255
            i += 2 + n
        }
        return out
    }

    static func get(_ items: Items, _ t: UInt8) -> [UInt8]? {
        items.first { $0.type == t }?.value
    }
}

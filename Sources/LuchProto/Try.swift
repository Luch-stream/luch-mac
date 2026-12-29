// Experiments, off unless named: `LUCH_TRY=fec,burst` in the environment, or for the app
// `defaults write ru.toxblh.luch try fec,burst`. The names are the same in every Luch.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum Try: String, CaseIterable, Sendable {
    /// Parity shards with every video frame (PROTOCOL.md 4): a lost datagram is put back without a keyframe.
    case fec
    /// No pause between the first 64 datagrams of a frame.
    case burst
    /// The encoder may not spend a second's bytes in a frame or two.
    case framecap

    public static let named: Set<Try> = parse(
        ProcessInfo.processInfo.environment["LUCH_TRY"] ?? UserDefaults.standard.string(forKey: "try") ?? "")

    /// The experiments a list names; `all` is every one, a name not known here is another Luch's.
    public static func parse(_ list: String) -> Set<Try> {
        let names = list.split(whereSeparator: { $0 == "," || $0 == " " }).map { $0.lowercased() }
        return names.contains("all") ? Set(allCases) : Set(names.compactMap(Try.init(rawValue:)))
    }

    public var on: Bool { Try.named.contains(self) }
}

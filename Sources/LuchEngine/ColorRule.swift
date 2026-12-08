// Which colour a mirror's picture goes in (PROTOCOL.md 4, start.video.color): the rule every sender keeps, held to the
// same table (luch-parity spec/hdr.json) as luchd's and luch-win's.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchMedia

/// The colour chosen, whether the screen's HDR is brought down to SDR here (`toneMap`), and why, for the log.
public struct ColorChoice: Equatable, Sendable {
    public var color: StreamColor
    public var toneMap: Bool
    public var why: String
}

extension StreamColor {
    /// HDR only when all of it holds: this Mac's screen is captured in HDR (`screen`: the transfers it gives, best
    /// first, "pq" or "hlg"; empty for SDR, HDR off or not possible here); the codec is HEVC or AV1; the receiver's
    /// decoder says `10bit` for it; this Mac's encoder does it in 10 bits (`tenBit`); and the TV's screen shows the
    /// transfer (`hdr10` or `hdr10plus` for PQ, `hlg` for HLG; Dolby Vision alone is neither). The first of `screen` the
    /// TV shows wins. Anything else is SDR BT.709, and an HDR screen is then captured as the system's SDR rendering
    /// (`toneMap`), never sent as HDR labelled SDR.
    public static func choose(caps: ReceiverCaps?, codec: String, screen: [String], tenBit: [String]) -> ColorChoice {
        func sdr(_ why: String) -> ColorChoice { ColorChoice(color: .sdr, toneMap: !screen.isEmpty, why: why) }
        guard !screen.isEmpty else { return sdr("this screen is SDR") }
        guard codec == "video/hevc" || codec == "video/av01" else { return sdr("\(codec) goes in 8 bits") }
        guard caps?.video[codec]?.tenBit == true else { return sdr("the receiver's \(codec) decoder is not 10-bit") }
        guard tenBit.contains(codec) else { return sdr("no 10-bit \(codec) encoder here") }
        let shows = Set(caps?.hdrTypes ?? [])
        for transfer in screen {
            switch transfer {
            case "pq" where shows.contains("hdr10") || shows.contains("hdr10plus"):
                return ColorChoice(color: .pq, toneMap: false, why: "HDR10 on the TV's screen")
            case "hlg" where shows.contains("hlg"):
                return ColorChoice(color: .hlg, toneMap: false, why: "HLG on the TV's screen")
            default:
                continue
            }
        }
        return sdr(shows.isEmpty ? "the TV's screen shows no HDR" : "the TV's screen shows none of \(screen)")
    }
}

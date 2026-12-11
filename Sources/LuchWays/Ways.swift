// How a TV is reached ("the way") and what that way can, in the words and icons every Luch app uses
// (luch-linux assets/transports): the menu shows them so a person picking a TV knows what each option is and why.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

/// A way to a TV, best first (luch-linux docs/other-tvs.md).
public enum Way: String, CaseIterable, Sendable {
    case luch, cast, miracast, mice, airplay, browser, dlna

    /// The way of one transport: a `web-` id is a browser showing Luch's web receiver, a Miracast reached over the
    /// network (MS-MICE) is told by `via` or its `mice:` id; an unknown kind is nil.
    public static func of(kind: String, id: String, via: String? = nil) -> Way? {
        if id.hasPrefix("web-") || kind == "web" { return .browser }
        if kind == "miracast", via == "mice" || id.hasPrefix("mice:") { return .mice }
        return Way(rawValue: kind)
    }

    /// The icon's name in `Ways.icons`.
    public var icon: String { "way-" + rawValue }
}

/// A tiny sign of what a row can do.
public enum Badge: String, CaseIterable, Sendable {
    case fast, mirror, media, audio, speaker

    public var icon: String { "badge-" + rawValue }
}

public enum Lang: String, Sendable {
    case en, ru, uk
}

/// One way to a TV as an "Other ways…" item shows it.
public struct WayChoice: Equatable, Sendable {
    public let way: Way
    /// The transport's id, to send `transport` with.
    public let id: String
    /// Luch would take this way by itself (the first, the best).
    public let automatic: Bool
    /// Picked by hand for the next cast.
    public let picked: Bool
    public let name: String
    public let line: String
}

public enum Ways {
    struct Table: Decodable, Sendable {
        struct Text: Decodable, Sendable {
            let en: String
            let ru: String
            let uk: String
            func `in`(_ lang: Lang) -> String {
                switch lang {
                case .en: return en
                case .ru: return ru
                case .uk: return uk
                }
            }
        }
        struct WayEntry: Decodable, Sendable {
            let name: Text
            let line: Text
            let line_no_mirror: Text?
            let screen_ms: [Int]
            let can: [String]
            let color: String
        }
        struct BadgeEntry: Decodable, Sendable {
            let name: Text
            let hint: Text
            let color: String
        }
        let ways: [String: WayEntry]
        let badges: [String: BadgeEntry]
        let words: [String: Text]
        let greyed: [String: Text]
    }

    // The table is a constant compiled in: a failure here is a broken generator, caught by the tests.
    static let table: Table = {
        do {
            return try JSONDecoder().decode(Table.self, from: Data(WaysData.json.utf8))
        } catch {
            fatalError("WaysData.json: \(error)")
        }
    }()

    static func entry(_ way: Way) -> Table.WayEntry { table.ways[way.rawValue]! }

    public static func name(_ way: Way, _ lang: Lang = .en) -> String { entry(way).name.in(lang) }

    /// One line on what the way is and why to choose it; the line without the screen when this way here cannot
    /// show it (an AirPlay speaker).
    public static func line(_ way: Way, can: [String]? = nil, _ lang: Lang = .en) -> String {
        let e = entry(way)
        if let can, !can.contains("mirror"), let other = e.line_no_mirror { return other.in(lang) }
        return e.line.in(lang)
    }

    /// What the way does when luchd (or the Mac's TVs) says nothing: ways.json's `can`.
    public static func can(_ way: Way) -> [String] { entry(way).can }

    /// The screen's delay in ms, low and high.
    public static func screenMs(_ way: Way) -> ClosedRange<Int> {
        let ms = entry(way).screen_ms
        return ms[0]...ms[1]
    }

    /// The way's colour, "#RRGGBB".
    public static func color(_ way: Way) -> String { entry(way).color }

    /// The badges of a row: `fast` for a way whose screen is within 50 ms (Luch, not a browser), `mirror`,
    /// `media` (or photos), `audio` when sound is all it takes, `speaker` when the row has no screen.
    public static func badges(_ way: Way, can: [String]? = nil, screen: Bool? = nil) -> [Badge] {
        let can = can ?? self.can(way)
        var out: [Badge] = []
        if screenMs(way).upperBound <= 50 { out.append(.fast) }
        if can.contains("mirror") { out.append(.mirror) }
        let media = can.contains("media") || can.contains("photo")
        if media { out.append(.media) }
        if can.contains("audio"), !can.contains("mirror"), !media { out.append(.audio) }
        if screen == false { out.append(.speaker) }
        return out
    }

    public static func badgeName(_ b: Badge, _ lang: Lang = .en) -> String { table.badges[b.rawValue]!.name.in(lang) }
    public static func badgeHint(_ b: Badge, _ lang: Lang = .en) -> String { table.badges[b.rawValue]!.hint.in(lang) }

    /// A word of the menus: "auto", "auto_hint", "other_ways", "ways", "via" ({way} filled with `way`).
    public static func word(_ key: String, way: Way? = nil, _ lang: Lang = .en) -> String {
        fill(table.words[key]?.in(lang) ?? key, way, lang)
    }

    /// Why something is greyed out: `mirror`, `media`, `doc`, `apps`, `audio`, `sleep`, `rate`.
    public static func greyed(_ what: String, way: Way, _ lang: Lang = .en) -> String? {
        table.greyed[what].map { fill($0.in(lang), way, lang) }
    }

    static func fill(_ text: String, _ way: Way?, _ lang: Lang) -> String {
        guard let way else { return text }
        return text.replacingOccurrences(of: "{way}", with: name(way, lang))
    }

    /// "Other ways…" of a TV: each of its transports (best first) with its line, the first marked automatic,
    /// `forced` (a kind) marked picked. Unknown kinds are left out.
    public static func choices(_ transports: [(kind: String, id: String, can: [String]?)], forced: String? = nil,
                               _ lang: Lang = .en) -> [WayChoice] {
        transports.enumerated().compactMap { i, t in
            guard let way = Way.of(kind: t.kind, id: t.id) else { return nil }
            return WayChoice(way: way, id: t.id, automatic: i == 0, picked: forced == t.kind,
                             name: name(way, lang), line: line(way, can: t.can, lang))
        }
    }

    // MARK: - icons

    /// Every icon's name: `way-<way>`, `badge-<badge>`.
    public static var iconNames: [String] { WaysData.icons.keys.sorted() }

    /// An icon's shapes in a 16x16 box, y down, each with its opacity; nil for an unknown name.
    public static func shapes(_ name: String) -> [(path: CGPath, alpha: Double)]? {
        WaysData.icons[name]?.map { (path(from: $0.0), $0.1) }
    }

    /// Draws an icon into `ctx` filling `rect`, in `color` (the context's own y direction is kept: pass a
    /// y-down context, as AppKit's flipped and UIKit's are).
    public static func draw(_ name: String, in ctx: CGContext, rect: CGRect, color: CGColor) {
        guard let shapes = shapes(name) else { return }
        ctx.saveGState()
        ctx.translateBy(x: rect.minX, y: rect.minY)
        ctx.scaleBy(x: rect.width / 16, y: rect.height / 16)
        for s in shapes {
            ctx.setFillColor(color.copy(alpha: color.alpha * s.alpha) ?? color)
            ctx.addPath(s.path)
            ctx.fillPath()
        }
        ctx.restoreGState()
    }

    /// SVG path data of absolute M, L, H, V, Q, C and Z as a CGPath.
    static func path(from d: String) -> CGPath {
        let p = CGMutablePath()
        var cmd: Character = "M"
        var nums: [CGFloat] = []
        var last = CGPoint.zero
        func flush() {
            var i = 0
            func take(_ n: Int) -> [CGFloat]? {
                guard i + n <= nums.count else { return nil }
                defer { i += n }
                return Array(nums[i..<i + n])
            }
            switch cmd {
            case "M", "L":
                var first = cmd == "M"
                while let v = take(2) {
                    last = CGPoint(x: v[0], y: v[1])
                    first ? p.move(to: last) : p.addLine(to: last)
                    first = false
                }
            case "H":
                while let v = take(1) { last.x = v[0]; p.addLine(to: last) }
            case "V":
                while let v = take(1) { last.y = v[0]; p.addLine(to: last) }
            case "Q":
                while let v = take(4) {
                    last = CGPoint(x: v[2], y: v[3])
                    p.addQuadCurve(to: last, control: CGPoint(x: v[0], y: v[1]))
                }
            case "C":
                while let v = take(6) {
                    last = CGPoint(x: v[4], y: v[5])
                    p.addCurve(to: last, control1: CGPoint(x: v[0], y: v[1]), control2: CGPoint(x: v[2], y: v[3]))
                }
            case "Z":
                p.closeSubpath()
            default:
                break
            }
            nums = []
        }
        var number = ""
        func endNumber() {
            if let v = Double(number) { nums.append(CGFloat(v)) }
            number = ""
        }
        for c in d {
            if c.isLetter && c != "e" {
                endNumber()
                flush()
                cmd = c
                if c == "Z" || c == "z" { flush() }
            } else if c == "," || c == " " {
                endNumber()
            } else if c == "-" && !number.isEmpty && number.last != "e" {
                endNumber()
                number = "-"
            } else {
                number.append(c)
            }
        }
        endNumber()
        flush()
        return p
    }
}

#if canImport(AppKit)
import AppKit

extension Ways {
    /// An icon as a template image (it takes the menu's colour, light or dark), `size` points square.
    public static func image(_ name: String, size: CGFloat = 16) -> NSImage? {
        guard WaysData.icons[name] != nil else { return nil }
        let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            draw(name, in: ctx, rect: rect, color: NSColor.black.cgColor)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = name
        return image
    }
}
#elseif canImport(UIKit)
import UIKit

extension Ways {
    /// An icon as a template image (it takes the view's tint), `size` points square.
    public static func image(_ name: String, size: CGFloat = 16) -> UIImage? {
        guard WaysData.icons[name] != nil else { return nil }
        let r = UIGraphicsImageRenderer(size: CGSize(width: size, height: size))
        return r.image { c in
            draw(name, in: c.cgContext, rect: CGRect(x: 0, y: 0, width: size, height: size),
                 color: UIColor.black.cgColor)
        }.withRenderingMode(.alwaysTemplate)
    }
}
#endif

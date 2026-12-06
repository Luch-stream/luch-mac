// How each TV in the menu is reached: the row shows the way's icon and what it can do, its menu starts with the way
// and its one line, and "Other ways…" lists every way to that TV, the automatic one marked, to pick another by hand.
// The words and icons are luch-linux's (assets/transports), in LuchWays.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import LuchCast
import LuchNet
import LuchTV
import LuchWays

/// What a row of the menu shows of its way.
struct WayRow: Equatable {
    /// The way the next cast takes: the one picked by hand, else the best.
    let way: Way
    let badges: [Badge]
    /// What the way is and why, for what it can here.
    let line: String
    /// Every way to the TV, best first; empty for a browser, which has one way only.
    let choices: [WayChoice]

    /// `group` is the TV's ways (TVs.groups), best first; `picked` the kind picked by hand, if any.
    static func of(_ r: Receiver, group: [Entry]?, picked: String?) -> WayRow {
        if r.service == "web" || r.id.hasPrefix("web-") {
            return WayRow(way: .browser, badges: Ways.badges(.browser), line: Ways.line(.browser), choices: [])
        }
        let ways = group ?? [Entry(kind: TVKind.of(r.id), id: r.id, name: r.name, model: r.model,
                                   address: r.address, port: r.port)]
        // A Miracast sink is shown as the way this Mac reaches it (MS-MICE); picks are kept as kinds.
        let pickedWay = ways.first { $0.kind.rawValue == picked }?.kind.way
        // What each way does for this TV: its device's (an AirPlay speaker neither mirrors nor plays files).
        let choices = Ways.choices(ways.map { ($0.kind.way, $0.id, $0.can) }, forced: pickedWay)
        let used = choices.first(where: \.picked) ?? choices.first
        let way = used?.way ?? .luch
        let can = ways.first { $0.id == used?.id }?.can
        return WayRow(way: way, badges: Ways.badges(way, can: can), line: Ways.line(way, can: can), choices: choices)
    }
}

/// The ways picked by hand, per row id, until the app quits. Read and written on the main thread, kept behind a
/// lock anyway (AppDelegate is not an actor).
final class WayPicks: @unchecked Sendable {
    static let shared = WayPicks()
    private let lock = NSLock()
    private var picked: [String: String] = [:]

    subscript(row: String) -> String? {
        get { lock.withLock { picked[row] } }
        set { lock.withLock { picked[row] = newValue } }
    }

    /// `request` with the picked way as `options.transport`, for a cast to `row` whose ways are `group`.
    func apply(_ request: [String: Any], row: String, group: [Entry]? = nil) -> [String: Any] {
        // A way that does not play what is cast (Miracast shows the screen only; an old-way AirPlay TV no photos) is no
        // transport for it: the cast takes the TV's best way that plays it. Without the ways known, the kind's.
        guard request["cmd"] as? String == "cast", let kind = self[row] else { return request }
        let items = request["items"] as? [String] ?? []
        let need = !items.isEmpty && items.allSatisfy { Cast.kind($0) == .image } ? "photo" : "media"
        let can = group.map { g in g.first { $0.kind.rawValue == kind }?.can ?? [] } ?? TVKind(rawValue: kind)?.can
        guard can?.contains(need) ?? true else { return request }
        var out = request
        var options = request["options"] as? [String: Any] ?? [:]
        if options["transport"] == nil { options["transport"] = kind }
        out["options"] = options
        return out
    }
}

enum WayMenu {
    /// The row's badges as small images after the name, in the secondary label colour.
    static func title(_ name: String, badges: [Badge]) -> NSAttributedString {
        let s = NSMutableAttributedString(string: name)
        for b in badges {
            let a = NSTextAttachment()
            a.image = tinted(b.icon, size: 11, color: .secondaryLabelColor)
            a.bounds = CGRect(x: 0, y: -1, width: 11, height: 11)
            s.append(NSAttributedString(string: b == badges.first ? "  " : " "))
            s.append(NSAttributedString(attachment: a))
        }
        return s
    }

    /// An icon drawn in `color` when shown, so a dynamic colour follows light and dark.
    static func tinted(_ name: String, size: CGFloat, color: NSColor) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            Ways.draw(name, in: ctx, rect: rect, color: color.cgColor)
            return true
        }
        image.accessibilityDescription = name
        return image
    }

    /// Two lines in one item: the name, and under it the line in small grey type.
    static func twoLines(_ name: String, _ line: String) -> NSAttributedString {
        let s = NSMutableAttributedString(string: name, attributes: [.font: NSFont.menuFont(ofSize: 0)])
        s.append(NSAttributedString(string: "\n" + line, attributes: [
            .font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]))
        return s
    }

    /// The way at the top of a TV's menu: its icon, its name and its line, the badges' meaning as a tip.
    static func header(_ row: WayRow) -> NSMenuItem {
        let item = NSMenuItem.label(Ways.name(row.way))
        item.attributedTitle = twoLines(Ways.word("via", way: row.way), row.line)
        item.image = Ways.image(row.way.icon)
        item.toolTip = row.badges.map { Ways.badgeName($0) + ": " + Ways.badgeHint($0) }.joined(separator: "\n")
        return item
    }

    /// "Other ways…": every way to the TV with its line; the automatic one says so, the one in use is ticked.
    /// Nil when there is no other way.
    static func otherWays(_ row: WayRow, pick: @escaping (String?) -> Void) -> NSMenuItem? {
        guard row.choices.count > 1 else { return nil }
        let parent = NSMenuItem(title: Ways.word("other_ways"), action: nil, keyEquivalent: "")
        parent.image = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: nil)
        let m = NSMenu()
        m.addItem(.label(Ways.word("ways")))
        let anyPicked = row.choices.contains(where: \.picked)
        for c in row.choices {
            let name = c.automatic ? "\(c.name) (\(Ways.word("auto")))" : c.name
            let item = NSMenuItem.run(name) { pick(c.automatic ? nil : c.way.rawValue) }
            item.attributedTitle = twoLines(name, c.line)
            item.image = Ways.image(c.way.icon)
            item.state = (c.picked || (!anyPicked && c.automatic)) ? .on : .off
            item.toolTip = c.automatic ? Ways.word("auto_hint") : nil
            m.addItem(item)
        }
        parent.submenu = m
        return parent
    }
}

extension AppDelegate {
    /// The way shown for a row and what its "Other ways…" offers.
    func wayRow(_ r: Receiver) -> WayRow {
        let groups = caster.tvs.groups(luch: Caster.entries(receivers))
        let group = groups.first { $0.contains { $0.id == r.id } }
        return WayRow.of(r, group: group, picked: WayPicks.shared[r.id])
    }

    /// The row's icon, badges and tip, and its menu with the way at the top and the other ways at the bottom.
    func decorate(_ item: NSMenuItem, for r: Receiver, menu: NSMenu, row: WayRow) {
        item.image = Ways.image(row.way.icon)
        item.attributedTitle = WayMenu.title(r.name, badges: row.badges)
        item.toolTip = Ways.name(row.way) + ": " + row.line
        menu.insertItem(WayMenu.header(row), at: 0)
        menu.insertItem(.separator(), at: 1)
        if let other = WayMenu.otherWays(row, pick: { [weak self] way in
            WayPicks.shared[r.id] = way.flatMap(TVKind.init(way:))?.rawValue
            self?.rebuildMenu()
        }) {
            menu.addItem(.separator())
            menu.addItem(other)
        }
    }
}

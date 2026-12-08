// The TV's levels next to its name in the menu (PROTOCOL.md 4e): "Living room TV  🔊 35% · 🔋 80%". When the menu
// opens, every TV in it is asked at once (a Luch receiver with a probe hello, a Chromecast with GET_STATUS, a DLNA
// renderer over RenderingControl), and each answer changes its row in place, the menu already open. A show keeps its
// TV's row current from what the session hears. Nothing waits: the menu opens with what was known.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import LuchNet
import LuchProto
import LuchTV

/// How one row's levels are asked for.
enum LevelsAsk: Equatable, Sendable {
    /// A Luch receiver: the probe hello on its plain port.
    case luch(host: String, port: UInt16, interfaceIndex: UInt32)
    /// A TV without Luch, by its device id (Cast, DLNA).
    case tv(String)
    /// Something plays there for us: its session's last word, no question needed.
    case session

    /// The way to ask for `row`'s levels: a Luch way first (it tells the battery too), then Cast, then DLNA; nil for a
    /// row that cannot say (a browser, AirPlay, Miracast). `group` is the row's ways (TVs.groups), `receivers` the
    /// Luch receivers listed (for the interface they were found on).
    static func of(_ row: Receiver, group: [Entry]?, receivers: [Receiver], playing: Bool) -> LevelsAsk? {
        if row.service == "web" || row.id.hasPrefix("web-") { return nil }
        let ways = group ?? [Entry(kind: TVKind.of(row.id), id: row.id, name: row.name, model: row.model,
                                   address: row.address, port: row.port)]
        if let l = ways.first(where: { $0.kind == .luch }) {
            let r = receivers.first { $0.id == l.id }
            return .luch(host: r?.address ?? l.address, port: r?.port ?? l.port, interfaceIndex: r?.interfaceIndex ?? 0)
        }
        if playing { return .session }
        if let tv = ways.first(where: { $0.kind == .cast }) ?? ways.first(where: { $0.kind == .dlna }) {
            return .tv(tv.id)
        }
        return nil
    }
}

/// What the menu knows of each row's levels, and the rows showing them. `@unchecked Sendable` as AppDelegate: used
/// on the main thread only, the questions hop back to it before touching anything.
final class LevelsBoard: @unchecked Sendable {
    private(set) var known: [String: TVLevels] = [:]
    /// The menu's row for each id and its title without the levels.
    private var rows: [String: (item: NSMenuItem, title: NSAttributedString)] = [:]
    /// Rows asked and not answered yet: opening the menu again does not ask them twice.
    private var asking: Set<String> = []

    /// The row's title with its levels after it, small and grey: "Living room TV  🔊 35% · 🔋 80%".
    static func title(_ base: NSAttributedString, _ levels: TVLevels?) -> NSAttributedString {
        guard let levels, !levels.isEmpty else { return base }
        let s = NSMutableAttributedString(attributedString: base)
        s.append(NSAttributedString(string: "   " + levels.text, attributes: [
            .font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]))
        return s
    }

    /// The menu was built again: these are its rows now, shown with what is known.
    func show(_ item: NSMenuItem, row id: String) {
        let base = item.attributedTitle ?? NSAttributedString(string: item.title)
        rows[id] = (item, base)
        item.attributedTitle = Self.title(base, known[id])
    }

    func forgetRows() {
        rows = [:]
    }

    /// New levels for `id`: kept, and its row changed in place (also while the menu is open).
    func set(_ id: String, _ levels: TVLevels) {
        known[id] = levels
        if let row = rows[id] { row.item.attributedTitle = Self.title(row.title, levels) }
    }

    /// Asks each row in `asks` that is not being asked already; answers come back on the main thread through `set`.
    /// A TV that says nothing in time keeps what it had.
    func ask(_ asks: [(row: String, ask: LevelsAsk)], tvs: TVs, timeout: Double = TVLevels.queryTimeout) {
        for (row, ask) in asks where !asking.contains(row) {
            if case .session = ask {
                if let v = tvs.session(row)?.volume { set(row, TVLevels(v)) }
                continue
            }
            asking.insert(row)
            // A device is a value: looked up here, it goes to the question as it is.
            let device: Device?
            if case let .tv(id) = ask { device = tvs.device(id) } else { device = nil }
            Task.detached(priority: .userInitiated) { [weak self] in
                let levels: TVLevels?
                switch ask {
                case let .luch(host, port, index):
                    levels = TVLevels.querySync(host: host, port: port, interfaceIndex: index, timeout: timeout)
                case .tv:
                    levels = device.flatMap { TVLevels.of($0, timeout: timeout) }
                case .session:
                    levels = nil
                }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.asking.remove(row)
                    if let levels { self.set(row, levels) }
                }
            }
        }
    }
}

extension AppDelegate {
    /// Asks every TV in the menu for its levels (when the menu is about to open). The row of the TV this Mac mirrors
    /// to is not asked: the session's own messages keep it current.
    func askLevels() {
        let groups = caster.tvs.groups(luch: Caster.entries(receivers))
        let asks: [(row: String, ask: LevelsAsk)] = receivers.compactMap { r in
            if engine != nil, currentReceiverID == r.id { return nil }
            let group = groups.first { $0.contains { $0.id == r.id } }
            return LevelsAsk.of(r, group: group, receivers: receivers, playing: caster.tvs.session(r.id) != nil)
                .map { (r.id, $0) }
        }
        levels.ask(asks, tvs: caster.tvs)
    }
}

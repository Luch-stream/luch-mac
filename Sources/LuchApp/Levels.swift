// The TV's levels next to its name in the menu (PROTOCOL.md 4e): "Living room TV  🔊 35% · 🔋 80%", and under it what
// the TV shows (4o): "▶ showing Big Buck Bunny from Linux Laptop". When the menu opens, every TV in it is asked at once
// (a Luch receiver with a probe hello, over TLS with its pin when paired, a Chromecast with GET_STATUS, a DLNA renderer
// over RenderingControl), and each answer changes its row in place, the menu already open. A show keeps its TV's row
// current from what the session hears. Nothing waits: the menu opens with what was known.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import LuchNet
import LuchProto
import LuchTV

/// How one row's levels are asked for.
enum LevelsAsk: Equatable, Sendable {
    /// A Luch receiver: the probe hello on its plain port, or on `tlsPort` with its pin when this Mac is paired with
    /// `id` (its whole show comes then).
    case luch(host: String, port: UInt16, interfaceIndex: UInt32, id: String = "", tlsPort: UInt16 = 0)
    /// A TV without Luch, by its device id (Cast, DLNA).
    case tv(String)
    /// Something plays there for us: its session's last word, no question needed.
    case session

    /// The way to ask for `row`'s levels now: a Luch way first (it tells the battery too), then Cast, then DLNA; nil
    /// for a row that cannot say (a browser, AirPlay, Miracast) or must not be asked now (PROTOCOL.md 4e, "Whom it
    /// asks"). `group` is the row's ways (TVs.groups), `receivers` the Luch receivers listed (for the interface they
    /// were found on and their `tls`). `connected`: this Mac is connected or sending to it (a Luch session, a show, a
    /// Cast or DLNA session): its session's own word is used, nothing is asked. `askedAgo`: since it was last asked,
    /// answered or not (nil: never); not again within 5 s.
    static func of(_ row: Receiver, group: [Entry]?, receivers: [Receiver], connected: Bool,
                   askedAgo: TimeInterval?) -> LevelsAsk? {
        if row.service == "web" || row.id.hasPrefix("web-") { return nil }
        if connected { return .session }
        let ways = group ?? [Entry(kind: TVKind.of(row.id), id: row.id, name: row.name, model: row.model,
                                   address: row.address, port: row.port)]
        if let l = ways.first(where: { $0.kind == .luch }) {
            let r = receivers.first { $0.id == l.id } ?? (row.id == l.id ? row : nil)
            // Its last welcome had `tls_port`, or its TXT `tls`: it speaks the probe. One older than 0.5 would take
            // the probe for a real hello (a "connected" toast, a bench): its Luch way is not asked.
            if (r?.tlsPort ?? 0) > 0 {
                guard TVLevels.shouldAsk(tls: true, connected: false, askedAgo: askedAgo) else { return nil }
                return .luch(host: r?.address ?? l.address, port: r?.port ?? l.port,
                             interfaceIndex: r?.interfaceIndex ?? 0, id: l.id, tlsPort: r?.tlsPort ?? 0)
            }
        }
        if let tv = ways.first(where: { $0.kind == .cast }) ?? ways.first(where: { $0.kind == .dlna }) {
            // Cast and DLNA have no probe to get wrong: only the 5 s hold them back.
            guard TVLevels.shouldAsk(tls: true, connected: false, askedAgo: askedAgo) else { return nil }
            return .tv(tv.id)
        }
        return nil
    }
}

/// What the menu knows of each row's levels, and the rows showing them. `@unchecked Sendable` as AppDelegate: used
/// on the main thread only, the questions hop back to it before touching anything.
final class LevelsBoard: @unchecked Sendable {
    private(set) var known: [String: TVLevels] = [:]
    /// What each TV shows (PROTOCOL.md 4o), and when it was last heard.
    private(set) var shows: [String: TVShowing] = [:]
    private var showHeard: [String: Date] = [:]
    /// This Mac's own id: its own show says "this device".
    var ownID = senderIdentity().id
    /// The menu's row for each id and its title without the levels.
    private var rows: [String: (item: NSMenuItem, title: NSAttributedString)] = [:]
    /// Rows asked and not answered yet: opening the menu again does not ask them twice.
    private var asking: Set<String> = []
    /// When each row was last asked (answered or not), and when its values were last heard.
    private var asked: [String: Date] = [:]
    private var heard: [String: Date] = [:]

    /// Seconds since `id` was last asked; nil: never.
    func askedAgo(_ id: String, now: Date = Date()) -> TimeInterval? {
        asked[id].map { now.timeIntervalSince($0) }
    }

    /// The Volume submenu's own title: its level, "muted", or nothing known yet.
    static func volumeTitle(level: Int?, muted: Bool) -> String {
        guard let level else { return "Volume" }
        return muted ? "Volume · muted" : "Volume · \(level)%"
    }

    /// The row's title with its levels after it, small and grey: "Living room TV  🔊 35% · 🔋 80%", and what the TV
    /// shows on a line under it.
    static func title(_ base: NSAttributedString, _ levels: TVLevels?, show: String = "") -> NSAttributedString {
        let small: [NSAttributedString.Key: Any] = [
            .font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        let s = NSMutableAttributedString(attributedString: base)
        if let levels, !levels.text.isEmpty { s.append(NSAttributedString(string: "   " + levels.text, attributes: small)) }
        if !show.isEmpty { s.append(NSAttributedString(string: "\n" + show, attributes: small)) }
        return s
    }

    /// The line of what `id` shows; "" when nothing.
    func showText(_ id: String) -> String {
        shows[id]?.text(ownID: ownID) ?? ""
    }

    /// What `id` shows changed (a welcome, a show_state, a session's word): kept, and its row changed in place.
    func setShow(_ id: String, _ show: TVShowing, now: Date = Date()) {
        showHeard[id] = now
        shows[id] = show
        retitle(id)
    }

    /// A welcome or a show_state a session heard from `id`, read onto what was known.
    func heardShow(_ id: String, _ m: Message) {
        var show = shows[id] ?? TVShowing()
        if case .welcome = m { show.apply(welcome: m.dictionary.jsonObject) } else { show.apply(message: m) }
        setShow(id, show)
    }

    /// This Mac's own session with `id` ended: what it heard there is old; the next query tells what is shown now.
    func forgetShow(_ id: String) {
        guard shows.removeValue(forKey: id) != nil else { return }
        showHeard[id] = nil
        retitle(id)
    }

    private func retitle(_ id: String) {
        if let row = rows[id] { row.item.attributedTitle = Self.title(row.title, known[id], show: showText(id)) }
    }

    /// The menu was built again: these are its rows now, shown with what is known.
    func show(_ item: NSMenuItem, row id: String) {
        let base = item.attributedTitle ?? NSAttributedString(string: item.title)
        rows[id] = (item, base)
        item.attributedTitle = Self.title(base, known[id], show: showText(id))
    }

    func forgetRows() {
        rows = [:]
    }

    /// New levels for `id`, just heard: kept, and its row changed in place (also while the menu is open).
    func set(_ id: String, _ levels: TVLevels, now: Date = Date()) {
        heard[id] = now
        show(id, levels)
    }

    /// The query of `id` failed: what was heard less than 2 minutes ago stays, older values are cleared.
    func failed(_ id: String, now: Date = Date()) {
        if var show = shows[id] {
            show.queryFailed(heardAgo: showHeard[id].map { now.timeIntervalSince($0) } ?? .infinity)
            if show != shows[id] {
                shows[id] = show
                retitle(id)
            }
        }
        guard var levels = known[id] else { return }
        levels.queryFailed(heardAgo: heard[id].map { now.timeIntervalSince($0) } ?? .infinity)
        if levels != known[id] { show(id, levels) }
    }

    private func show(_ id: String, _ levels: TVLevels) {
        known[id] = levels
        retitle(id)
    }

    /// Asks each row in `asks` that is not being asked already; answers come back on the main thread through `set`,
    /// read onto what was known. The questions block (a socket, a SOAP call), so they run on dispatch threads, never
    /// on the Swift concurrency pool, all at once.
    func ask(_ asks: [(row: String, ask: LevelsAsk)], tvs: TVs, timeout: Double = TVLevels.queryTimeout,
             now: Date = Date()) {
        for (row, ask) in asks where !asking.contains(row) {
            let base = known[row] ?? TVLevels()
            if case .session = ask {
                if let v = tvs.session(row)?.volume {
                    var levels = base
                    levels.apply(message: .volume(v))
                    set(row, levels)
                }
                continue
            }
            asking.insert(row)
            asked[row] = now
            // A device is a value: looked up here, it goes to the question as it is.
            let device: Device?
            if case let .tv(id) = ask { device = tvs.device(id) } else { device = nil }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var levels: TVLevels?
                var welcome: [String: Any]?
                switch ask {
                case let .luch(host, port, index, id, tlsPort):
                    let r = Receiver(id: id, name: id, model: "", address: host, interfaceName: "",
                                     interfaceIndex: index, port: port, service: "", tlsPort: tlsPort)
                    welcome = Connector.shared.queryWelcomeSync(r, timeout: timeout)
                    levels = welcome.map { w in
                        var l = base
                        l.apply(welcome: w)
                        return l
                    }
                case .tv:
                    levels = device.flatMap { TVLevels.of($0, onto: base, timeout: timeout) }
                case .session:
                    levels = nil
                }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.asking.remove(row)
                    // A session's word heard since the question went out (it started meanwhile) is newer.
                    if let welcome, self.showHeard[row].map({ $0 < now }) ?? true {
                        var show = TVShowing()
                        show.apply(welcome: welcome)
                        self.setShow(row, show)
                    }
                    if let levels { self.set(row, levels) } else { self.failed(row) }
                }
            }
        }
    }
}

extension AppDelegate {
    /// Asks every TV in the menu for its levels (when the menu is about to open, or a program asks). A TV this Mac is
    /// connected or sending to is not asked: the session's own messages keep it current.
    func askLevels() {
        let groups = caster.tvs.groups(luch: Caster.entries(receivers))
        let asks: [(row: String, ask: LevelsAsk)] = receivers.compactMap { r in
            let connected = (engine != nil && currentReceiverID == r.id) || tvMirroring.row == r.id
                || caster.tvs.session(r.id) != nil || caster.existing(r.id)?.showing != nil
            let group = groups.first { $0.contains { $0.id == r.id } }
            return LevelsAsk.of(r, group: group, receivers: receivers, connected: connected,
                                askedAgo: levels.askedAgo(r.id))
                .map { (r.id, $0) }
        }
        levels.ask(asks, tvs: caster.tvs)
    }
}

// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import UniformTypeIdentifiers
import XCTest
import LuchNet
import LuchProto
import LuchTV
import LuchWays
@testable import LuchApp

final class WaysTests: XCTestCase {
    func testTheWordsCoverEveryWayAndBadgeInAllLanguages() {
        for way in Way.allCases {
            XCTAssertFalse(Ways.name(way).isEmpty)
            XCTAssertFalse(Ways.line(way, .ru).isEmpty)
            XCTAssertFalse(Ways.line(way, .uk).isEmpty)
            XCTAssertNotEqual(Ways.line(way, .en), Ways.line(way, .ru), way.rawValue)
            XCTAssertNotEqual(Ways.line(way, .en), Ways.line(way, .uk), way.rawValue)
            XCTAssertNotEqual(Ways.line(way, .ru), Ways.line(way, .uk), way.rawValue)
            XCTAssertNotNil(Ways.shapes(way.icon), way.icon)
        }
        for b in Badge.allCases {
            XCTAssertFalse(Ways.badgeName(b, .ru).isEmpty)
            XCTAssertFalse(Ways.badgeName(b, .uk).isEmpty)
            XCTAssertNotNil(Ways.shapes(b.icon), b.icon)
        }
        XCTAssertTrue(Set(Way.allCases.map(\.icon) + Badge.allCases.map(\.icon)).isSubset(of: Set(Ways.iconNames)))
        XCTAssertEqual(Ways.word("via", way: .cast), "via Google Cast")
        XCTAssertEqual(Ways.word("via", way: .luch, .ru), "через Луч")
        XCTAssertEqual(Ways.word("via", way: .luch, .uk), "через Luch")
        XCTAssertEqual(Ways.greyed("mirror", way: .dlna), "DLNA cannot show this screen")
    }

    func testTheKindAndIdTellTheWay() {
        XCTAssertEqual(Way.of(kind: "luch", id: "3f0c2a8e"), .luch)
        XCTAssertEqual(Way.of(kind: "luch", id: "web-1b2c"), .browser)
        XCTAssertEqual(Way.of(kind: "cast", id: "cast:1c4f"), .cast)
        XCTAssertEqual(Way.of(kind: "miracast", id: "miracast:aa"), .miracast)
        XCTAssertEqual(Way.of(kind: "miracast", id: "mice:aa"), .mice)
        XCTAssertEqual(Way.of(kind: "miracast", id: "x", via: "mice"), .mice)
        XCTAssertNil(Way.of(kind: "roku", id: "roku:1"))
    }

    func testBadgesSayWhatTheWayCan() {
        XCTAssertEqual(Ways.badges(.luch, can: TVKind.luch.can), [.fast, .mirror, .media])
        XCTAssertEqual(Ways.badges(.browser), [.mirror], "a browser is no faster than its page, and plays no files")
        XCTAssertEqual(Ways.badges(.cast, can: TVKind.cast.can), [.mirror, .media], "Cast Streaming shows the screen")
        XCTAssertEqual(Ways.badges(.cast, can: ["media"]), [.media])
        XCTAssertEqual(Ways.badges(.cast, can: ["mirror", "media"]), [.mirror, .media])
        XCTAssertEqual(Ways.badges(.miracast), [.mirror])
        XCTAssertEqual(Ways.badges(.airplay, can: ["audio", "volume"], screen: false), [.audio, .speaker])
        XCTAssertEqual(Ways.badges(.dlna, can: TVKind.dlna.can), [.media])
    }

    func testALineWithoutTheScreenWhenTheWayCannotShowIt() {
        XCTAssertTrue(Ways.line(.cast, can: ["media"]).contains("videos and photos"))
        XCTAssertTrue(Ways.line(.cast, can: ["mirror", "media"]).contains("screen ~150 ms"))
        XCTAssertTrue(Ways.line(.dlna, can: ["media"]).contains("seconds late"), "DLNA has one line only")
    }

    func testTheIconsFitTheirBox() {
        for name in Ways.iconNames {
            for s in Ways.shapes(name)! {
                let box = s.path.boundingBoxOfPath
                XCTAssertFalse(box.isEmpty, name)
                XCTAssertTrue(CGRect(x: 0, y: 0, width: 16, height: 16).insetBy(dx: -0.01, dy: -0.01).contains(box),
                              "\(name): \(box)")
            }
            let image = Ways.image(name)!
            XCTAssertTrue(image.isTemplate, name)
            XCTAssertNotNil(image.cgImage(forProposedRect: nil, context: nil, hints: nil), name)
        }
    }

    // MARK: - the menu

    let tv = Receiver(id: "3f0c2a8e", name: "Living room TV", model: "Android TV", address: "192.168.1.41",
                      interfaceName: "en0", interfaceIndex: 4, port: 47800, service: "luch")
    var group: [Entry] {
        [Entry(kind: .luch, id: "3f0c2a8e", name: "Living room TV", model: "Android TV", address: "192.168.1.41",
               port: 47800),
         Entry(kind: .cast, id: "cast:1c4f", name: "Living room TV", model: "Chromecast", address: "192.168.1.41",
               port: 8009),
         Entry(kind: .dlna, id: "dlna:5f1c", name: "Living room TV", model: "", address: "192.168.1.41", port: 9197)]
    }

    func testARowShowsTheBestWayUntilAnotherIsPicked() {
        let auto = WayRow.of(tv, group: group, picked: nil)
        XCTAssertEqual(auto.way, .luch)
        XCTAssertEqual(auto.badges, [.fast, .mirror, .media])
        XCTAssertEqual(auto.choices.map(\.way), [.luch, .cast, .dlna])
        XCTAssertEqual(auto.choices.map(\.automatic), [true, false, false])

        let cast = WayRow.of(tv, group: group, picked: "cast")
        XCTAssertEqual(cast.way, .cast)
        XCTAssertEqual(cast.badges, [.mirror, .media])
        XCTAssertEqual(cast.line, Ways.line(.cast, can: TVKind.cast.can))
        XCTAssertEqual(cast.choices.map(\.picked), [false, true, false])

        XCTAssertEqual(WayRow.of(tv, group: group, picked: "airplay").way, .luch, "a way this TV has not: the best")
        let web = Receiver(id: "web-1b2c", name: "Browser", model: "", address: "192.168.1.9", interfaceName: "",
                           interfaceIndex: 0, port: 0, service: "web")
        XCTAssertEqual(WayRow.of(web, group: nil, picked: nil).way, .browser)
        let lone = Receiver(id: "dlna:5f1c", name: "Bedroom TV", model: "", address: "192.168.1.50",
                            interfaceName: "", interfaceIndex: 0, port: 9197, service: "dlna")
        XCTAssertEqual(WayRow.of(lone, group: nil, picked: nil).way, .dlna)
    }

    func testOtherWaysListsEveryWayWithItsLineTheAutomaticOneMarked() {
        var picked: [String?] = []
        let item = WayMenu.otherWays(WayRow.of(tv, group: group, picked: nil)) { picked.append($0) }!
        XCTAssertEqual(item.title, "Other ways…")
        let ways = item.submenu!.items.filter { $0.isEnabled }
        XCTAssertEqual(ways.map { $0.title.components(separatedBy: "\n")[0] }, ["Luch (automatic)", "Google Cast", "DLNA"])
        XCTAssertEqual(ways.map(\.state), [.on, .off, .off])
        XCTAssertTrue(ways[1].attributedTitle!.string.contains("Chromecast, Google TV"))
        XCTAssertNotNil(ways[1].image)
        for w in ways { (w.target as? MenuAction)?.fire() }
        XCTAssertEqual(picked, [nil, "cast", "dlna"], "the automatic one forgets a pick")

        let castPicked = WayMenu.otherWays(WayRow.of(tv, group: group, picked: "cast")) { _ in }!
        XCTAssertEqual(castPicked.submenu!.items.filter { $0.isEnabled }.map(\.state), [.off, .on, .off])
        XCTAssertNil(WayMenu.otherWays(WayRow.of(tv, group: Array(group.prefix(1)), picked: nil)) { _ in },
                     "one way: nothing to choose")
    }

    func testAPickedWayGoesWithACast() {
        let picks = WayPicks()
        let cast: [String: Any] = ["cmd": "cast", "items": ["/tmp/film.mp4"]]
        XCTAssertNil(picks.apply(cast, row: "3f0c2a8e")["options"])
        picks["3f0c2a8e"] = "dlna"
        XCTAssertEqual((picks.apply(cast, row: "3f0c2a8e")["options"] as? [String: Any])?["transport"] as? String,
                       "dlna")
        XCTAssertNil(picks.apply(["cmd": "media_cmd"], row: "3f0c2a8e")["options"], "only a cast")
        let own: [String: Any] = ["cmd": "cast", "options": ["transport": "luch"]]
        XCTAssertEqual((picks.apply(own, row: "3f0c2a8e")["options"] as? [String: Any])?["transport"] as? String,
                       "luch", "a transport already asked for stays")
    }

    // MARK: - what a row offers

    /// An XGIMI projector's AirPlay (the old way, no `deviceid`): videos and links, photos as stills keyed by FairPlay.
    func oldWayAirPlay() throws -> Entry {
        let txt = ["model": "AppleTV3,2", "srcvers": "220.68", "features": "0x527FFFF7,0x1E", "flags": "0x4"]
        return Entry(try XCTUnwrap(AirPlayDNS.device(address: "192.168.1.82", port: 7000, txt: txt,
                                                     instance: "Projector")))
    }

    func row(_ e: Entry) -> Receiver {
        Receiver(id: e.id, name: e.name, model: e.model, address: e.address, interfaceName: "", interfaceIndex: 0,
                 port: e.port, service: e.kind.rawValue)
    }

    /// What a row offers (files, links, photos) comes from what its device's ways do, not from their kinds: an old-way
    /// AirPlay projector plays videos and links, and shows photos as stills keyed by FairPlay; a speaker or a Miracast
    /// sink plays nothing.
    func testARowOffersWhatItsDevicesWaysDo() throws {
        let ap = try oldWayAirPlay()
        let dlna = Entry(kind: .dlna, id: "dlna:p", name: "Projector", model: "", address: "192.168.1.82", port: 1400)
        let mice = Entry(kind: .miracast, id: "miracast:p", name: "Projector", model: "", address: "192.168.1.82",
                         port: 7250)
        XCTAssertEqual(TVOffer.of([ap], row: ap.id), TVOffer(media: true, photo: true))
        XCTAssertTrue(TVOffer.of([ap], row: ap.id).files)
        XCTAssertEqual(TVOffer.of([ap], row: ap.id).types, [.audiovisualContent, .image, .pdf],
                       "the file panel offers pictures, and PDFs as pictures of their pages")
        XCTAssertEqual(TVOffer.of([ap, dlna], row: ap.id), TVOffer(media: true, photo: true))
        XCTAssertEqual(TVOffer.of([ap, mice], row: ap.id), TVOffer(media: true, photo: true))
        XCTAssertEqual(TVOffer.of([mice], row: mice.id), TVOffer(media: false, photo: false))
        XCTAssertFalse(TVOffer.of([mice], row: mice.id).files)
        // An AirPlay speaker: sound only, nothing to show.
        let pod = Entry(try XCTUnwrap(AirPlayDNS.device(
            address: "192.168.1.30", port: 7000,
            txt: ["deviceid": "AA:BB:CC:DD:EE:FF", "features": "0x4A7FDFD5,0x3C155FDE", "model": "AudioAccessory5,1"],
            instance: "Kitchen")))
        XCTAssertEqual(TVOffer.of([pod], row: pod.id), TVOffer(media: false, photo: false))
        // A Luch receiver among its ways shows documents too: the file panel takes any file.
        let luch = Entry(kind: .luch, id: "3f0c", name: "Projector", model: "", address: "192.168.1.82", port: 47800)
        XCTAssertEqual(TVOffer.of([luch, ap], row: ap.id).types, [])
        // Without its ways known yet, its kind's.
        XCTAssertEqual(TVOffer.of(nil, row: "dlna:x"), TVOffer(media: true, photo: true))
        XCTAssertEqual(TVOffer.of(nil, row: "miracast:x"), TVOffer(media: false, photo: false))

        // The row's badges and line are its device's too: the speaker neither mirrors nor plays files.
        let speaker = WayRow.of(row(pod), group: [pod], picked: nil)
        XCTAssertEqual(speaker.badges, [.audio])
        XCTAssertEqual(speaker.line, Ways.line(.airplay, can: ["audio", "volume"]))
        XCTAssertEqual(speaker.choices.map(\.line), [Ways.line(.airplay, can: ["audio", "volume"])])
    }

    /// A way picked by hand goes with a cast only when it can play what is cast: an old-way AirPlay projector picked
    /// by hand takes photos too (stills keyed by FairPlay); a way the TV has not is passed by.
    func testAPickedWayGoesWithACastItCanPlay() throws {
        let ap = try oldWayAirPlay()
        let dlna = Entry(kind: .dlna, id: "dlna:p", name: "Projector", model: "", address: "192.168.1.82", port: 1400)
        let picks = WayPicks()
        picks[dlna.id] = "airplay"
        let film: [String: Any] = ["cmd": "cast", "items": ["/tmp/film.mp4"]]
        let photo: [String: Any] = ["cmd": "cast", "items": ["/tmp/a.jpg", "/tmp/b.png"]]
        let transport = { (r: [String: Any]) in (r["options"] as? [String: Any])?["transport"] as? String }
        XCTAssertEqual(transport(picks.apply(film, row: dlna.id, group: [dlna, ap])), "airplay")
        XCTAssertEqual(transport(picks.apply(photo, row: dlna.id, group: [dlna, ap])), "airplay", "stills")
        picks[dlna.id] = "miracast"
        XCTAssertNil(transport(picks.apply(film, row: dlna.id, group: [dlna, ap])), "a way it has not")
        // The TV's own pick for a photo takes DLNA first, then the AirPlay way's stills.
        XCTAssertEqual(pickMedia([[dlna, ap]], id: ap.id, forced: nil, need: "photo")?.kind, .dlna)
        XCTAssertEqual(pickMedia([[ap]], id: ap.id, forced: nil, need: "photo")?.kind, .airplay)
        XCTAssertEqual(pickMedia([[dlna, ap]], id: ap.id, forced: .airplay, need: "photo")?.kind, .airplay)
        XCTAssertEqual(pickMedia([[dlna, ap]], id: ap.id, forced: .airplay, need: "media")?.kind, .airplay)
    }

    /// An album or a PDF playing on a TV without Luch: the menu turns its pictures and pages (the states' `photos` and
    /// `photo_index`); one picture or a video has no turns.
    func testTheMenuTurnsATVsAlbumAndPages() {
        var st = MediaStatePayload(state: "playing")
        st.extra = ["photos": .int(3), "photo_index": .int(0)]
        XCTAssertEqual(TVTurns.of(kind: "photo", state: st),
                       TVTurns(label: "Photos · 1 of 3", prev: false, next: true, slideshow: false, paused: false))
        st.extra["photo_index"] = .int(2)
        st.extra["interval"] = .double(5)
        st.state = "paused"
        XCTAssertEqual(TVTurns.of(kind: "doc", state: st),
                       TVTurns(label: "Document · page 3 of 3", prev: true, next: false, slideshow: true, paused: true))
        st.extra["photos"] = .int(1)
        XCTAssertNil(TVTurns.of(kind: "photo", state: st), "one picture: nothing to turn")
        XCTAssertNil(TVTurns.of(kind: "media", state: MediaStatePayload(state: "playing")))
    }

    // MARK: - pictures

    /// The rows and "Other ways…" as the menu draws them, light and dark, saved when LUCH_SHOTS names a folder.
    @MainActor
    func testScreenshots() throws {
        guard let dir = ProcessInfo.processInfo.environment["LUCH_SHOTS"] else {
            throw XCTSkip("LUCH_SHOTS not set")
        }
        let rows: [(Receiver, [Entry]?, String?)] = [
            (tv, group, nil),
            (Receiver(id: "cast:9a", name: "Bedroom Chromecast", model: "Chromecast", address: "192.168.1.42",
                      interfaceName: "", interfaceIndex: 0, port: 8009, service: "cast"), nil, nil),
            (Receiver(id: "dlna:77", name: "Kitchen TV", model: "", address: "192.168.1.43", interfaceName: "",
                      interfaceIndex: 0, port: 9197, service: "dlna"), nil, nil),
            (Receiver(id: "web-1b2c", name: "Browser on the TV", model: "", address: "192.168.1.44",
                      interfaceName: "", interfaceIndex: 0, port: 0, service: "web"), nil, nil),
        ]
        var main: [NSMenuItem] = []
        for (r, g, p) in rows {
            let item = NSMenuItem(title: r.name, action: nil, keyEquivalent: "")
            let row = WayRow.of(r, group: g, picked: p)
            item.image = Ways.image(row.way.icon)
            item.attributedTitle = WayMenu.title(r.name, badges: row.badges)
            main.append(item)
        }
        let row = WayRow.of(tv, group: group, picked: nil)
        let sub: [NSMenuItem] = [WayMenu.header(row), .separator(), NSMenuItem(title: "Mirror Screen", action: nil, keyEquivalent: ""),
                   .separator()] + WayMenu.otherWays(row) { _ in }!.submenu!.items
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try MenuPicture.save(main, to: "\(dir)/mac-menu-rows-\(name).png", appearance: appearance)
            try MenuPicture.save(sub, to: "\(dir)/mac-menu-other-ways-\(name).png", appearance: appearance)
        }
    }
}

/// Draws menu items the way a menu lays them out (tick, icon, title), for a picture: a real NSMenu draws only on
/// screen.
@MainActor
enum MenuPicture {
    static func save(_ items: [NSMenuItem], to path: String, appearance: NSAppearance.Name) throws {
        let width: CGFloat = 470
        let heights: [CGFloat] = items.map { $0.isSeparatorItem ? 11 : ($0.attributedTitle?.string.contains("\n") == true ? 38 : 22) }
        let height = heights.reduce(10, +)
        let view = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        view.appearance = NSAppearance(named: appearance)
        view.wantsLayer = true
        view.layer?.cornerRadius = 8
        view.layer?.backgroundColor = (appearance == .darkAqua ? NSColor(white: 0.17, alpha: 1)
            : NSColor(white: 0.96, alpha: 1)).cgColor
        var y = height - 5
        for (item, h) in zip(items, heights) {
            y -= CGFloat(h)
            if item.isSeparatorItem {
                let line = NSBox(frame: NSRect(x: 12, y: y + 5, width: width - 24, height: 1))
                line.boxType = .separator
                view.addSubview(line)
                continue
            }
            if item.state == .on {
                let tick = NSImageView(frame: NSRect(x: 8, y: y + (CGFloat(h) - 14) / 2, width: 14, height: 14))
                tick.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)
                tick.contentTintColor = .labelColor
                view.addSubview(tick)
            }
            if let image = item.image {
                let icon = NSImageView(frame: NSRect(x: 26, y: y + (CGFloat(h) - 16) / 2, width: 16, height: 16))
                icon.image = image
                icon.contentTintColor = item.isEnabled ? .labelColor : .secondaryLabelColor
                view.addSubview(icon)
            }
            let text = NSTextField(labelWithAttributedString: item.attributedTitle ?? NSAttributedString(
                string: item.title, attributes: [.font: NSFont.menuFont(ofSize: 0),
                                                 .foregroundColor: item.isEnabled ? NSColor.labelColor
                                                     : NSColor.secondaryLabelColor]))
            text.frame = NSRect(x: 48, y: y + 2, width: width - 56, height: CGFloat(h) - 4)
            view.addSubview(text)
        }
        let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.appearance!.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: rep) }
        let png = rep.representation(using: .png, properties: [:])!
        try png.write(to: URL(fileURLWithPath: path))
    }
}

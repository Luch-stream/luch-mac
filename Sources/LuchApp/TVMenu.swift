// The menu of a TV without Luch (a Chromecast, a DLNA TV, a Miracast sink, an AirPlay screen, or a Luch TV reached
// another way): what it can do, for the mouse, as luchctl does it. Showing this screen comes first, the way
// TVMirroring.swift takes; files and links after it on the TVs that play them.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import LuchNet
import LuchProto
import LuchTV
import UniformTypeIdentifiers

/// What a TV's menu offers: videos, sound and links ("media"), photos, from what its device's ways do (`Entry.can`),
/// not from their kinds: an old-way AirPlay projector plays videos and links but shows photos only through another of
/// its ways (DLNA, Cast); an AirPlay speaker or a Miracast sink plays nothing.
struct TVOffer: Equatable {
    var media: Bool
    var photo: Bool
    /// Documents too (a Luch receiver among its ways): any file goes.
    var doc = false
    /// A speaker (nothing to look at on any of its ways): sound files only, no links.
    var audioOnly = false

    /// "Show File…".
    var files: Bool { media || photo }

    /// The file panel's kinds: those the TV plays (a PDF where it shows pictures: its pages go as such); empty: any.
    var types: [UTType] {
        if audioOnly { return [UTType.audio] }
        return doc ? [] : (media ? [UTType.audiovisualContent] : []) + (photo ? [UTType.image, .pdf] : [])
    }

    /// `group` is the row's ways (TVs.groups); without them yet, the row's kind's.
    static func of(_ group: [Entry]?, row: String) -> TVOffer {
        let can = group?.map(\.can) ?? [TVKind.of(row).can]
        let media = can.contains { $0.contains("media") }
        return TVOffer(media: media, photo: can.contains { $0.contains("photo") }, doc: can.contains { $0.contains("doc") },
                       audioOnly: media && group.map { !$0.isEmpty && $0.allSatisfy { !$0.screen } } ?? false)
    }
}

/// The turns of an album or a PDF's pages playing on a TV without Luch, from its states' `photos` and `photo_index`
/// (and `interval`, a slideshow); nil when there is one picture or none.
struct TVTurns: Equatable {
    var label: String
    var prev: Bool
    var next: Bool
    var slideshow: Bool
    var paused: Bool

    static func of(kind: String?, state: MediaStatePayload) -> TVTurns? {
        guard case let .int(count)? = state.extra["photos"], count > 1 else { return nil }
        let at: Int
        if case let .int(i)? = state.extra["photo_index"] { at = i } else { at = 0 }
        let label = kind == "doc" ? "Document · page \(at + 1) of \(count)" : "Photos · \(at + 1) of \(count)"
        let slideshow: Bool
        if case .some(.null) = state.extra["interval"] { slideshow = false } else { slideshow = state.extra["interval"] != nil }
        return TVTurns(label: label, prev: at > 0, next: at + 1 < count, slideshow: slideshow,
                       paused: state.state == "paused")
    }
}

extension AppDelegate {
    func tvMenu(_ r: Receiver) -> NSMenu {
        // The way and what it does come first, from decorate() (WayMenu.swift).
        let m = NSMenu()
        tvMirrorItems(r).forEach(m.addItem)
        // What its ways play: a TV that only shows the screen plays no files or links from here.
        let groups = caster.tvs.groups(luch: Caster.entries(receivers))
        let offer = TVOffer.of(groups.first { $0.contains { $0.id == r.id } }, row: r.id)
        // A Cast or DLNA speaker's own volume, with nothing cast to it (its sound from this Mac, or nothing).
        let speakerVolume = { [weak self] in
            guard let self, self.caster.tvs.session(r.id) == nil, self.caster.tvs.ownVolumeWay(groups, row: r.id) != nil
            else { return }
            let v = self.caster.tvs.ownVolume(r.id)
            m.addItem(.separator())
            m.addItem(self.tvVolumeItem(r, level: v?.level.map { Int($0.rounded()) }, muted: v?.muted ?? false))
        }
        guard offer.files else {
            if let move = moveItem(r) { m.addItem(.separator()); m.addItem(move) }
            speakerVolume()
            return m
        }
        m.addItem(.separator())
        let fileTitle = offer.audioOnly ? "Play Sound File…" : offer.media ? "Show File…" : "Show Photos…"
        m.addItem(.run(fileTitle, symbol: offer.audioOnly ? "music.note" : offer.media ? "doc" : "photo") { [weak self] in
            self?.chooseFiles(for: r, types: offer.types)
        })
        if offer.media && !offer.audioOnly {
            let link = Self.clipboardLink()
            let linkTitle = link.flatMap { URL(string: $0)?.host }.map { "Show Link from Clipboard (\($0))" }
                ?? "Show Link from Clipboard"
            m.addItem(.run(linkTitle, enabled: link != nil, symbol: "link") { [weak self] in
                if let link { self?.send(["cmd": "cast", "items": [link]], to: r) }
            })
        }
        guard let s = caster.tvs.session(r.id) else {
            if let move = moveItem(r) { m.addItem(.separator()); m.addItem(move) }
            speakerVolume()
            return m
        }

        m.addItem(.separator())
        let state = s.state
        if s.kind != "media" {
            // Pictures: an album or a PDF's pages turn, a slideshow pauses; nothing to seek.
            if let t = TVTurns.of(kind: s.kind, state: state) {
                m.addItem(.label(t.label))
                let doc = s.kind == "doc"
                m.addItem(.run(doc ? "Previous Page" : "Previous Photo", enabled: t.prev, symbol: "chevron.left") { [weak self] in
                    self?.send(["cmd": "page", "what": "prev"], to: r)
                })
                m.addItem(.run(doc ? "Next Page" : "Next Photo", enabled: t.next, symbol: "chevron.right") { [weak self] in
                    self?.send(["cmd": "page", "what": "next"], to: r)
                })
                if t.slideshow {
                    m.addItem(.run(t.paused ? "Go On with the Slideshow" : "Pause the Slideshow",
                                   symbol: t.paused ? "play.fill" : "pause.fill") { [weak self] in
                        self?.send(["cmd": "media_cmd", "media": ["do": "toggle"]], to: r)
                    })
                }
            } else {
                m.addItem(.label(s.kind == "doc" ? "Document" : "Photo"))
            }
            m.addItem(.run("Stop Showing", symbol: "xmark.circle") { [weak self] in self?.send(["cmd": "stop_cast"], to: r) })
            return m
        }
        let playing = state.state == "playing"
        var line = (state.state ?? "loading").capitalized
        if let pos = state.pos {
            line += " · " + Self.clock(pos)
            if let dur = state.dur { line += " / " + Self.clock(dur) }
        }
        m.addItem(.label(line))
        m.addItem(.run(playing ? "Pause" : "Play", symbol: playing ? "pause.fill" : "play.fill") { [weak self] in
            self?.send(["cmd": "media_cmd", "media": ["do": "toggle"]], to: r)
        })
        m.addItem(.run("Back 10 s", symbol: "gobackward.10") { [weak self] in
            self?.send(["cmd": "media_cmd", "media": ["do": "skip", "by": -10]], to: r)
        })
        m.addItem(.run("Forward 30 s", symbol: "goforward.30") { [weak self] in
            self?.send(["cmd": "media_cmd", "media": ["do": "skip", "by": 30]], to: r)
        })
        if s.device.can.contains("rate") {
            let speed = NSMenuItem(title: "Speed", action: nil, keyEquivalent: "")
            let speeds = NSMenu()
            let now = state.rate ?? 1
            for rate in [0.75, 1, 1.25, 1.5, 2] {
                let item = NSMenuItem.run(rate == 1 ? "Normal" : String(format: "%g×", rate)) { [weak self] in
                    self?.send(["cmd": "media_cmd", "media": ["do": "rate", "rate": rate]], to: r)
                }
                if abs(rate - now) < 0.01 { item.state = .on }
                speeds.addItem(item)
            }
            speed.submenu = speeds
            m.addItem(speed)
        }
        m.addItem(.run("Stop Showing", symbol: "xmark.circle") { [weak self] in self?.send(["cmd": "stop_cast"], to: r) })
        // Last among the show's controls (PROTOCOL.md 4p).
        if let move = moveItem(r) { m.addItem(move) }

        // The volume of such a TV is reached through what plays on it.
        m.addItem(.separator())
        m.addItem(tvVolumeItem(r, level: s.volume?.level.map { Int($0.rounded()) }, muted: s.volume?.muted ?? false))
        return m
    }

    /// Volume ▸ a slider, Louder, Quieter, Mute: `volume` commands to row `r`.
    func tvVolumeItem(_ r: Receiver, level: Int?, muted: Bool) -> NSMenuItem {
        let parent = NSMenuItem(title: "Volume", action: nil, keyEquivalent: "")
        parent.image = NSImage(systemSymbolName: "speaker.wave.2", accessibilityDescription: nil)
        parent.title = LevelsBoard.volumeTitle(level: level, muted: muted)
        let menu = NSMenu()
        let row = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 26))
        let slider = NSSlider(value: Double(level ?? 0), minValue: 0, maxValue: 100, target: nil, action: nil)
        slider.isContinuous = false
        slider.controlSize = .small
        slider.frame = NSRect(x: 20, y: 4, width: 186, height: 18)
        let act = MenuAction { [weak self, weak slider] in
            guard let slider else { return }
            self?.send(["cmd": "volume", "what": String(Int(slider.doubleValue.rounded()))], to: r)
        }
        slider.target = act
        slider.action = #selector(MenuAction.fire)
        row.addSubview(slider)
        let sliderItem = NSMenuItem()
        sliderItem.view = row
        sliderItem.representedObject = act
        menu.addItem(sliderItem)
        menu.addItem(.run("Louder", symbol: "speaker.plus") { [weak self] in self?.send(["cmd": "volume", "what": "+"], to: r) })
        menu.addItem(.run("Quieter", symbol: "speaker.minus") { [weak self] in self?.send(["cmd": "volume", "what": "-"], to: r) })
        menu.addItem(.run(muted ? "Unmute" : "Mute", symbol: muted ? "speaker.wave.2" : "speaker.slash") { [weak self] in
            self?.send(["cmd": "volume", "what": muted ? "unmute" : "mute"], to: r)
        })
        parent.submenu = menu
        return parent
    }
}

// Several pictures on a TV without Luch, one at a time, as luchd's album.rs and luch-win's src/tvs/album.rs: a `photo`
// message with several items (an album), or a PDF's pages drawn as pictures (PDFPages). DLNA and Google Cast show each
// picture by its link (DLNA.showAlbum, CastV2.play), AirPlay mirrors it as a still (AirPlayStill.run). Each turns on
// `media_cmd` `{"do":"photo_index","index":n}`, `next` and `prev`, and tells `photos` and `photo_index` with its
// states, as a Luch receiver does. A slideshow (`interval`, at least 2 s) turns by itself, the last to the first;
// `pause`, `play` and `toggle` stop and go on, a turn by hand starts the interval again.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto

final class Album {
    /// Every how long a slideshow may turn: shorter would be a video, and a TV that fetches each picture cannot keep up.
    static let minInterval = 2.0

    let items: [Media]
    private(set) var index: Int
    let interval: Double?
    private(set) var paused = false
    private var due: Double?
    let prepare: Prepare?

    /// Whether `m` goes as an album: several pictures, a slideshow, or pages made as they come.
    static func wanted(_ m: Media) -> Bool {
        m.photo && (m.photos.count > 1 || m.interval != nil || m.prepare != nil)
    }

    init(_ m: Media) {
        items = m.photos.isEmpty ? [m] : m.photos
        index = min(max(m.photos.isEmpty ? 0 : m.photoIndex, 0), items.count - 1)
        interval = m.interval.map { max(Album.minInterval, $0) }
        prepare = m.prepare
        restart()
    }

    var count: Int { items.count }
    /// Whether the TV playing `url` plays one of this album's pictures (the one shown, or one a failed turn left there):
    /// anything else is another sender's.
    func holds(_ url: String) -> Bool { items.contains { DLNA.sameLink(url, $0.url) } }
    var shown: Media { items[index] }
    /// The state told: a paused slideshow is "paused".
    var state: String { paused ? "paused" : "playing" }

    enum Turn: Equatable {
        case to(Int)
        case pause(Bool)
    }

    /// The turn `c` asks for; nil when it is no album command (the session answers it, or says it has no such).
    func turn(_ c: MediaCmdPayload) -> Result<Turn, TVError>? {
        switch c.do ?? "" {
        case "photo_index":
            let n: Int?
            switch c.extra["index"] {
            case .int(let i)?: n = i
            case .double(let d)?: n = Int(d)
            default: n = nil
            }
            guard let n else { return .failure(TVError("photo_index needs index")) }
            guard (0..<count).contains(n) else { return .failure(TVError("photo \(n) of \(count): there is no such")) }
            return .success(.to(n))
        case "next": return .success(.to(min(index + 1, count - 1)))
        case "prev": return .success(.to(max(index - 1, 0)))
        case "pause" where interval != nil: return .success(.pause(true))
        case "play" where interval != nil: return .success(.pause(false))
        case "toggle" where interval != nil: return .success(.pause(!paused))
        default: return nil
        }
    }

    /// Picture `n` ready to be fetched (drawn, for a PDF's page).
    func ready(_ n: Int) throws { try prepare?.ready(n) }

    /// The TV shows picture `n` now; a slideshow waits its interval from here.
    func turned(_ n: Int) {
        index = n
        restart()
    }

    func pause(_ on: Bool) {
        paused = on
        restart()
    }

    private func restart() { due = interval.map { now() + $0 } }

    /// A turn that did not happen: a slideshow waits its interval again before the next try.
    func missed(_ why: String) {
        log("tv: slideshow: \(why)")
        restart()
    }

    /// When a slideshow turns next; nil: not by itself.
    var deadline: Double? { paused || count < 2 ? nil : due }

    /// The picture a slideshow turns to now, if it is time.
    func dueTurn() -> Int? {
        guard let d = deadline, now() >= d else { return nil }
        return (index + 1) % count
    }

    /// What is told with every state from now on.
    func tell(_ t: Teller) {
        t.with("photos", .int(count))
        t.with("photo_index", .int(index))
        t.with("interval", interval.map { .double($0) })
    }

    /// Tells the album's state now.
    func say(_ t: Teller) {
        tell(t)
        t.tell(state, pos: 0, dur: nil, rate: 0)
    }

    /// Does an ask that is the album's: `show` puts a picture on the TV. Nil when it is not the album's.
    func answer(_ c: MediaCmdPayload, tell: Teller, show: (Media) throws -> Void) -> Result<VolumePayload?, TVError>? {
        if c.do == "state" {
            say(tell)
            return .success(nil)
        }
        guard let t = turn(c) else { return nil }
        switch t {
        case .failure(let e): return .failure(e)
        case .success(.pause(let on)):
            pause(on)
            say(tell)
            return .success(nil)
        case .success(.to(let n)):
            if n == index {
                restart()
                say(tell)
                return .success(nil)
            }
            do {
                try ready(n)
                try show(items[n])
                turned(n)
                say(tell)
                return .success(nil)
            } catch {
                return .failure(TVError(error.localizedDescription))
            }
        }
    }

    /// A slideshow's turn, if it is time: shown, told by the receiver's clock.
    func tick(tell: Teller, show: (Media) throws -> Void) {
        guard let n = dueTurn() else { return }
        do {
            try ready(n)
            try show(items[n])
            turned(n)
        } catch {
            log("tv: slideshow: \(error.localizedDescription)")
            restart()
        }
        say(tell)
    }
}

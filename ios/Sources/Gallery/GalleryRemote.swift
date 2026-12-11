// The phone as the remote of what it shows on the TV: the list being paged through, what is up on the TV, turning
// (a photo_index within the list on the TV, else a new list or a video), the video's controls, the slideshow, and
// following the TV's own remote (PROTOCOL.md 4a, 4b). The rules are LuchGallery's; this is their PhotoKit side.
// SPDX-License-Identifier: GPL-3.0-or-later
import LuchCast
import LuchGallery
import LuchNet
import LuchProto
import Observation
import Photos
import UIKit

@MainActor
@Observable
final class GalleryRemote {
    /// What the pages go through: the album around the tapped item, or the picked ones.
    private(set) var assets: [PHAsset] = []
    /// The page up on the phone; the TV follows it, and it follows the TV.
    private(set) var position = 0
    private(set) var show = TVShow()
    private(set) var busy = false
    private(set) var preparing: Preparing?
    /// What went to the TV for the item up there.
    private(set) var form: SentForm?
    var problem: String?
    /// The phone's slideshow; nil when off.
    private(set) var slideshow: Slideshow?
    /// The controller is on screen.
    var presented = false
    /// A finger is moving the pages: the TV's turns wait.
    var dragging = false

    let tvs: TVs
    private var video: [Bool] = []
    private var forms: [String: SentForm] = [:]
    private var follow = PageFollow()
    private var requested: Int?
    private var retryAfterPairing: Int?
    private var ticker: Task<Void, Never>?
    private var client: String?
    private var zoomOut: Message?
    private var zoomSending = false
    /// Bumped by each `start`: a turn that was waiting (connecting, making a link, sending) when the list changed
    /// gives up instead of reading the new list with the old list's positions or marking the new show.
    private var generation = 0

    /// A turn of a list that is no longer up.
    private struct Superseded: Error {}

    /// At most this many items around the tapped one go into the pager (and the TV's lists come from them).
    static let window = 1000

    init(tvs: TVs) {
        self.tvs = tvs
        tvs.onMessage = { [weak self] m in self?.heard(m) }
        AssetServer.shared.onProgress = { [weak self] p in
            Task { @MainActor in
                // Sending is told from the file server's thread: one late after the show ended does not bring it back.
                guard let self, p?.stage != .send || self.isShowing || self.busy else { return }
                self.preparing = p
            }
        }
    }

    var isShowing: Bool { show.step != nil }
    /// What is being made or sent for the photo up on the phone: the TV fetching the next one ahead is not told.
    var preparingCurrent: Preparing? {
        preparing.flatMap { $0.assetID == current?.localIdentifier ? $0 : nil }
    }
    var current: PHAsset? { asset(position) }
    var upOnTV: PHAsset? { show.step.flatMap { asset($0.up) } }

    private func asset(_ i: Int) -> PHAsset? { assets.indices.contains(i) ? assets[i] : nil }

    /// What went to the TV for item `i`, if it is in the list.
    private func sentForm(_ i: Int) -> SentForm? { asset(i).flatMap { forms[$0.localIdentifier] } }

    // MARK: - starting and turning

    /// The person tapped `index` of `fetch` (an album).
    func start(_ fetch: PHFetchResult<PHAsset>, at index: Int) {
        let lo = max(0, index - Self.window / 2)
        let hi = min(fetch.count, lo + Self.window)
        let list = fetch.objects(at: IndexSet(integersIn: lo..<hi))
        start(list, at: index - lo)
    }

    /// A show of `list` (the picked ones, in the order they were picked), from `index`.
    func start(_ list: [PHAsset], at index: Int) {
        guard !list.isEmpty else { return }
        if isShowing, let c = client { AssetServer.shared.forget(client: c) }
        generation += 1
        assets = list
        video = list.map { $0.mediaType == .video }
        forms = [:]
        show = TVShow()
        follow.reset(0)
        position = min(max(0, index), list.count - 1)
        presented = true
        turn(to: position)
    }

    /// The phone's page moved to `p`: the TV goes there too (the latest turn wins when several come quickly).
    func turn(to p: Int) {
        guard assets.indices.contains(p) else { return }
        position = p
        slideshow?.restart()
        requested = p
        guard !busy else { return }
        busy = true
        Task {
            while let next = requested {
                requested = nil
                await go(next)
            }
            busy = false
        }
    }

    func next() { turn(to: position + 1) }
    func previous() { turn(to: position - 1) }

    private func go(_ p: Int) async {
        let gen = generation
        do {
            let session = try await tvs.connect()
            try still(gen)
            guard assets.indices.contains(p) else { return }
            let r = ReceiverAbilities(session.welcome)
            try AssetServer.shared.start()
            client = session.receiver.address
            switch ShowPlan.turn(show.step, video, to: p) {
            case .nothing:
                return
            case let .index(i):
                await session.send(.photoIndex(PhotoIndexPayload(index: i)))
                try still(gen)
                show.turned(i)
                form = sentForm(p)
                prefetchAround(p, r)
            case let .send(step):
                try await send(step, session, r, gen)
            }
            problem = nil
            BackgroundKeeper.shared.showing(video: show.step?.video)
        } catch is Superseded {
            // `start` put up another list meanwhile; its own turn is next.
        } catch ConnectError.pairingNeeded {
            if gen == generation { retryAfterPairing = p }
        } catch {
            if gen == generation { problem = error.localizedDescription }
        }
    }

    /// Throws when `start` changed the list since generation `gen`.
    private func still(_ gen: Int) throws {
        guard gen == generation else { throw Superseded() }
    }

    private func send(_ step: ShowStep, _ session: CastSession, _ r: ReceiverAbilities, _ gen: Int) async throws {
        let host = session.localAddress
        let client = session.receiver.address
        // The step is of this list (made from it just now); the awaits below may see another.
        guard let up = asset(step.up) else { throw Superseded() }
        if step.video {
            guard r.playsMedia else {
                let name = session.receiver.name
                throw AssetError.unavailable(tr("\(name) не показывает видео", uk: "\(name) не показує відео"))
            }
            let (payload, f) = try await AssetServer.shared.video(up, for: r, client: client, host: host)
            try still(gen)
            _ = try await session.show(.media(payload))
            try still(gen)
            form = f
        } else {
            guard r.showsPhotos else {
                let name = session.receiver.name
                throw AssetError.unavailable(tr("\(name) не показывает фото", uk: "\(name) не показує фото"))
            }
            var items: [PhotoItem] = []
            for p in step.positions {
                guard let a = asset(p) else { throw Superseded() }
                let (item, f) = AssetServer.shared.photoItem(a, for: r, client: client, host: host)
                items.append(item)
                forms[a.localIdentifier] = f
            }
            // The photo up goes first: downloaded from iCloud (or made JPEG) before the TV asks, so the TV never
            // waits on a link that is still being made.
            try await AssetServer.shared.prefetch(up, for: r)
            try still(gen)
            _ = try await session.show(.photo(PhotoPayload(index: step.index, items: items)))
            try still(gen)
            form = forms[up.localIdentifier]
            prefetchAround(step.up, r)
        }
        show.sent(step)
        follow.reset(show.tvTurns)
    }

    /// The next two photos and the previous one, made while the TV shows this one.
    private func prefetchAround(_ p: Int, _ r: ReceiverAbilities) {
        let near = [p + 1, p + 2, p - 1].filter { assets.indices.contains($0) && video.indices.contains($0) && !video[$0] }
            .map { assets[$0] }
        Task.detached(priority: .utility) {
            for a in near { try? await AssetServer.shared.prefetch(a, for: r) }
        }
    }

    // MARK: - the TV's side

    private func heard(_ m: Message) {
        let wasVideo = show.step?.video == true
        var ended = false
        if case let .stop(s) = m { ended = s.reason == "ended" }
        guard show.receive(m) else { return }
        if case .photoIndex = m {
            slideshow?.restart()
            if let to = follow.follow(tvTurns: show.tvTurns, upAt: show.step?.up, at: position, dragging: dragging) {
                position = to
            }
            if let up = show.step?.up { form = sentForm(up) }
        }
        if show.step == nil {
            // Back on the TV, or the video's end. A slideshow goes on after a video; otherwise the show is over.
            if ended, wasVideo, let s = slideshow, position + 1 < assets.count || s.loops {
                show = TVShow()
                turn(to: position + 1 < assets.count ? position + 1 : 0)
                return
            }
            finish()
        }
    }

    // MARK: - controls

    /// The person pinched, dragged or double-tapped the photo up: the TV looks at the same part. Sent as fast as
    /// the connection takes them, the last one always (PROTOCOL.md 4a).
    func zoom(_ v: PhotoView) {
        guard let m = show.zoomed(v), let s = tvs.session else { return }
        zoomOut = m
        guard !zoomSending else { return }
        zoomSending = true
        Task {
            while let next = zoomOut {
                zoomOut = nil
                await s.send(next)
            }
            zoomSending = false
        }
    }

    func command(_ c: MediaCmdPayload) {
        guard let s = tvs.session else { return }
        Task { await s.command(c) }
    }

    /// Starts the slideshow (or changes its pace); with no interval and one running, stops it.
    func toggleSlideshow(interval: TimeInterval? = nil) {
        if slideshow != nil && interval == nil {
            slideshow = nil
            ticker?.cancel()
            return
        }
        slideshow = Slideshow(interval: interval ?? slideshow?.interval ?? 5)
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, let s = self.slideshow, !self.busy, !self.dragging else { continue }
                let isVideo = self.video.indices.contains(self.position) && self.video[self.position]
                let ended = self.show.clock?.state == "ended"
                if let to = s.next(at: Date(), position: self.position, count: self.assets.count, isVideo: isVideo,
                                   videoEnded: ended) {
                    self.turn(to: to)
                }
            }
        }
    }

    /// Stops what the TV shows from this phone.
    func stop() {
        if let s = tvs.session { Task { await s.stop() } }
        finish()
    }

    private func finish() {
        slideshow = nil
        ticker?.cancel()
        if show.step != nil { show.end("sender") }
        if let c = client { AssetServer.shared.forget(client: c) }
        form = nil
        preparing = nil
        presented = false
        BackgroundKeeper.shared.showing(video: nil)
    }

    /// The TV was paired: what was asked for before goes now.
    func pairingDone() {
        if let p = retryAfterPairing {
            retryAfterPairing = nil
            turn(to: p)
        }
    }
}

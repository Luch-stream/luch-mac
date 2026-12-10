// The menu-bar mark and the rows' icons from what the app knows, as flags (luch-parity spec/icons.json): never from
// the words of its status line.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import LuchWays

/// What is going on, for the menu-bar mark.
struct TrayFacts: Equatable {
    /// This Mac's own mirror (Luch) is on, its screen or its sound.
    var mirroring = false
    /// Something of this Mac's shows on a TV: a file, a link, a TV mirror, a group.
    var tvShowing = false
    /// macOS's own AirPlay mirror, asked for by Luch.
    var systemMirroring = false
    /// This Mac shows another's screen.
    var receiving = false
    /// A start in flight: connecting, switching, macOS asked to mirror.
    var starting = false
    var paused = false
    /// The pairing window waits for the code or for Allow on the TV.
    var pairingPrompt = false
    /// The TV asks for Allow on its remote.
    var allowPrompt = false
    /// A TV asks for this Mac's screen (the question is up).
    var screenQuestion = false
    /// The last start failed (an ordinary stop is no failure).
    var failed = false
    var needsScreenRecording = false
}

/// What a row knows of its show, for the icon at its start.
struct RowFacts: Equatable {
    /// This Mac's mirror goes to this row, and whether it is still connecting.
    var mirror = false
    var mirrorStarting = false
    /// A Luch receiver shows a file of this Mac's, and its media state.
    var luchShowing = false
    var luchState: String?
    /// A cast to a TV without Luch, and its last media_state (nil before the TV said one).
    var media = false
    var mediaState: String?
    /// A TV mirror (Cast, AirPlay, DLNA, Miracast) to this row, and whether it has started.
    var tvMirror = false
    var tvMirrorStarted = false
    /// macOS's own AirPlay mirror goes to this row, and macOS was seen mirroring.
    var systemMirror = false
    var systemMirrorSeen = false
}

/// The start of this Mac's own mirror: busy while it connects, Allow pressed on the TV, and which start is the live
/// one. Each start has a token, counted up (never an engine's address, which a freed engine may give back): a start
/// that ends after it was replaced or stopped touches nothing.
struct StartFlags: Equatable {
    private(set) var starting = false
    private(set) var allowPrompt = false
    /// The start the flags are about (a switch's pause, then the engine connecting).
    private var owner: Int?
    /// The engine that is this Mac's mirror now, from its start until it ends.
    private var live: Int?

    /// A switch: the old session goes first; `token` is the start queued after it.
    mutating func switching(_ token: Int) {
        starting = true
        allowPrompt = false
        owner = token
        live = nil
    }

    mutating func began(_ token: Int) {
        starting = true
        allowPrompt = false
        owner = token
        live = token
    }

    /// The queued start may begin: no Stop and no other start came meanwhile.
    func owns(_ token: Int) -> Bool { owner == token }

    func isLive(_ token: Int) -> Bool { live == token }

    mutating func allow(_ token: Int) {
        if owner == token { allowPrompt = true }
    }

    /// The start went through: true when it is still the live one (else its engine is to be stopped).
    mutating func started(_ token: Int) -> Bool {
        guard live == token else { return false }
        starting = false
        allowPrompt = false
        owner = nil
        return true
    }

    /// The start failed: true when it was the live one (its failure is then this Mac's).
    mutating func failed(_ token: Int) -> Bool {
        guard live == token else { return false }
        clear()
        return true
    }

    enum Stopped: Equatable {
        /// Replaced or stopped from the menu: its end is not this Mac's mirror's.
        case notLive
        /// The live mirror ended by itself.
        case ended
        /// It ended by itself before its start returned: the start failed.
        case endedStarting
    }

    /// The engine ended.
    mutating func stopped(_ token: Int) -> Stopped {
        guard live == token else { return .notLive }
        let wasStarting = starting && owner == token
        clear()
        return wasStarting ? .endedStarting : .ended
    }

    enum Queued: Equatable {
        case begin, stopped, replaced
    }

    /// The start queued after a switch's pause: it begins, a Stop cancelled it, or another start took its place.
    func queued(_ token: Int) -> Queued {
        if owner == token { return .begin }
        return starting || live != nil ? .replaced : .stopped
    }

    /// A Stop: nothing starts or shows after it.
    mutating func clear() {
        starting = false
        allowPrompt = false
        owner = nil
        live = nil
    }
}

/// macOS's own AirPlay mirror, looked at every few seconds: it may take a few looks to begin; once seen, the first
/// look without it is its end.
struct SystemMirrorWatch: Sendable {
    let grace: Int
    private var misses = 0
    private(set) var seen = false

    init(grace: Int) { self.grace = grace }

    mutating func keep(mirroring: Bool) -> Bool {
        if mirroring {
            seen = true
            return true
        }
        if seen { return false }
        misses += 1
        return misses < grace
    }
}

extension AppDelegate {
    static func trayNow(_ f: TrayFacts) -> TrayNow {
        TrayNow(showing: f.mirroring || f.tvShowing || f.systemMirroring, receiving: f.receiving, busy: f.starting,
                attention: f.pairingPrompt || f.allowPrompt || f.screenQuestion || f.failed || f.needsScreenRecording,
                paused: f.paused)
    }

    /// Whether the row shows now, and is paused: a start still connecting does not show yet.
    static func rowShows(_ f: RowFacts) -> (showing: Bool, paused: Bool) {
        let over = ["ended", "stopped", "error", "idle"]
        let media = f.media && f.mediaState.map { !over.contains($0) } == true
        let showing = (f.mirror && !f.mirrorStarting) || f.luchShowing || media || (f.tvMirror && f.tvMirrorStarted)
            || (f.systemMirror && f.systemMirrorSeen)
        let paused = showing && (f.luchState == "paused" || (f.media && f.mediaState == "paused"))
        return (showing, paused)
    }

    /// Paused when every row that shows is paused, none when nothing shows.
    /// `othersShowing`: something shows that has no pause (a TV mirror, a group, macOS's mirror, a show to a TV no
    /// longer listed).
    static func allPaused(_ rows: [(showing: Bool, paused: Bool)], othersShowing: Bool = false) -> Bool {
        let shown = rows.filter(\.showing)
        return !othersShowing && !shown.isEmpty && shown.allSatisfy(\.paused)
    }

    /// This Mac's own mirror shows on a receiver the list no longer has (no row stands for it).
    static func unlistedMirror(engine: Bool, starting: Bool, row: String?, listed: [String]) -> Bool {
        guard engine, !starting, let row else { return false }
        return !listed.contains(row)
    }

    func rowFacts(_ id: String) -> RowFacts {
        let luch = caster.existing(id)
        return RowFacts(mirror: currentReceiverID == id && engine != nil, mirrorStarting: start.starting,
                        luchShowing: luch?.showing != nil, luchState: luch?.state?.state,
                        media: caster.tvs.session(id) != nil,
                        mediaState: caster.lastState(id)?.state["state"] as? String,
                        tvMirror: tvMirroring.row == id, tvMirrorStarted: tvMirroring.session != nil,
                        systemMirror: systemMirrorRow == id, systemMirrorSeen: systemWatch.seen)
    }

    func trayFacts() -> TrayFacts {
        let rows = receivers.map { Self.rowShows(rowFacts($0.id)) }
        let systemShows = systemMirrorRow != nil && systemWatch.seen
        let group = together.currentGroup() != nil
        // Shown things no row of the list stands for, or that have no pause.
        let others = tvMirroring.session != nil || group || systemShows
            || (caster.showing && !rows.contains { $0.showing })
            || Self.unlistedMirror(engine: engine != nil, starting: start.starting, row: currentReceiverID,
                                   listed: receivers.map(\.id))
        return TrayFacts(
            mirroring: engine != nil && !start.starting,
            tvShowing: caster.showing || tvMirroring.session != nil || group || rows.contains { $0.showing },
            systemMirroring: systemShows,
            receiving: MainActor.assumeIsolated { receiving.sender != nil },
            starting: start.starting || systemMirrorAsking || (systemMirrorRow != nil && !systemWatch.seen)
                || (tvMirroring.row != nil && tvMirroring.session == nil),
            paused: Self.allPaused(rows, othersShowing: others),
            pairingPrompt: pairPrompt.waiting,
            allowPrompt: start.allowPrompt,
            screenQuestion: !screenQuestions.isEmpty,
            failed: startFailed,
            needsScreenRecording: needsScreenRecording)
    }

    /// The menu-bar mark for what is going on: Luch's way mark at rest, with a sign in its corner while it shows,
    /// receives, starts, waits for the person or is paused. On the main thread.
    func updateTrayIcon() {
        guard Thread.isMainThread, let button = statusItem?.button else { return }
        let look = Icons.tray(Self.trayNow(trayFacts()))
        guard look != trayLook else { return }
        trayLook = look
        MainActor.assumeIsolated {
            button.image = Ways.image(look.icon, size: 18)
            button.image?.accessibilityDescription = look == .idle ? "Luch" : "Luch: " + look.rawValue
        }
    }
}

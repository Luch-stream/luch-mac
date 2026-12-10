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
    /// macOS's own AirPlay mirror goes to this row.
    var systemMirror = false
}

/// The start of this Mac's own mirror: busy while it connects, Allow pressed on the TV. Owned by the engine starting;
/// an older engine that ends meanwhile (a switch) leaves them as they are.
struct StartFlags: Equatable {
    private(set) var starting = false
    private(set) var allowPrompt = false
    private var owner: ObjectIdentifier?

    /// A switch: the old session goes first, the new one is not made yet.
    mutating func switching() {
        starting = true
        allowPrompt = false
        owner = nil
    }

    mutating func began(_ engine: ObjectIdentifier) {
        starting = true
        allowPrompt = false
        owner = engine
    }

    mutating func allow(_ engine: ObjectIdentifier) {
        if owner == engine { allowPrompt = true }
    }

    /// Shown, failed or ended: only the owner's.
    mutating func started(_ engine: ObjectIdentifier) {
        if owner == engine { clear() }
    }

    mutating func stopped(_ engine: ObjectIdentifier) {
        if owner == engine { clear() }
    }

    /// A Stop, or a start that never made its engine.
    mutating func clear() {
        starting = false
        allowPrompt = false
        owner = nil
    }
}

/// macOS's own AirPlay mirror, looked at every few seconds: it may take a few looks to begin; once seen, the first
/// look without it is its end.
struct SystemMirrorWatch: Sendable {
    let grace: Int
    private var misses = 0
    private var seen = false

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
            || f.systemMirror
        let paused = showing && (f.luchState == "paused" || (f.media && f.mediaState == "paused"))
        return (showing, paused)
    }

    /// Paused when every row that shows is paused, none when nothing shows.
    static func allPaused(_ rows: [(showing: Bool, paused: Bool)]) -> Bool {
        let shown = rows.filter(\.showing)
        return !shown.isEmpty && shown.allSatisfy(\.paused)
    }

    func rowFacts(_ id: String) -> RowFacts {
        let luch = caster.existing(id)
        return RowFacts(mirror: currentReceiverID == id && engine != nil, mirrorStarting: start.starting,
                        luchShowing: luch?.showing != nil, luchState: luch?.state?.state,
                        media: caster.tvs.session(id) != nil,
                        mediaState: caster.lastState(id)?.state["state"] as? String,
                        tvMirror: tvMirroring.row == id, tvMirrorStarted: tvMirroring.session != nil,
                        systemMirror: systemMirrorRow == id)
    }

    func trayFacts() -> TrayFacts {
        let rows = receivers.map { Self.rowShows(rowFacts($0.id)) }
        return TrayFacts(
            mirroring: engine != nil && !start.starting,
            tvShowing: caster.showing || tvMirroring.session != nil || together.currentGroup() != nil
                || rows.contains { $0.showing },
            systemMirroring: systemMirrorRow != nil,
            receiving: MainActor.assumeIsolated { receiving.sender != nil },
            starting: start.starting || systemMirrorAsking || (tvMirroring.row != nil && tvMirroring.session == nil),
            paused: Self.allPaused(rows),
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

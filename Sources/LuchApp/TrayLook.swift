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
        let paused = showing && (f.luchState == "paused" || (f.media && f.mediaState == "paused"))
        return (showing, paused)
    }

    func rowFacts(_ id: String) -> RowFacts {
        let luch = caster.existing(id)
        return RowFacts(mirror: currentReceiverID == id && engine != nil, mirrorStarting: mirrorStarting,
                        luchShowing: luch?.showing != nil, luchState: luch?.state?.state,
                        media: caster.tvs.session(id) != nil,
                        mediaState: caster.lastState(id)?.state["state"] as? String,
                        tvMirror: tvMirroring.row == id, tvMirrorStarted: tvMirroring.session != nil)
    }

    func trayFacts() -> TrayFacts {
        let rows = receivers.map { Self.rowShows(rowFacts($0.id)) }
        return TrayFacts(
            mirroring: engine != nil && !mirrorStarting,
            tvShowing: caster.showing || tvMirroring.session != nil || together.currentGroup() != nil
                || rows.contains { $0.showing },
            systemMirroring: systemMirrorRow != nil,
            receiving: MainActor.assumeIsolated { receiving.sender != nil },
            starting: mirrorStarting || systemMirrorAsking || (tvMirroring.row != nil && tvMirroring.session == nil),
            paused: rows.contains { $0.paused },
            pairingPrompt: pairPrompt.waiting,
            allowPrompt: allowPrompt,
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
        button.image = Ways.image(look.icon, size: 18)
        button.image?.accessibilityDescription = look == .idle ? "Luch" : "Luch: " + look.rawValue
    }
}

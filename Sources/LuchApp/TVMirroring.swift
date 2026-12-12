// This screen on a TV without Luch, from the menu and from luchctl: the way is luchd's mirroring order (Luch, Cast
// Streaming, Miracast over MS-MICE, AirPlay) or the one picked under "Other ways…". Cast, Miracast and AirPlay get the
// Mac's own capture and encoders through a MirrorLink (TVMirror); an AirPlay TV that needs FairPlay, or one the person
// sends there, is handed to the system's own mirroring (SystemAirPlay.swift). While it starts, the menu says each step
// (and asks for an AirPlay code or password); while it runs, the TV's numbers; when the TV ends it, why.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import CoreGraphics
import LuchCast
import LuchEngine
import LuchNet
import LuchProto
import LuchTV
import LuchWays
import SystemConfiguration

/// The TV mirroring session, if any: where it goes and how it is doing. `@unchecked Sendable` as AppDelegate is: its
/// state is touched on the main thread only, the start's background work comes back there before touching it.
final class TVMirroring: @unchecked Sendable {
    private(set) var session: TVMirror?
    /// The row being shown on (or being started), and the way.
    private(set) var row: String?
    private(set) var kind: TVKind?
    private(set) var name = ""
    /// The TV's numbers, one line, for the menu.
    private(set) var line = ""
    private var timer: Timer?
    weak var lineItem: NSMenuItem?
    /// A start in flight is told it was superseded by bumping this.
    private var generation = 0
    /// The file server a speaker fetches this Mac's sound from (LiveSound).
    var files: (() throws -> FileServer)?
    /// Told when a row starts and stops playing this Mac's sound (its own volume is set then: TVs.playsSound).
    var soundRow: ((String, Bool) -> Void)?
    private(set) var soundOnly = false
    /// A speaker being told to play (LiveSoundLink.play in flight): Stop stops it too, so it does not start after.
    private let inFlight = InFlight()

    final class InFlight: @unchecked Sendable {
        private let lock = NSLock()
        private var link: LiveSoundLink?
        /// Stops so far: a start that sees more than when it began was stopped.
        private var stops = 0

        var count: Int { lock.withLock { stops } }

        /// Notes `l` as being told to play; false when a stop came since `since`.
        func begin(_ l: LiveSoundLink, since: Int) -> Bool {
            lock.withLock {
                guard stops == since else { return false }
                link = l
                return true
            }
        }

        /// `l`'s play is over: forgotten, unless another start's link took its place since.
        func end(_ l: LiveSoundLink) {
            lock.withLock { if link === l { link = nil } }
        }

        /// A stop: the link in flight, if any, to be stopped.
        func stop() -> LiveSoundLink? {
            lock.withLock {
                stops += 1
                defer { link = nil }
                return link
            }
        }
    }

    var active: Bool { row != nil }

    /// The playout delay a Cast session starts at, from Settings (Cast Streaming's `targetDelay`).
    static var castDelayMs: Int {
        get { (UserDefaults.standard.object(forKey: "castDelayMs") as? NSNumber)?.intValue ?? CastMirror.defaultDelayMs }
        set { UserDefaults.standard.set(newValue, forKey: "castDelayMs") }
    }

    static let castDelayChoices = [30, 60, 100, 200, 400]

    /// AirPlay mirroring in HEVC when the TV takes it (Settings); H.264 otherwise, which every AirPlay TV decodes.
    static var airPlayHEVC: Bool {
        get { UserDefaults.standard.bool(forKey: "airPlayHEVC") }
        set { UserDefaults.standard.set(newValue, forKey: "airPlayHEVC") }
    }

    /// The way a show to `row` takes: the picked one if it mirrors, else the first of the mirroring order.
    static func way(_ groups: [[Entry]], row: String, picked: String?) -> Entry? {
        pickMirror(groups, id: row, forced: picked.flatMap(TVKind.init(rawValue:)))
            ?? pickMirror(groups, id: row, forced: nil)
    }

    /// One line of a session's numbers: the TV's delay, the round trip, what had to be sent again or dropped.
    static func line(_ stats: [String: Any]) -> String {
        func int(_ k: String) -> Int? { (stats[k] as? NSNumber)?.intValue }
        var parts: [String] = []
        if let d = int("delay_ms") {
            let tv = int("receiver_delay_ms").flatMap { $0 > 0 && $0 != d ? " (TV \($0) ms)" : nil } ?? ""
            parts.append("delay \(d) ms\(tv)")
        }
        if let r = (stats["rtt_ms"] as? NSNumber)?.doubleValue { parts.append(String(format: "rtt %.0f ms", r)) }
        if let n = int("retransmits"), n > 0 { parts.append("resent \(n)") }
        if let n = int("dropped"), n > 0 { parts.append("dropped \(n)") }
        if let mode = stats["mode"] as? String { parts.append(mode) }
        if let res = stats["res"] as? String, stats["way"] as? String == "airplay-mirror" { parts.append(res) }
        if let fps = (stats["fps"] as? NSNumber)?.doubleValue, fps > 0 { parts.append(String(format: "%.0f fps", fps)) }
        if let mbps = (stats["mbps"] as? NSNumber)?.doubleValue { parts.append(String(format: "%.1f Mbit/s", mbps)) }
        return parts.joined(separator: " · ")
    }

    /// Starts showing this screen on `device` (Cast or Miracast) for row `row`. `step` and `done` are called on the
    /// main thread: each step's words, then the line for the menu or the failure.
    func start(row: String, device: Device, display: CGDirectDisplayID?, soundOnly: Bool, senderID: String,
               step: @escaping @Sendable (String) -> Void, done: @escaping @Sendable (Result<String, Error>) -> Void,
               ended: @escaping @Sendable (String) -> Void) {
        stop()
        generation += 1
        let mine = generation
        self.row = row
        self.soundOnly = soundOnly
        let stopsAtStart = inFlight.count
        if soundOnly { soundRow?(row, true) }
        kind = device.kind
        name = device.name
        line = ""
        let audio = soundOnly || Preferences.shared.audio
        // A Chromecast fills its screen with the picture it gets: a 16:9 one with bars keeps the whole screen.
        let want = TVMirror.want(display: display ?? CGMainDisplayID(), audio: audio, soundOnly: soundOnly,
                                 wide: device.kind == .cast)
        let delay = CastMirror.startDelay(preferred: Self.castDelayMs)
        let say = { (s: MirrorStep) in DispatchQueue.main.async { step(s.say(device.name)) } }
        DispatchQueue.global(qos: .userInitiated).async { [weak self, inFlight] in
            do {
                let link: MirrorLink
                // A speaker that only fetches: this Mac's sound as a live stream (LiveSound).
                let live = { () throws -> MirrorLink in
                    say(.connecting)
                    guard let files = self?.files else { throw TVError("no file server") }
                    guard let me = localAddress(for: device.address) else {
                        throw TVError("no way to \(device.address) from here")
                    }
                    let host = SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "Mac"
                    return try LiveSoundLink(device, server: try files(), me: me, title: "\(host) (Luch)")
                }
                switch device.control {
                case .cast where device.castGroup:
                    link = try live()
                case .cast where soundOnly && !device.screen && LiveSound.fellBack(device.id):
                    link = try live()
                case .cast where soundOnly && !device.screen:
                    // A speaker: Cast Streaming's audio app first (300 ms); one without it fetches the stream (and
                    // does so from then on).
                    do {
                        link = try CastMirror.start(device, want: want, delayMs: delay, step: say)
                    } catch where LiveSound.castStreamingMissing(error) {
                        log("tv: \(device.name) has no Cast Streaming sound (\(error.localizedDescription)): live stream")
                        LiveSound.noteFellBack(device.id)
                        link = try live()
                    }
                case .cast:
                    link = try CastMirror.start(device, want: want, delayMs: delay, step: say)
                case .dlna where soundOnly:
                    link = try live()
                case .mice:
                    // The TV is invited, then connects back for RTSP and asks once to allow this Mac.
                    say(.connecting)
                    // A TV set to ask for a PIN shows it once invited the secure way: the person types it here.
                    link = try MiracastLink.open(device, want: want,
                                                 sourceName: SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "Mac",
                                                 askPIN: { name in
                                                     DispatchQueue.main.async { step("Type the PIN \(name) shows") }
                                                     return DispatchQueue.main.sync { MicePIN.ask(name) }
                                                 })
                case .airplay(let info):
                    link = try Self.airPlay(device, info: info, want: want, soundOnly: soundOnly, senderID: senderID,
                                            step: step, say: say)
                default:
                    throw TVError("\(device.name) is not reached that way from this Mac")
                }
                let mirror = TVMirror(link: link)
                mirror.onStopped = { why in
                    DispatchQueue.main.async {
                        guard let self, self.generation == mine else { return }
                        self.finish()
                        ended(why)
                    }
                }
                try runBlocking { try await mirror.start(display: soundOnly ? nil : display) }
                // The speaker is told to play once the sound runs (a Chromecast answers the LOAD once it has some).
                if let l = link as? LiveSoundLink {
                    let going = inFlight.begin(l, since: stopsAtStart)
                    defer { inFlight.end(l) }
                    do {
                        if !going { l.stop() }
                        try l.play()
                    } catch {
                        try? runBlocking { await mirror.stop() }
                        throw error
                    }
                }
                DispatchQueue.main.async {
                    guard let self, self.generation == mine else {
                        Task { await mirror.stop() }
                        return
                    }
                    self.session = mirror
                    self.watch()
                    let what = soundOnly ? "Playing sound on \(device.name)"
                        : "Mirroring to \(device.name) · \(mirror.codecLabel)"
                    let way = device.kind == .airplay ? "Luch (AirPlay)" : Ways.name(Way(rawValue: device.kind.way) ?? .cast)
                    done(.success("\(what) · \(way)"))
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self, self.generation == mine else { return }
                    self.finish()
                    done(.failure(error))
                }
            }
        }
    }

    /// Luch's own AirPlay sender: the link (asking for a code or password on the main thread when the TV wants one),
    /// then the screen, or the sound alone.
    static func airPlay(_ device: Device, info: AirPlayInfo, want: MirrorWant, soundOnly: Bool, senderID: String,
                        step: @escaping @Sendable (String) -> Void,
                        say: @escaping (MirrorStep) -> Void) throws -> MirrorLink {
        say(.pairing)
        let ourName = SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "Mac"
        let target = AirPlayTarget(device, info: info, senderID: senderID, ourName: ourName)
        let link = try airPlayLink(target, id: device.id, pairings: AirPlayPairings()) { password in
            DispatchQueue.main.async {
                step(password ? "Type the AirPlay password of \(device.name)" : "Type the code \(device.name) shows")
            }
            return DispatchQueue.main.sync {
                AirPlayCode.ask(device.name, password: password, hint: AirPlayCodes.hint(info), id: device.id,
                                waits: password ? nil : { AirPlayGate.shared.codeWaits(device.id) },
                                waitLeft: password ? nil : { AirPlayGate.shared.waitLeft(device.id) })
            }
        }
        if soundOnly { return try AirPlaySpeaker.start(link) }
        let hevc = airPlayHEVC && want.codecs.contains(MirrorCodec.hevc)
        let options = AirPlayMirror.Options(hevc: hevc, size: (want.width, want.height), audio: want.audio,
                                            fps: want.fps).withEnvironment()
        return try AirPlayMirror.start(link, options: options, step: say)
    }

    /// The numbers once a second, into the menu's line.
    private func watch() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, let s = self.session else { return }
            self.line = Self.line(s.link.stats())
            self.lineItem?.title = self.line
        }
    }

    /// Plays from the next frame on `ms` after capture, on a Cast TV mirrored to now.
    func setDelay(_ ms: Int) {
        (session?.link as? CastMirror)?.setDelay(ms)
    }

    /// Ends it from this side (the TV goes back to what it showed).
    func stop() {
        guard active else { return }
        // A speaker still being told to play: stopped now, play() sees it and stops the speaker again.
        if let l = inFlight.stop() {
            DispatchQueue.global(qos: .userInitiated).async { l.stop() }
        }
        generation += 1
        let s = session
        finish()
        if let s { DispatchQueue.global(qos: .userInitiated).async { try? runBlocking { await s.stop() } } }
    }

    private func finish() {
        if soundOnly, let row { soundRow?(row, false) }
        soundOnly = false
        timer?.invalidate()
        timer = nil
        session = nil
        row = nil
        kind = nil
        line = ""
    }
}

extension AppDelegate {
    /// The way `r`'s screen goes when it is not Luch's own, or nil (a Luch receiver, a browser, a TV that cannot).
    func tvMirrorWay(_ r: Receiver) -> Entry? {
        guard r.service != "web" else { return nil }
        let groups = caster.tvs.groups(luch: Caster.entries(receivers))
        guard let e = TVMirroring.way(groups, row: r.id, picked: WayPicks.shared[r.id]), e.kind != .luch else { return nil }
        return e
    }

    /// The way this Mac's sound alone goes to `r` when nothing there mirrors: a HomePod or AirPlay 2 speaker, a Cast
    /// speaker or speaker group, a DLNA renderer (pickSound); nil when none.
    func tvSpeakerWay(_ r: Receiver) -> Entry? {
        guard r.service != "web" else { return nil }
        return pickSound(caster.tvs.groups(luch: Caster.entries(receivers)), id: r.id)
    }

    /// What the receivers list says of a speaker, as luchd's Devices: `screen` false, `sound_ms` (how late its sound
    /// is), `group` for a Cast speaker group.
    func speakerFields(_ r: Receiver) -> [String: Any] {
        let groups = caster.tvs.groups(luch: Caster.entries(receivers))
        guard let g = groups.first(where: { $0.contains { $0.id == r.id } }) else { return [:] }
        var out: [String: Any] = [:]
        if g.allSatisfy({ !$0.screen }) { out["screen"] = false }
        if let ms = pickSound(groups, id: r.id)?.soundMs { out["sound_ms"] = ms }
        if g.contains(where: \.castGroup) { out["group"] = true }
        return out
    }

    /// What an AirPlay way's device announced, or nil for any other way.
    func airPlayInfo(_ way: Entry) -> AirPlayInfo? {
        guard way.kind == .airplay, case .airplay(let info)? = caster.tvs.device(way.id)?.control else { return nil }
        return info
    }

    /// Shows this screen (or plays this Mac's sound) on `r` the way `way` goes.
    /// `system`: an AirPlay TV mirrored by macOS's own AirPlay (always for one that needs FairPlay).
    func startTVMirror(_ r: Receiver, way: Entry, soundOnly: Bool = false, system: Bool = false) {
        startFailed = false
        guard let device = caster.tvs.device(way.id) else {
            startFailed = true
            state = "\(r.name) went away"
            rebuildMenu()
            return mirrorWaiters.result(row: r.id, "it went away")
        }
        if case .airplay(let info) = device.control, !soundOnly, system || !info.mirrors {
            stopMirror()
            state = "Asking macOS to mirror to \(device.name)…"
            systemMirrorAsking = true
            rebuildMenu()
            SystemAirPlay.mirror(deviceID: info.deviceID, name: device.name) { [weak self] words in
                self?.mirrorWaiters.result(row: r.id, words)
                self?.systemMirrorAsking = false
                // macOS mirrors now (until it is stopped in Control Center: watchSystemMirror), or it said why not.
                if words == nil { self?.watchSystemMirror(row: r.id) } else { self?.startFailed = true }
                self?.state = words ?? "macOS mirrors to \(device.name) (AirPlay): stop it in Control Center"
                self?.rebuildMenu()
            }
            return
        }
        guard soundOnly || screenRecordingAllowed(for: r) else { return mirrorWaiters.result(row: r.id, state) }
        stopMirror()
        DispatchQueue.global(qos: .userInitiated).async { [together] in together.stop() }
        state = MirrorStep.launching.say(device.name)
        rebuildMenu()
        tvMirroring.start(row: r.id, device: device, display: soundOnly ? nil : displayID(for: r), soundOnly: soundOnly,
                          senderID: senderIdentity().id,
                          step: { [weak self] words in
                              self?.state = words
                              self?.rebuildMenu()
                          },
                          done: { [weak self] result in
                              switch result {
                              case .success(let line):
                                  self?.mirrorWaiters.result(row: r.id, nil)
                                  self?.state = line
                                  self?.noteScreenRecording(nil)
                              case .failure(let e):
                                  let airPlay = r.id.hasPrefix("airplay:")
                                  self?.mirrorWaiters.result(row: r.id, Plain.problem(e.localizedDescription, airPlay: airPlay)
                                                             ?? e.localizedDescription)
                                  ShownFailure.report("tv-mirror", "start failed: \(e.localizedDescription)")
                                  self?.startFailed = true
                                  self?.state = "\(r.name): \(Plain.problem(e.localizedDescription, airPlay: airPlay) ?? e.localizedDescription)"
                                  self?.noteScreenRecording(e.localizedDescription)
                              }
                              self?.rebuildMenu()
                          },
                          ended: { [weak self] why in
                              ShownFailure.stopped("tv-mirror", why)
                              self?.state = Self.tvEnded(why, name: r.name)
                              self?.noteScreenRecording(why)
                              self?.rebuildMenu()
                          })
    }

    /// macOS's own AirPlay mirror to `row`: busy until macOS is seen mirroring, then showing while it does, looked
    /// at every few seconds (it says nothing when it is stopped in Control Center). One watch: a new ask, a Stop or
    /// another show ends the one before.
    func watchSystemMirror(row: String) {
        systemWatchGeneration += 1
        let generation = systemWatchGeneration
        // macOS may take a few seconds to begin: four looks (12 s) before it counts as never started.
        systemWatch = SystemMirrorWatch(grace: 4)
        systemMirrorRow = row
        rebuildMenu()
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] timer in
            guard let self, self.systemWatchGeneration == generation, self.systemMirrorRow == row else {
                return timer.invalidate()
            }
            let seen = self.systemWatch.seen
            if !self.systemWatch.keep(mirroring: SystemAirPlay.mirroring()) {
                timer.invalidate()
                self.systemMirrorRow = nil
                self.rebuildMenu()
            } else if self.systemWatch.seen != seen {
                self.rebuildMenu()  // busy becomes showing
            }
        }
    }

    /// Why a TV's show ended, in words.
    static func tvEnded(_ why: String, name: String) -> String {
        switch why {
        case "receiver": return "Stopped on \(name)"
        case "replaced": return "\(name) shows something else now"
        case "gone": return "\(name) went away"
        case _ where why.hasPrefix("capture: "): return "\(name): " + (Plain.stopped(why) ?? why)
        default: return "\(name): \(why)"
        }
    }

    /// While a TV without Luch is shown on: its numbers and the way to stop it, at the top of the menu.
    func addTVMirrorStatus(to menu: NSMenu) {
        guard tvMirroring.session != nil else { return }
        if !tvMirroring.line.isEmpty {
            let item = NSMenuItem.label(tvMirroring.line)
            tvMirroring.lineItem = item
            menu.addItem(item)
        }
        menu.addItem(.run("Stop Mirroring", symbol: "stop.circle") { [weak self] in self?.stopMirror() })
    }

    /// The top of a TV's menu: show this screen there the way it goes, or why it cannot.
    func tvMirrorItems(_ r: Receiver) -> [NSMenuItem] {
        if tvMirrorWay(r) == nil, let speaker = tvSpeakerWay(r) {
            if tvMirroring.row == r.id {
                return [.run("Stop Playing Sound", symbol: "stop.circle") { [weak self] in self?.stopMirror() }]
            }
            let airPlay = speaker.kind == .airplay
            let item = NSMenuItem.run(airPlay ? "Sound Only (as a Speaker)" : soundWords(speaker), symbol: "hifispeaker") {
                [weak self] in self?.startTVMirror(r, way: speaker, soundOnly: true)
            }
            item.toolTip = airPlay ? "This Mac's sound on \(r.name), over Luch's own AirPlay"
                : "This Mac's sound on \(r.name) over \(Ways.name(Way(rawValue: speaker.kind.way) ?? .cast)): "
                + "fine for music, too late for a video watched here"
            return [item]
        }
        guard let way = tvMirrorWay(r) else {
            let item = NSMenuItem.run("Mirror Screen", enabled: false, symbol: "rectangle.on.rectangle") {}
            let kind = TVKind.of(r.id)
            item.toolTip = Way(rawValue: kind.way).flatMap { Ways.greyed("mirror", way: $0) }
            return [item]
        }
        if tvMirroring.row == r.id {
            return [.run("Stop Mirroring", symbol: "stop.circle") { [weak self] in self?.stopMirror() }]
        }
        let wayName = Ways.name(Way(rawValue: way.kind.way) ?? .cast)
        var items: [NSMenuItem] = []
        switch way.kind {
        case .airplay:
            let info = airPlayInfo(way)
            if info?.mirrors == true {
                let item = NSMenuItem.run("Mirror with Luch (AirPlay)", symbol: "rectangle.on.rectangle") { [weak self] in
                    self?.startTVMirror(r, way: way)
                }
                item.toolTip = "Luch's own AirPlay sender: this screen and its sound, the numbers in this menu"
                items.append(item)
            }
            let system = NSMenuItem.run("Mirror with macOS…", symbol: "airplayvideo") { [weak self] in
                self?.startTVMirror(r, way: way, system: true)
            }
            system.toolTip = info?.mirrors == true
                ? "macOS mirrors this screen itself, as Control Center's Screen Mirroring does"
                : "Only macOS can mirror here: \(AirPlayDNS.fairPlayWords)"
            items.append(system)
            if info?.sound == true {
                items.append(.run("Sound Only (as a Speaker)", symbol: "hifispeaker") { [weak self] in
                    self?.startTVMirror(r, way: way, soundOnly: true)
                })
            }
        default:
            let item = NSMenuItem.run("Mirror Screen", symbol: "rectangle.on.rectangle") { [weak self] in
                self?.startTVMirror(r, way: way)
            }
            item.toolTip = "Over \(wayName)"
            items.append(item)
            if way.kind.can.contains("audio") {
                items.append(.run("Sound Only (as a Speaker)", symbol: "hifispeaker") { [weak self] in
                    self?.startTVMirror(r, way: way, soundOnly: true)
                })
            }
        }
        return items
    }

    /// Settings ▸ AirPlay Mirroring in HEVC: off by default, as some AirPlay TVs say they take HEVC and show it badly.
    func airPlayHEVCItem() -> NSMenuItem {
        let item = NSMenuItem.run("AirPlay Mirroring in HEVC") { [weak self] in
            TVMirroring.airPlayHEVC.toggle()
            self?.rebuildMenu()
        }
        item.state = TVMirroring.airPlayHEVC ? .on : .off
        item.toolTip = "HEVC to an AirPlay TV that takes it (less data, more decoding); H.264 otherwise"
        return item
    }

    /// Settings ▸ Cast Mirroring Delay: how long after capture a Chromecast plays a frame. Lower is less latency;
    /// below what the TV keeps up with it stutters. Applies to a running session from its next frame.
    func castDelayItem() -> NSMenuItem {
        let parent = NSMenuItem(title: "Cast Mirroring Delay", action: nil, keyEquivalent: "")
        let m = NSMenu()
        let now = TVMirroring.castDelayMs
        for ms in TVMirroring.castDelayChoices {
            let title = ms == CastMirror.defaultDelayMs ? "\(ms) ms (default)" : "\(ms) ms"
            let item = NSMenuItem.run(title) { [weak self] in
                TVMirroring.castDelayMs = ms
                self?.tvMirroring.setDelay(ms)
                self?.rebuildMenu()
            }
            if ms == now { item.state = .on }
            m.addItem(item)
        }
        parent.submenu = m
        parent.toolTip = "How long after capture a Chromecast shows a picture (Cast Streaming's target delay)"
        return parent
    }
}

/// The window for the PIN a Miracast TV shows when it is set to ask for one (MS-MICE's secure way): 8 digits, spaces
/// and dashes allowed. It stays until they are right or the person cancels.
enum MicePIN {
    /// What the window says under its title, before anything was typed and after a wrong-looking PIN.
    static func words(_ name: String, typed: String?) -> String {
        typed == nil ? "Type the \(Mice.pinDigits)-digit PIN \(name) shows."
            : "The PIN is \(Mice.pinDigits) digits, as \(name) shows it."
    }

    /// Asks on the main thread, as a modal window; the PIN's digits, or nil when cancelled.
    static func ask(_ name: String) -> String? {
        let alert = NSAlert()
        alert.messageText = "Pair with \(name)"
        alert.informativeText = words(name, typed: nil)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 30))
        field.placeholderString = "1234 5678"
        field.font = .monospacedDigitSystemFont(ofSize: 20, weight: .regular)
        field.alignment = .center
        alert.accessoryView = field
        alert.addButton(withTitle: "Pair")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        while alert.runModal() == .alertFirstButtonReturn {
            if let pin = Mice.cleanPin(field.stringValue) { return pin }
            alert.informativeText = words(name, typed: field.stringValue)
        }
        return nil
    }
}

/// What the code window says above its countdown (the timer changes it too).
private final class Said: @unchecked Sendable {
    var text: String
    /// A code was typed while the TV still refused tries: the window says so, with the wait as it is now.
    var early = false
    init(_ text: String) { self.text = text }
}

/// The window for the code an AirPlay TV shows or its AirPlay password. The code is as long as the TV makes it (4 to 8
/// digits: AirPlayCodes), its likely length (an Apple TV's or an LG's 4) only a hint; it goes on Pair or Return only,
/// never by itself at some length (a TV locks out after wrong tries). The pairing made with it is kept, so it is asked
/// once per TV.
enum AirPlayCode {
    static func words(_ name: String, password: Bool) -> String {
        password ? "\(name) asks for its AirPlay password (set in its AirPlay settings)."
            : "Type the code on the TV: \(name) shows it now. Luch remembers this pairing."
    }

    /// The window's words while the TV refuses tries (HomeKit's backoff): its code is checked after the wait.
    static func countdown(_ secs: Double) -> String {
        "The TV takes the code in \(max(1, Int(secs.rounded(.up)))) s."
    }

    /// The field's hint: "4 digits" where the TV is known to show 4, else "Code from the TV".
    static func placeholder(hint: Int?) -> String {
        hint.map { "\($0) digits" } ?? "Code from the TV"
    }

    /// The code windows open now, by TV id: brought forward when a show is asked for again while its code waits.
    @MainActor private static var open: [String: NSWindow] = [:]

    /// Brings the window of TV `id`'s code forward (any thread): the same code is asked for, no new try.
    static func front(_ id: String) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let w = open[id] else { return }
                NSApp.activate(ignoringOtherApps: true)
                w.makeKeyAndOrderFront(nil)
            }
        }
    }

    /// Asks on the main thread, as a modal window; the code's digits or the password as typed, or nil when cancelled.
    /// `waits`: whether the TV's code still waits (3 min, until the TV takes it away): the window closes once it does
    /// not, and nothing typed goes. `waitLeft`: how long the TV still refuses tries (its backoff): counted down in the
    /// window, and a code typed before the last 15 s of it is refused here, the field kept open.
    static func ask(_ name: String, password: Bool, hint: Int? = nil, id: String? = nil,
                    waits: (() -> Bool)? = nil, waitLeft: (() -> Double?)? = nil) -> String? {
        let alert = NSAlert()
        alert.messageText = password ? "AirPlay password for \(name)" : "Pair with \(name)"
        let said = Said(words(name, password: password))
        let show = { [alert] in
            let w = waitLeft?() ?? 0
            // The refusal of a code typed too early, with the wait as it is now; gone once the TV takes codes.
            let text = said.early && w > 0 ? AirPlayFail.codeLater(name, w) : said.text
            alert.informativeText = text + (w > 0 ? "\n\n" + countdown(w) : "")
        }
        show()
        let field: NSTextField = password ? NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
            : NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 30))
        if !password {
            field.placeholderString = placeholder(hint: hint)
            field.font = .monospacedDigitSystemFont(ofSize: 20, weight: .regular)
            field.alignment = .center
        }
        alert.accessoryView = field
        alert.addButton(withTitle: "Pair")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        var timer: Timer?
        if let waits {
            // Only its own window: another modal above it (a second TV's code) is left alone until it is gone.
            timer = Timer(timeInterval: 0.5, repeats: true) { [window = alert.window] _ in
                if !waits(), NSApp.modalWindow === window { NSApp.abortModal() }
                show()
            }
            RunLoop.main.add(timer!, forMode: .modalPanel)
        }
        if let id, !password { MainActor.assumeIsolated { open[id] = alert.window } }
        defer {
            timer?.invalidate()
            if let id, !password { MainActor.assumeIsolated { open[id] = nil } }
        }
        while alert.runModal() == .alertFirstButtonReturn {
            if let waits, !waits() { return nil }
            if password {
                let typed = field.stringValue.trimmingCharacters(in: .whitespaces)
                if !typed.isEmpty { return typed }
            } else if let code = AirPlayCodes.clean(field.stringValue) {
                // Typed while the TV still refuses tries longer than Luch waits for it: kept here, nothing sent.
                guard let w = waitLeft?(), w > AirPlayPendingCode.finishWaits else { return code }
                said.early = true
                show()
            } else {
                // Too short, too long or not digits: asked again, the TV's code still waiting.
                said.early = false
                said.text = words(name, password: false) + " The code is its digits alone."
                show()
            }
        }
        return nil
    }
}

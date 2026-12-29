// Menu bar UI for Luch on macOS: receiver list, mirror/stop, live latency, quality and login item.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import CoreGraphics
import LuchCast
import LuchEngine
import ScreenCaptureKit
import LuchLocal
import LuchMedia
import LuchNet
import LuchProto
import LuchReceiveUI
import LuchTV
import LuchWays
import LuchWeb
import ServiceManagement
import SystemConfiguration
import UniformTypeIdentifiers

/// `@unchecked Sendable`: the only stored property is `UserDefaults`, documented thread-safe.
final class Preferences: @unchecked Sendable {
    static let shared = Preferences()
    private let defaults: UserDefaults
    /// The sound frame sizes the menu offers, ms, and the one used until another is chosen.
    static let audioFrameMsChoices = [5, 10, 20]
    static let defaultAudioFrameMs = 20

    /// `defaults` is a parameter for tests, which keep to a suite of their own; the app uses `.standard`.
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// How a receiver gets this Mac's screen; as it is until chosen.
    func screenMode(for id: String) -> ScreenMode {
        (defaults.string(forKey: "screen." + id)).flatMap(ScreenMode.init(rawValue:)) ?? .asIs
    }

    func setScreenMode(_ m: ScreenMode, for id: String) {
        defaults.set(m.rawValue, forKey: "screen." + id)
    }

    var bitrate: Int {
        get { (defaults.object(forKey: "bitrate") as? NSNumber)?.intValue ?? Proto.videoKbps }
        set { defaults.set(newValue, forKey: "bitrate") }
    }

    /// Opus bit/s; 0 = automatic.
    var audioBitrate: Int {
        get { (defaults.object(forKey: "audioBitrate") as? NSNumber)?.intValue ?? Proto.audioBps }
        set { defaults.set(newValue, forKey: "audioBitrate") }
    }

    /// The Opus frame the sender asks for, ms. 20 measured best on a real Android receiver: 5 and 10 ms
    /// crackled because its AudioTrack buffer (~4 frames) underruns on Wi-Fi jitter. Anything else stored is 20.
    var audioFrameMs: Int {
        get {
            let stored = defaults.integer(forKey: "audioFrameMs")
            return Self.audioFrameMsChoices.contains(stored) ? stored : Self.defaultAudioFrameMs
        }
        set { defaults.set(newValue, forKey: "audioFrameMs") }
    }

    var audio: Bool {
        get { (defaults.object(forKey: "audio") as? NSNumber)?.boolValue ?? true }
        set { defaults.set(newValue, forKey: "audio") }
    }

    var display: Int? {
        get { (defaults.object(forKey: "display") as? NSNumber)?.intValue }
        set {
            if let newValue { defaults.set(newValue, forKey: "display") }
            else { defaults.removeObject(forKey: "display") }
        }
    }

    var codec: String {
        get { defaults.string(forKey: "codec") ?? CodecChoice.auto.rawValue }
        set { defaults.set(newValue, forKey: "codec") }
    }

    /// Continuous 0...1; the old off/soft/strong strings are migrated on read.
    var warmth: Double {
        get {
            if defaults.object(forKey: "warmthLevel") != nil { return defaults.double(forKey: "warmthLevel") }
            switch defaults.string(forKey: "warmth") ?? "off" {
            case "soft": return 0.35
            case "strong": return 0.7
            default: return 0
            }
        }
        set { defaults.set(min(1, max(0, newValue)), forKey: "warmthLevel") }
    }

    var preset: String {
        get { defaults.string(forKey: "quality") ?? QualityPreset.auto.rawValue }
        set { defaults.set(newValue, forKey: "quality") }
    }

    var sizeMode: String {
        get { defaults.string(forKey: "sizeMode") ?? SizeMode.fit.rawValue }
        set { defaults.set(newValue, forKey: "sizeMode") }
    }

    var mirrorOnLaunch: Bool {
        get { (defaults.object(forKey: "mirrorOnLaunch") as? NSNumber)?.boolValue ?? false }
        set { defaults.set(newValue, forKey: "mirrorOnLaunch") }
    }

    /// HDR on an HDR TV when this Mac's screen shows HDR (MirrorOptions.hdr); off until checked on a real HDR TV:
    /// `defaults write dev.luch.mac hdr -bool true`, or LUCH_HDR=1.
    var hdr: Bool {
        if ProcessInfo.processInfo.environment["LUCH_HDR"] == "1" { return true }
        return (defaults.object(forKey: "hdr") as? NSNumber)?.boolValue ?? false
    }

    /// "Watch the TV's Heat" (MirrorOptions.watchDevice); off until chosen.
    var watchDevice: Bool {
        get { (defaults.object(forKey: "watchDevice") as? NSNumber)?.boolValue ?? false }
        set { defaults.set(newValue, forKey: "watchDevice") }
    }
}

/// `@unchecked Sendable`: an AppKit object whose state is touched on the main thread; the background closures it
/// starts hop back with `DispatchQueue.main.async` before touching the menu or a window.
final class AppDelegate: NSObject, NSApplicationDelegate, @unchecked Sendable {
    private(set) var statusItem: NSStatusItem!
    /// What the menu-bar mark shows now (updateTrayIcon).
    var trayLook: TrayState = .idle
    /// A mirror of this Mac's own being started (connecting, until it shows or fails); the menu-bar mark says busy.
    var start = StartFlags() { didSet { updateTrayIcon() } }
    /// Counts this Mac's mirror starts: each has its own token (StartFlags).
    private var startCount = 0
    func nextStart() -> Int {
        startCount += 1
        return startCount
    }
    /// macOS's own AirPlay mirror asked for (the row), until it says it failed or stops.
    var systemMirrorAsking = false { didSet { updateTrayIcon() } }
    var systemMirrorRow: String?
    /// macOS's mirror as watched (watchSystemMirror): one watch, a new ask or a Stop ends the one before.
    var systemWatch = SystemMirrorWatch(grace: 4)
    var systemWatchGeneration = 0
    /// The last start failed (not an ordinary stop): the mark asks for a look until the next start, a Stop or the menu.
    var startFailed = false { didSet { updateTrayIcon() } }
    let menu = NSMenu()
    let discovery = Discovery()
    /// Receivers past mDNS, the ones talked to before, waking them (Finding.swift).
    private(set) lazy var finding = Finding(discovery: discovery)
    /// Do-not-disturb follows a mirroring session (sound only does not count).
    private(set) var engine: Engine? { didSet { caster.presenter.mirroring(engine.map { !$0.options.soundOnly } ?? false) } }
    /// What is happening now, first in the menu; "Idle" shows nothing.
    var state = "Idle"
    /// Who waits for a mirror's start: a move of the mirror (one attempt on one TV).
    let mirrorWaiters = MirrorWaiters()
    private var statsLine = ""
    private var statsItem: NSMenuItem?
    /// macOS refused Screen Recording: the menu shows the way to the switch and a restart, which it needs.
    private(set) var needsScreenRecording = false
    private var timer: Timer?
    private(set) var receivers: [Receiver] = []
    /// Each TV's volume and battery next to its name (Levels.swift).
    let levels = LevelsBoard()
    private var pendingMenuRefresh = false
    private var menuOpen = false
    private var server: LocalServer?
    private(set) var currentReceiverID: String?
    private var currentReceiver: Receiver? {
        // Showing on a LAN receiver: no browse of Apple's peer-to-peer Wi-Fi meanwhile, whose channel hops would
        // stall the stream (Discovery.browsePeerToPeer); on one found there, or after, it browses again.
        didSet {
            let lan = currentReceiver.map { !isPeerToPeer($0.interfaceName) } ?? false
            if lan != (oldValue.map { !isPeerToPeer($0.interfaceName) } ?? false) { discovery.browsePeerToPeer(!lan) }
        }
    }
    private weak var warmPercent: NSTextField?
    /// Set from `luchctl mirror --frame-ms N`, for A/B testing the audio buffer without a rebuild.
    private var frameMsOverride: Int?
    private var profileOverride: VideoProfile?
    /// Codec asked for by `luchctl --codec` for this session only; the menu changes the default.
    private var codecOverride: CodecChoice?
    /// Size mode asked for by `luchctl --size-mode` for this session only.
    private var sizeModeOverride: SizeMode?
    private var presetOverride: QualityPreset?

    func applicationDidFinishLaunching(_ notification: Notification) {
        logFile = defaultLogFile()
        // Where it went before, unbounded.
        try? FileManager.default.removeItem(at: Bundle.main.bundleURL.deletingLastPathComponent()
            .appendingPathComponent("luch-app.log"))
        log("app: launched, bundle \(Bundle.main.bundleURL.lastPathComponent)")
        // From Downloads: to Applications first (the copy there starts instead).
        if FirstLaunch.offerToMove() { return }
        startAutoReports()
        startReportQueue()
        // A write to a socket the other side has closed (a receiver restarted mid-session, luchctl gone before its
        // answer) must be an error, not SIGPIPE: that ends the whole app silently, with no crash report.
        signal(SIGPIPE, SIG_IGN)
        DispatchQueue.global(qos: .utility).async { ShellSetup.run() }

        NSApp.setActivationPolicy(.accessory)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // Luch's own mark, the screen lit by its beams; a template image, so it takes the menu bar's colour.
        statusItem.button?.image = Ways.image(TrayState.idle.icon, size: 18)
        statusItem.button?.image?.accessibilityDescription = "Luch"
        statusItem.button?.toolTip = "Luch"
        statusItem.menu = menu
        menu.delegate = self
        MainActor.assumeIsolated { setUpShowFiles(statusItem.button) } // launch is on the main thread
        // Where Luch is, with the ray in the menu bar already, and before macOS asks for the local network.
        if FirstLaunch.first { FirstLaunch.welcome() }

        discovery.onUpdate = { [weak self] in
            DispatchQueue.main.async { self?.refreshReceivers() }
        }
        discovery.start()
        finding.onChange = { [weak self] in DispatchQueue.main.async { self?.refreshReceivers() } }
        finding.finder.isConnected = { [caster] id in caster.existing(id) != nil }
        finding.direct.direct.isBusy = { [weak self] id in DispatchQueue.main.sync { self?.currentReceiverID == id } }
        caster.onOpen = { [finding] r in finding.finder.remember(r) }
        // A test instance (LUCH_HOME) keeps to itself: no climb over the network, no announcement.
        if !Home.isolated { try? finding.finder.start("auto") }
        let identity = senderIdentity()
        if !Home.isolated {
            discovery.publish(name: identity.name, id: identity.id)
            startAskPort()
        }
        // Links and photos to an AirPlay TV pair as mirroring does: as this Mac, asking for a code when it shows one.
        AirPlayPlay.connect = { [senderID = identity.id] d, info in
            let ourName = SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "Mac"
            let t = AirPlayTarget(d, info: info, senderID: senderID, ourName: ourName)
            return try airPlayLink(t, id: d.id, pairings: AirPlayPairings()) { password in
                let waits: (() -> Bool)? = password ? nil : { AirPlayGate.shared.codeWaits(d.id) }
                let left: (() -> Double?)? = password ? nil : { AirPlayGate.shared.waitLeft(d.id) }
                return Thread.isMainThread
                    ? AirPlayCode.ask(d.name, password: password, hint: AirPlayCodes.hint(info), id: d.id, waits: waits,
                                      waitLeft: left)
                    : DispatchQueue.main.sync {
                        AirPlayCode.ask(d.name, password: password, hint: AirPlayCodes.hint(info), id: d.id,
                                        waits: waits, waitLeft: left)
                    }
            }
        }
        // A show asked for while an AirPlay TV's code waits (any way in): its window comes forward, nothing goes.
        AirPlayGate.shared.onAskAgain = { id in AirPlayCode.front(id) }
        startLocalServer()
        caster.onChange = { [weak self] in DispatchQueue.main.async { self?.rebuildMenu() } }
        caster.onWait = { r, w in ScreenNotices.tell(r, w) }
        caster.onShow = { [weak self] id, m in DispatchQueue.main.async { self?.levels.heardShow(id, m) } }
        caster.onShowEnded = { [weak self] id in DispatchQueue.main.async { self?.levels.forgetShow(id) } }
        caster.onStoppedElsewhere = { [weak self] _, words in
            DispatchQueue.main.async {
                self?.state = words
                self?.rebuildMenu()
            }
        }
        pairPrompt.start()
        pairPrompt.onChange = { [weak self] in self?.rebuildMenu() }
        ReportNotices.shared.start()
        setUpPresenting { [weak self] id in self?.currentReceiverID == id ? self?.engine : nil }
        wireTogether()
        caster.tvs.onChange = { [weak self] in DispatchQueue.main.async { self?.refreshReceivers() } }
        tvMirroring.files = { [caster] in try caster.files() }
        tvMirroring.soundRow = { [caster] row, yes in caster.tvs.playsSound(row, yes) }
        // Other TVs (DLNA, Chromecast, AirPlay screens) are real ones: not for a test instance.
        if !Home.isolated {
            caster.tvs.browse(AirPlayDNS.browser())
            // The old way's RTSP port (XGIMI's), for photos as stills: no rows of its own.
            caster.tvs.browse(AirPlayDNS.raopBrowser())
            caster.tvs.browse(MiceDNS.browser())
            caster.tvs.start()
        }
        startWebReceiver()
        MainActor.assumeIsolated { startReceivingIfChosen() }

        updates.isBusy = { [weak self] in self?.showingSomething ?? false }
        updates.onChange = { [weak self] in self?.rebuildMenu() }
        ReportNotices.shared.onUpdate = { [weak self] in self?.updates.offer() }
        updates.start()
        MediaKeys.explain = FirstLaunch.explainMediaKeys

        rebuildMenu()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }

        if Preferences.shared.mirrorOnLaunch {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.mirrorIfSingle() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Quitting: the stop is waited for, so the receiver learns of it before the process goes.
        if let engine { try? runBlocking { await engine.stop(reason: "quit") } }
        MainActor.assumeIsolated { receiving.stop() }
        _ = try? finding.direct.direct.off() // back to the Wi-Fi network a direct connection left
    }

    // MARK: - local API (luchctl)

    let caster = Caster()
    let pairPrompt = PairPrompt()
    let together = Together()
    /// A TV without Luch showing this screen (Cast Streaming, Miracast), if any (TVMirroring.swift).
    let tvMirroring = TVMirroring()
    /// "Receive on This Mac" (AppDelegate+Receive.swift).
    let receiving = MacReceiver()
    /// Another device asked for its screen, the last one (AppDelegate+AskForScreen.swift).
    var asking: Asking?
    /// Updating the app by itself (Updates.swift).
    let updates = AppUpdates()
    /// Where a paired TV asks for this screen or says it started a problem report (PROTOCOL.md 4n, 6d;
    /// AppDelegate+Report.swift, AppDelegate+ScreenAsk.swift).
    var askPort: AskPort?
    /// When the ask port was announced, and how its failures are retried. On the main thread.
    var askPortUp: Date?
    var askRetry = AskPortRetry()
    /// The TV showing this screen because it asked (4n), while it does.
    var askedBy: (id: String, name: String)?
    /// The questions up, by key (AppDelegate+ScreenAsk.swift).
    var screenQuestions: [String: ScreenQuestion] = [:] { didSet { updateTrayIcon() } }

    /// Whether this Mac shows or plays something anywhere, or shows another sender's screen: an update waits for it.
    /// On the main thread.
    var showingSomething: Bool {
        engine != nil || together.currentGroup() != nil || caster.showing
            || MainActor.assumeIsolated { receiving.sender != nil }
    }

    private func startLocalServer() {
        let server = LocalServer()
        server.handler = { [weak self] request in
            guard let self else { return ["error": "app is shutting down"] }
            if PairingCommands.commands.contains(request["cmd"] as? String ?? "") {
                var known: [Receiver] = []
                DispatchQueue.main.sync { known = self.receivers }
                return PairingCommands.handle(request, receivers: known)
            }
            if let answer = self.together.intercept(request) { return answer }
            if Self.askCommands.contains(request["cmd"] as? String ?? "") { return self.handleAsk(request) }
            if Self.reportCommands.contains(request["cmd"] as? String ?? "") { return self.handleReport(request) }
            if AppUpdates.commands.contains(request["cmd"] as? String ?? "") { return self.updates.handle(request) }
            if Self.autoReportCommands.contains(request["cmd"] as? String ?? "") {
                return onMain(request) { self.handleAutoReports($0) }
            }
            // What waits for a receiver's answer runs here, on the socket's thread, not on the main one.
            if WebReceiver.commands.contains(request["cmd"] as? String ?? "") { return webReceiver.handle(request) }
            if Caster.commands.contains(request["cmd"] as? String ?? "") {
                var known: [Receiver] = []
                var mirroring: String?
                DispatchQueue.main.sync {
                    known = self.receivers
                    mirroring = self.currentReceiverID
                }
                return self.caster.handle(request, receivers: known, mirroring: mirroring)
            }
            if Finding.commands.contains(request["cmd"] as? String ?? "") {
                var listed: [Receiver] = []
                DispatchQueue.main.sync { listed = self.receivers }
                return self.finding.handle(request, receivers: listed)
            }
            // The socket thread must not touch AppKit state directly.
            return onMain(request) { self.handleLocal($0) }
        }
        do {
            try server.start()
            self.server = server
        } catch {
            logFailure("app", "local server failed: \(error.localizedDescription)")
        }
    }

    /// Runs `work` on the main thread and waits for its answer. A request and an answer are JSON dictionaries, which are
    /// not Sendable: each is handed over through `Handoff` (one write, read under its lock), not shared.
    private func onMain(_ request: [String: Any],
                        _ work: @escaping @Sendable @MainActor ([String: Any]) -> [String: Any]) -> [String: Any] {
        let asked = Handoff<[String: Any]>()
        let answered = Handoff<[String: Any]>()
        asked.set(request)
        DispatchQueue.main.sync {
            if let request = asked.value { answered.set(work(request)) }
        }
        return answered.value ?? ["error": "no answer"]
    }

    /// Main-actor bound: its one caller is the local server's hop to the main thread, and it builds menu state.
    @MainActor
    private func handleLocal(_ request: [String: Any]) -> [String: Any] {
        switch request["cmd"] as? String ?? "" {
        case "ping":
            return ["ok": true]
        case "receivers":
            if !Home.isolated { try? finding.finder.start("auto") } // as luchd's list: the automatic ladder, at most every 30 s
            return ["receivers": receivers.map { receiver in
                ["id": receiver.id, "name": receiver.name, "model": receiver.model,
                 "address": receiver.address, "iface": receiver.interfaceName,
                 "port": Int(receiver.port), "kind": TVKind.of(receiver.id).rawValue,
                 "mirroring": (engine != nil && currentReceiverID == receiver.id) || tvMirroring.row == receiver.id,
                 "media_types": caster.mediaTypes(receiver.id) ?? finding.finder.cachedWelcome(receiver.id)?["media_types"] ?? NSNull(),
                 "levels": levels.known[receiver.id]?.dictionary ?? [:], "show": levels.showText(receiver.id)]
                    .merging(speakerFields(receiver)) { a, _ in a }
            }]
        case "levels":
            // The TVs' volume and battery as known now, every TV listed ({} when nothing is known); with "refresh",
            // each is asked again (not waited for), its answer in a later call.
            if request["refresh"] as? Bool == true { askLevels() }
            return ["levels": receivers.map { r in
                ["id": r.id, "name": r.name, "levels": levels.known[r.id]?.dictionary ?? [:],
                 "show": levels.showText(r.id)]
            }]
        case "state":
            return ["state": state, "streaming": engine != nil, "stats": statsDictionary()]
        case "stats":
            return ["stats": statsDictionary()]
        case "mirror":
            if let frameMs = (request["frame_ms"] as? NSNumber)?.intValue { frameMsOverride = frameMs }
        if let codec = request["codec"] as? String, let value = CodecChoice(rawValue: codec) {
            codecOverride = value
        }
        if let mode = request["size_mode"] as? String, let value = SizeMode(rawValue: mode) {
            sizeModeOverride = value
        }
        if let preset = request["preset"] as? String, let value = QualityPreset.parse(preset) {
            presetOverride = value
        }
        if let profile = request["profile"] as? String, let value = VideoProfile(rawValue: profile) {
            self.profileOverride = value
        }
            let wanted = (request["id"] as? String) ?? (request["name"] as? String)
            let match = receivers.first { $0.id == wanted || $0.name == wanted }
                ?? (receivers.count == 1 ? receivers[0] : nil)
            guard let receiver = match else { return ["error": "receiver not found"] }
            let system = request["system"] as? Bool == true
            if let way = tvMirrorWay(receiver) ?? tvSpeakerWay(receiver) {
                let soundOnly = request["source"] as? String == "audio" || !way.can.contains("mirror")
                if way.kind == .airplay, !soundOnly, system || airPlayInfo(way)?.mirrors != true {
                    guard request["source"] == nil else {
                        return ["error": "\(receiver.name) is mirrored by macOS itself over AirPlay: no source to choose"]
                    }
                    startTVMirror(receiver, way: way, system: true)
                    return ["ok": true, "receiver": receiver.name, "way": "airplay-system"]
                }
                guard request["source"] == nil || request["source"] as? String == "audio" else {
                    return ["error": "\(receiver.name) shows the whole screen over \(way.kind.way): no other source"]
                }
                startTVMirror(receiver, way: way, soundOnly: soundOnly)
                return ["ok": true, "receiver": receiver.name, "way": way.kind.way]
            }
            if system { return ["error": "--system is for AirPlay TVs"] }
            if TVKind.of(receiver.id) != .luch {
                return ["error": "\(receiver.name) cannot show this screen: it plays files and links (luchctl cast)"]
            }
            if let word = request["source"] as? String {
                guard let source = MirrorSource.parse(word, which: request["which"] as? String) else {
                    return ["error": "mirror: fast|monitor|window|virtual|audio or asis|extend|speed|quality|mac"]
                }
                return mirror(source, on: receiver)
            }
            let ultra = (request["ultra"] as? String).flatMap(UltraPriority.init(rawValue:))
            if request["ultra"] != nil, ultra == nil { return ["error": "ultra: speed, quality or mac"] }
            startMirror(receiver, extend: request["extend"] as? Bool, ultra: ultra)
            return ["ok": true, "receiver": receiver.name]
        case "screen":
            guard let mode = (request["mode"] as? String).flatMap(ScreenMode.init(rawValue:)) else {
                return ["error": "screen: asis, speed, quality, mac or extend"]
            }
            guard let id = currentReceiverID, let r = receivers.first(where: { $0.id == id }) else {
                return ["error": "not mirroring"]
            }
            Preferences.shared.setScreenMode(mode, for: r.id)
            switchScreen(mode, on: r)
            return ["ok": true, "receiver": r.name]
        case "warmth":
            let value: Double
            if let number = request["value"] as? NSNumber { value = number.doubleValue }
            else if let text = request["value"] as? String, let parsed = Double(text) { value = parsed }
            else { return ["error": "warmth expects a number 0...1"] }
            let warmth = min(1, max(0, value))
            Preferences.shared.warmth = warmth
            engine?.warmth = warmth     // live: the next frame is already warmer
            rebuildMenu()
            return ["ok": true, "warmth": warmth]
        case "watch_device":
            if let on = request["on"] as? Bool, on != Preferences.shared.watchDevice {
                Preferences.shared.watchDevice = on
                log("app: luchctl watch device -> \(on)")
                restartIfStreaming()
            }
            return ["ok": true, "watch_device": Preferences.shared.watchDevice]
        case "stop":
            stopMirror()
            return ["ok": true]
        case "displays", "windows":
            return sources(request["cmd"] as? String ?? "")
        case "receive":
            return handleReceive(request)
        default:
            return ["error": "unknown command"]
        }
    }

    private func statsDictionary() -> [String: Any] {
        guard let stats = engine?.lastStats else { return [:] }
        var out: [String: Any] = ["est_ms": stats.estMs, "host_ms": stats.hostMs,
                                  "rtt_ms": stats.rttMs, "fps": stats.fps, "mbps": stats.mbps,
                                  "audio": stats.audioPackets]
        if let decode = stats.decodeMs { out["decode_ms"] = decode }
        // The TV's own numbers as they came, whether or not the menu talks about them.
        if let battery = stats.battery { out["battery"] = battery }
        if let charging = stats.charging { out["charging"] = charging }
        if let thermal = stats.thermal { out["thermal"] = thermal }
        if let headroom = stats.thermalHeadroom { out["thermal_headroom"] = headroom }
        return out
    }

    // MARK: - menu

    func refreshReceivers() {
        let found = caster.rows(finding.finder.list())
        // Called on the main thread only, as all of the menu.
        receivers = MainActor.assumeIsolated { withoutThisMac(found) } + webReceiver.receivers
        updateHiddenNames()
        rebuildMenu()
    }

    func rebuildMenu() {
        updateTrayIcon()
        // Rebuilt under the pointer, an open menu would close its submenus: wait for it to close.
        if menuOpen {
            pendingMenuRefresh = true
            return
        }
        menu.removeAllItems()
        levels.forgetRows()

        // What is happening now, and the way to stop it, before anything else.
        let busy = engine != nil || state != "Idle"
        if busy { menu.addItem(.label(state)) }
        statsItem = nil
        if engine != nil {
            if !statsLine.isEmpty {
                let stats = NSMenuItem.label(statsLine)
                statsItem = stats
                menu.addItem(stats)
            }
            askedStatusItems().forEach(menu.addItem)
            menu.addItem(.run("Stop Mirroring", symbol: "stop.circle") { [weak self] in self?.stopMirror() })
        }
        addTVMirrorStatus(to: menu)
        let playingTogether = together.addStatusItems(to: menu)
        if needsScreenRecording { screenRecordingItems().forEach(menu.addItem) }
        let update = updates.menuItems()
        update.forEach(menu.addItem)
        if busy || playingTogether || needsScreenRecording || !update.isEmpty { menu.addItem(.separator()) }

        // The first time: where a TV comes from, and the harder search right here, not two menus down.
        if receivers.isEmpty {
            menu.addItem(.label("No receivers found yet"))
            menu.addItem(.label("Open Luch on the TV: it shows up here"))
            menu.addItem(finding.searchHarderItem())
        }
        var speakersShown = false
        for receiver in receivers {
            if !speakersShown, caster.isSpeakerRow(receiver.id, luch: receivers) {
                speakersShown = true
                menu.addItem(.label("Speakers"))
            }
            let item = NSMenuItem(title: receiver.name, action: nil, keyEquivalent: "")
            // The menu follows the way in use: a Luch receiver's, or a TV's without Luch when that way is taken.
            let way = wayRow(receiver)
            let sub = receiver.service == "web" ? webBrowserMenu(receiver)
                : way.way == .luch ? receiverMenu(receiver) : tvMenu(receiver)
            decorate(item, for: receiver, menu: sub, row: way)
            levels.show(item, row: receiver.id)
            item.submenu = sub
            let shown = caster.existing(receiver.id)?.showing != nil || currentReceiverID == receiver.id
                || caster.tvs.session(receiver.id) != nil || tvMirroring.row == receiver.id
            if shown { item.state = .on }
            // Showing now, or paused: the row's state in place of its way's icon (luch-parity spec/icons.json); a
            // start still connecting keeps the way's.
            let (showsNow, paused) = Self.rowShows(rowFacts(receiver.id))
            item.image = Ways.image(Icons.row(way: way.way, showing: showsNow, paused: paused))
            menu.addItem(item)
        }
        finding.addMenu(to: menu, online: receivers)
        menu.addItem(webMenuItem())
        MainActor.assumeIsolated {
            addReceiveItems()
            menu.addItem(askItem())
        }

        menu.addItem(.separator())
        together.addMenuItems(to: menu, receivers: receivers)
        menu.addItem(.separator())

        menu.addItem(settingsItem())
        menu.addItem(.separator())
        menu.addItem(reportMenuItem())
        menu.addItem(updates.checkItem())
        let quit = NSMenuItem(title: "Quit Luch", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    /// The picture and sound, how the app starts, and the expert's knobs, out of the first level.
    private func settingsItem() -> NSMenuItem {
        let parent = NSMenuItem(title: "Settings", action: nil, keyEquivalent: "")
        parent.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        let settings = NSMenu()

        let audio = NSMenuItem(title: "Send This Mac's Sound", action: #selector(toggleAudio), keyEquivalent: "")
        audio.target = self
        audio.state = Preferences.shared.audio ? .on : .off
        settings.addItem(audio)

        // One row: label, slider, percentage. A bare NSSlider as the item view sits crooked in a menu.
        let row = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 26))
        let label = NSTextField(labelWithString: "Warm")
        label.font = .menuFont(ofSize: 13)
        label.frame = NSRect(x: 22, y: 5, width: 44, height: 16)
        row.addSubview(label)

        let slider = NSSlider(value: Preferences.shared.warmth, minValue: 0, maxValue: 1, target: self,
                              action: #selector(warmthChanged(_:)))
        slider.isContinuous = true
        slider.controlSize = .small
        slider.frame = NSRect(x: 70, y: 4, width: 148, height: 18)
        row.addSubview(slider)

        let percent = NSTextField(labelWithString: String(format: "%d%%", Int((Preferences.shared.warmth * 100).rounded())))
        percent.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        percent.textColor = .secondaryLabelColor
        percent.frame = NSRect(x: 222, y: 5, width: 32, height: 16)
        row.addSubview(percent)
        warmPercent = percent

        let warmItem = NSMenuItem()
        warmItem.view = row
        warmItem.toolTip = "A warmer picture on the TV in the evening, as Night Shift"
        settings.addItem(warmItem)

        // Warn about the cost, do not silently change the user's choice.
        let onBattery = engine?.deviceOnBattery ?? false
        settings.addItem(choices("Quality", QualityPreset.allCases.map {
            ($0.rawValue, $0.label + (onBattery && $0 != .low ? " — drains the battery faster" : ""))
        }, chosen: Preferences.shared.preset, #selector(setPreset(_:))))
        settings.addItem(choices("Picture Fit", SizeMode.allCases.map { ($0.rawValue, $0.label) },
                                 chosen: Preferences.shared.sizeMode, #selector(setSizeMode(_:))))

        let display = NSMenuItem(title: "Display", action: nil, keyEquivalent: "")
        let displayMenu = NSMenu()
        let main = NSMenuItem(title: "Main display", action: #selector(setDisplay(_:)), keyEquivalent: "")
        main.target = self
        main.representedObject = -1
        main.state = Preferences.shared.display == nil ? .on : .off
        displayMenu.addItem(main)
        for (index, screen) in NSScreen.screens.enumerated() {
            let item = NSMenuItem(title: screen.localizedName, action: #selector(setDisplay(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = index
            item.state = Preferences.shared.display == index ? .on : .off
            displayMenu.addItem(item)
        }
        display.submenu = displayMenu
        settings.addItem(display)
        let watch = NSMenuItem(title: "Watch the TV's Heat", action: #selector(toggleWatchDevice),
                               keyEquivalent: "")
        watch.target = self
        watch.state = Preferences.shared.watchDevice ? .on : .off
        watch.toolTip = "A 🔥 on the TV when it runs hot, and notes on its heat and battery in this menu. The volume and battery next to the TV's name show either way"
        settings.addItem(watch)
        settings.addItem(hotMenuItem())

        settings.addItem(.separator())
        settings.addItem(quietItem())
        let launch = NSMenuItem(title: "Mirror When Luch Starts", action: #selector(toggleMirrorOnLaunch), keyEquivalent: "")
        launch.target = self
        launch.state = Preferences.shared.mirrorOnLaunch ? .on : .off
        launch.toolTip = "To the only TV there is, a few seconds after Luch starts"
        settings.addItem(launch)
        let login = NSMenuItem(title: "Start at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        settings.addItem(login)
        settings.addItem(updates.automaticItem())
        if let reports = autoReportsItem() { settings.addItem(reports) }

        settings.addItem(.separator())
        settings.addItem(.label("Advanced"))
        let codecs = CodecChoice.allCases.map { c in
            (c.rawValue, c == .auto ? "Auto" : c == .h264 ? "H.264" : c.rawValue.uppercased())
        }
        settings.addItem(choices("Codec", codecs, chosen: Preferences.shared.codec, #selector(setCodec(_:))))
        let bitrate = NSMenuItem(title: "Bitrate", action: nil, keyEquivalent: "")
        let bitrateMenu = NSMenu()
        // Auto (0): from the plan's size, frame rate and codec (AutoBitrate).
        for kbps in [0, 10_000, 20_000, 30_000] {
            let title = kbps == 0 ? "Auto" : "\(kbps / 1000) Mbit/s"
            let item = NSMenuItem(title: title, action: #selector(setBitrate(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = kbps
            item.state = Preferences.shared.bitrate == kbps ? .on : .off
            bitrateMenu.addItem(item)
        }
        bitrate.submenu = bitrateMenu
        settings.addItem(bitrate)
        let sound = [0, 64_000, 96_000, 128_000, 192_000].map { bps in
            (String(bps), bps == 0 ? "Auto" : "\(bps / 1000) kbit/s")
        }
        settings.addItem(choices("Sound Bitrate", sound, chosen: String(Preferences.shared.audioBitrate),
                                 #selector(setAudioBitrate(_:))))
        let frames = [
            ("5", "5 ms · least delay"),
            ("10", "10 ms"),
            ("20", "20 ms · steadiest"),
        ]
        settings.addItem(choices("Sound Frame Size", frames, chosen: String(Preferences.shared.audioFrameMs),
                                 #selector(setAudioFrameMs(_:))))
        // The default for every receiver without its own choice (its own is under the receiver, Sound Format).
        settings.addItem(castDelayItem())
        settings.addItem(airPlayHEVCItem())
        settings.addItem(choices("Sound Format", SoundFormat.allCases.map { ($0.rawValue, $0.label) },
                                 chosen: SyncStore.shared.defaultSoundFormat.rawValue, #selector(setSoundFormat(_:))))
        if let engine, engine.options.audio || engine.options.soundOnly {
            let tone = NSMenuItem.run("Play a Test Tone", symbol: "speaker.wave.2") { engine.soundTest() }
            tone.toolTip = "A short beep through the TV, to hear how late the sound is"
            settings.addItem(tone)
        }
        together.addAdvancedItems(to: settings, receivers: receivers)
        if ShellSetup.needsPassword {
            let cli = NSMenuItem.run("Install the luchctl Command…", symbol: "terminal") { [weak self] in
                if let why = ShellSetup.linkWithPassword(), !why.isEmpty {
                    Finding.alert("luchctl is not installed", why, buttons: ["OK"])
                }
                self?.rebuildMenu()
            }
            cli.toolTip = "Luch in a terminal: puts luchctl in /usr/local/bin (macOS asks for an administrator's password)"
            settings.addItem(cli)
        }

        parent.submenu = settings
        return parent
    }

    /// A submenu of choices sent to `action` with their raw value; the one in use is checked.
    private func choices(_ title: String, _ options: [(String, String)], chosen: String, _ action: Selector) -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let m = NSMenu()
        for (raw, label) in options {
            let item = NSMenuItem(title: label, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = raw
            item.state = chosen == raw ? .on : .off
            m.addItem(item)
        }
        parent.submenu = m
        return parent
    }

    /// Once refused, macOS asks no more: the switch in System Settings, then a restart for the app to see it.
    private func screenRecordingItems() -> [NSMenuItem] {
        [.run("Open Screen Recording Settings…", symbol: "lock.shield") {
            if let pane = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(pane)
            }
        },
         .run("Restart Luch", symbol: "arrow.clockwise") {
            let relaunch = Process()
            relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
            relaunch.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
            try? relaunch.run()
            NSApp.terminate(nil)
        }]
    }

    private func tick() {
        guard let stats = engine?.lastStats else {
            if engine == nil && !statsLine.isEmpty {
                statsLine = ""
                statsItem?.title = statsLine
            }
            return
        }
        apply(stats)
    }

    // MARK: - actions

    @objc private func mirrorIfSingle() {
        guard engine == nil, receivers.count == 1, TVKind.of(receivers[0].id) == .luch else { return }
        startMirror(receivers[0])
    }

    /// `attempt`: the move waiting for this start (MirrorWaiters); any other start ends that wait.
    /// `asked`: the TV that asked for this screen (PROTOCOL.md 4n), said in the menu while the show it started lasts
    /// (a restart of that show passes it on); any other start or a Stop is no longer it.
    func startMirror(_ receiver: Receiver, soundOnly: Bool = false, extend: Bool? = nil,
                     ultra: UltraPriority? = nil, window: CGWindowID? = nil, displayID: CGDirectDisplayID? = nil,
                     attempt: UUID? = nil, asked: (id: String, name: String)? = nil) {
        mirrorWaiters.startingOther(except: attempt)
        // A TV without Luch (or one picked to be reached another way) goes its own way (TVMirroring.swift).
        if let way = tvMirrorWay(receiver) {
            askedBy = nil
            startTVMirror(receiver, way: way, soundOnly: soundOnly)
            return
        }
        // Nothing asked for: the way chosen for this TV in its menu (also for mirror on launch and luchctl).
        let saved = Preferences.shared.screenMode(for: receiver.id)
        let ultra = ultra ?? (extend == nil && !soundOnly ? saved.ultra : nil)
        let extend = extend ?? (!soundOnly && ultra == nil && saved == .extend)
        // Switching sessions: let the receiver close the previous one first, otherwise it tears
        // down the new session a few hundred ms after start.
        if let old = engine {
            engine = nil
            currentReceiverID = nil
            state = "Switching…"
            let queued = nextStart()
            start.switching(queued)
            rebuildMenu()
            DispatchQueue.global(qos: .userInitiated).async {
                try? runBlocking { await old.stop(reason: "switch") }
                Thread.sleep(forTimeInterval: 0.8)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    switch self.start.queued(queued) {
                    case .begin:
                        break
                    case .stopped:
                        // Stopped in the switch's pause: nothing shows, a move waiting for this start is told.
                        self.state = "Idle"
                        self.mirrorWaiters.result(row: receiver.id, "stopped")
                        self.rebuildMenu()
                        return
                    case .replaced:
                        return  // another start took its place and says what happens
                    }
                    self.beginMirror(receiver, soundOnly: soundOnly, extend: extend, ultra: ultra, window: window,
                                      displayID: displayID, asked: asked)
                }
            }
            return
        }
        beginMirror(receiver, soundOnly: soundOnly, extend: extend, ultra: ultra, window: window, displayID: displayID,
                    asked: asked)
    }

    /// Whether this Mac may record its screen; asks (with our words first) when it was never asked. False when it may
    /// not: the menu then says what to do.
    func screenRecordingAllowed(for receiver: Receiver) -> Bool {
        guard !CGPreflightScreenCaptureAccess() else { return true }
        // What it is for and what to click, before macOS's own words.
        guard FirstLaunch.explainScreenRecording(for: receiver.name) else {
            state = "Idle"
            rebuildMenu()
            return false
        }
        // The system dialog only comes forward for a regular, active app; a background
        // accessory app gets an immediate "declined" with no window at all.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        _ = CGRequestScreenCaptureAccess()
        if !CGPreflightScreenCaptureAccess() {
            // Second system path: ScreenCaptureKit itself triggers the prompt on modern macOS.
            let ready = DispatchSemaphore(value: 0)
            SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { _, _ in
                ready.signal()
            }
            _ = ready.wait(timeout: .now() + 5)
        }
        NSApp.setActivationPolicy(.accessory)
        if !CGPreflightScreenCaptureAccess() {
            // Once refused, macOS shows no dialog again: only the switch in Settings can allow it, and the
            // app sees the change only after it restarts.
            state = "Luch may not record the screen yet: in System Settings › Privacy & Security › Screen & System Audio "
                + "Recording turn Luch on, then restart Luch"
            needsScreenRecording = true
            rebuildMenu()
            if let pane = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(pane)
            }
            return false
        }
        return true
    }

    /// How a show went for Screen Recording, on the main thread; the caller rebuilds the menu. `why`: the failure or
    /// the end of a show; a capture macOS refused keeps the way to allow it (Settings, then a restart) in the menu.
    /// nil: a show started, so the screen may be recorded and that way goes.
    func noteScreenRecording(_ why: String?) {
        guard let why else { return needsScreenRecording = false }
        guard Plain.kind(why) == "screenRecording" else { return }
        log("screen recording: refused by macOS (\(why)); preflight says \(CGPreflightScreenCaptureAccess())")
        needsScreenRecording = true
    }

    private func beginMirror(_ receiver: Receiver, soundOnly: Bool, extend: Bool, ultra: UltraPriority?,
                             window: CGWindowID?, displayID: CGDirectDisplayID?, asked: (id: String, name: String)?) {
        guard screenRecordingAllowed(for: receiver) else {
            start.clear()
            return mirrorWaiters.result(row: receiver.id, state)
        }

        stopMirror()
        askedBy = asked
        DispatchQueue.global(qos: .userInitiated).async { [together] in together.stop() }
        var options = MirrorOptions()
        options.bitrate = Preferences.shared.bitrate
        options.audioBitrate = Preferences.shared.audioBitrate
        options.audioMode = SyncStore.shared.audioMode(receiver.id)
        options.soundFormat = SyncStore.shared.effectiveSoundFormat(receiver.id)
        options.audio = Preferences.shared.audio && options.audioMode != .off
        options.display = Preferences.shared.display
        options.codec = codecOverride ?? (CodecChoice(rawValue: Preferences.shared.codec) ?? .auto)
        options.sizeMode = sizeModeOverride ?? (SizeMode(rawValue: Preferences.shared.sizeMode) ?? .fit)
        options.preset = presetOverride ?? (QualityPreset.parse(Preferences.shared.preset) ?? .balanced)
        options.warmth = Preferences.shared.warmth
        options.watchDevice = Preferences.shared.watchDevice
        options.hdr = Preferences.shared.hdr
        options.audioFrameMs = frameMsOverride ?? Preferences.shared.audioFrameMs
        options.profile = profileOverride
        options.soundOnly = soundOnly
        options.extend = extend
        options.ultra = ultra
        options.window = window
        options.displayID = displayID ?? (extend || ultra != nil || window != nil ? nil : self.displayID(for: receiver))
        if !soundOnly { applyHeat(&options, for: receiver.id) }
        let engine = Engine(options: options)
        let this = nextStart()
        if !soundOnly { engine.input = inputControl(for: receiver) }
        engine.shareArt = { [caster] file, client, me in caster.shareArt(file, client: client, me: me) }
        engine.onWaitingForAllow = { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.start.isLive(this) else { return }  // replaced or stopped meanwhile
                self.start.allow(this)
                self.state = "Press Allow on \(receiver.name): left, then OK on its remote"
                self.rebuildMenu()
            }
        }
        engine.onStats = { [weak self] stats in
            DispatchQueue.main.async { self?.apply(stats) }
        }
        engine.onLevels = { [weak self] l in
            DispatchQueue.main.async { self?.levels.set(receiver.id, l) }
        }
        engine.onShow = { [weak self] show in
            DispatchQueue.main.async { self?.levels.setShow(receiver.id, show) }
        }
        // The one window shared went off the screen: the TV gets the sound alone (PROTOCOL.md 4).
        engine.onWindowHidden = { hidden in ScreenNotices.windowHidden(receiver, hidden) }
        engine.onStopped = { [weak self] reason in
            ScreenNotices.shared?.windowHidden(receiver, false)  // a hidden window's notice ends with its show
            DispatchQueue.main.async {
                guard let self else { return }
                // The live session to the same TV keeps its show (a stale engine there ends after it started).
                if !(self.currentReceiverID == receiver.id && self.engine != nil && !self.start.isLive(this)) {
                    self.levels.forgetShow(receiver.id)
                }
                ShownFailure.stopped("session", reason)
                let ended = self.start.stopped(this)
                // Replaced by a newer session or stopped from the menu: its end is not this Mac's mirror's.
                guard ended != .notLive else { return }
                if ended == .endedStarting {
                    // It ended before its start returned: the start failed (its own answer then says nothing).
                    ShownFailure.report("session", "start failed: ended: \(reason)")
                    self.startFailed = true
                    self.mirrorWaiters.result(row: receiver.id, Plain.stopped(reason) ?? reason)
                }
                // Ended by itself (the receiver closed or went silent, the capture stopped): no longer shown,
                // or the menu and `luchctl state` would say it still is.
                self.engine = nil
                self.forgetHeat()
                self.currentReceiver = nil
                self.currentReceiverID = nil
                self.state = Plain.stopped(reason) ?? "Idle"
                // macOS took the permission away during the show: its way back stays in the menu.
                self.noteScreenRecording(reason)
                self.statsLine = ""
                self.rebuildMenu()
            }
        }
        self.engine = engine
        currentReceiverID = receiver.id
        currentReceiver = receiver
        startFailed = false
        start.began(this)
        state = extend ? "Connecting to \(receiver.name)… the first time, choose Extend in the macOS dialog"
            : "Connecting to \(receiver.name)…"
        rebuildMenu()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try runBlocking { try await engine.start(receiver: receiver) }
                self?.together.sessionStarted(receiver.id)
                self?.finding.finder.remember(receiver)
                let codec = engine.plan?.codec.label ?? ""
                let batteryNote = engine.deviceOnBattery ? " · 🔋 on battery" : ""
                DispatchQueue.main.async {
                    guard let self else { return }
                    // Stopped or replaced while it connected or waited for Allow: it is not shown, it stops.
                    guard self.start.started(this) else {
                        DispatchQueue.global(qos: .userInitiated).async {
                            try? runBlocking { await engine.stop(reason: "menu") }
                        }
                        return
                    }
                    self.mirrorWaiters.result(row: receiver.id, nil)
                    self.noteScreenRecording(nil)
                    self.state = soundOnly ? "Playing sound on \(receiver.name)"
                        : extend ? "\(receiver.name) is a second screen · \(codec)"
                        : ultra != nil ? "Mirroring to \(receiver.name) at its \(engine.ultraMode.map { "\($0)" } ?? "") · \(codec)"
                        : window != nil ? "Showing a window on \(receiver.name) · \(codec)"
                        : "Mirroring to \(receiver.name) · \(codec)\(batteryNote)"
                    self.rebuildMenu()
                }
            } catch {
                DispatchQueue.main.async {
                    // A start replaced or stopped meanwhile fails for no one: the live session stays as it is.
                    guard let self, self.start.failed(this) else { return }
                    // The TV shows a code: the window for it comes with the pairing, and the mirror starts after.
                    if case ConnectError.pairingNeeded = error {
                        // A move waiting for this start goes on waiting through the pairing.
                        let attempt = self.mirrorWaiters.token(for: receiver.id)
                        self.pairPrompt.after(receiver.id) { [weak self] in
                            self?.startMirror(receiver, soundOnly: soundOnly, extend: extend, ultra: ultra,
                                              attempt: attempt, asked: asked)
                        }
                        self.state = "Pairing with \(receiver.name): type the code the TV shows"
                    } else {
                        ShownFailure.report("session", "start failed: \(error.localizedDescription)")
                        self.startFailed = Plain.problem(error.localizedDescription) != nil
                        self.state = Plain.problem(error.localizedDescription).map { "\(receiver.name): \($0)" } ?? "Idle"
                        // Allowed by the preflight, refused by macOS at the capture (the periodic question, a
                        // switch turned off since, a grant made for another build of Luch).
                        self.noteScreenRecording(error.localizedDescription)
                        self.mirrorWaiters.result(row: receiver.id,
                                                   Plain.problem(error.localizedDescription) ?? error.localizedDescription)
                    }
                    self.engine = nil
                    self.rebuildMenu()
                }
            }
        }
    }

    private func apply(_ stats: SessionStats) {
        let (line, details) = Plain.session(stats, watch: engine?.options.watchDevice ?? false)
        let first = statsLine.isEmpty
        statsLine = line
        statsItem?.title = line
        statsItem?.toolTip = details
        if first { rebuildMenu() } // the line appears with the first numbers
        checkHeat(stats, receiver: currentReceiver)
    }

    @objc func stopMirror() {
        askedBy = nil
        startFailed = false
        start.clear()
        // macOS's own mirror is no longer Luch's to show (it is stopped in Control Center).
        if systemMirrorRow != nil {
            systemMirrorRow = nil
            systemWatchGeneration += 1
            rebuildMenu()
        }
        if tvMirroring.active {
            tvMirroring.stop()
            state = "Idle"
            rebuildMenu()
        }
        guard let engine else { return }
        forgetHeat()
        self.engine = nil
        currentReceiverID = nil
        currentReceiver = nil
        state = "Stopping…"
        statsLine = ""
        rebuildMenu()
        DispatchQueue.global(qos: .userInitiated).async {
            try? runBlocking { await engine.stop(reason: "menu") }
            DispatchQueue.main.async { [weak self] in
                self?.state = "Idle"
                self?.rebuildMenu()
            }
        }
    }

    @objc private func toggleAudio() {
        Preferences.shared.audio.toggle()
        log("app: menu audio -> \(Preferences.shared.audio)")
        restartIfStreaming()
    }

    /// Colour temperature applies live: no restart, no menu rebuild — the next frame is already warmer.
    @objc private func warmthChanged(_ sender: NSSlider) {
        let warmth = min(1, max(0, sender.doubleValue))
        Preferences.shared.warmth = warmth
        engine?.warmth = warmth
        warmPercent?.stringValue = String(format: "%d%%", Int((warmth * 100).rounded()))
    }

    @objc private func setPreset(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        log("app: menu quality -> \(raw)")
        presetOverride = nil
        Preferences.shared.preset = raw
        restartIfStreaming()
    }

    @objc private func setSizeMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        log("app: menu size -> \(raw)")
        sizeModeOverride = nil
        Preferences.shared.sizeMode = raw
        restartIfStreaming()
    }

    @objc private func setCodec(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        log("app: menu codec -> \(raw)")
        codecOverride = nil
        Preferences.shared.codec = raw
        restartIfStreaming()
    }

    @objc private func setAudioBitrate(_ sender: NSMenuItem) {
        guard let bps = (sender.representedObject as? String).flatMap(Int.init) else { return }
        log("app: menu sound bitrate -> \(bps)")
        Preferences.shared.audioBitrate = bps
        restartIfStreaming()
    }

    @objc private func setAudioFrameMs(_ sender: NSMenuItem) {
        guard let ms = (sender.representedObject as? String).flatMap(Int.init) else { return }
        log("app: menu sound frame -> \(ms) ms")
        // The menu's choice wins over `luchctl --frame-ms` from here on, as the codec menu does for --codec.
        frameMsOverride = nil
        Preferences.shared.audioFrameMs = ms
        restartIfStreaming()
    }

    @objc private func setSoundFormat(_ sender: NSMenuItem) {
        guard let format = (sender.representedObject as? String).flatMap(SoundFormat.init(rawValue:)) else { return }
        log("app: menu sound format -> \(format.rawValue)")
        SyncStore.shared.defaultSoundFormat = format
        restartIfStreaming()
    }

    @objc private func setBitrate(_ sender: NSMenuItem) {
        guard let kbps = sender.representedObject as? Int else { return }
        log("app: menu bitrate -> \(kbps)")
        Preferences.shared.bitrate = kbps
        restartIfStreaming()
    }

    @objc private func setDisplay(_ sender: NSMenuItem) {
        guard let index = sender.representedObject as? Int else { return }
        log("app: menu display -> \(index)")
        Preferences.shared.display = index < 0 ? nil : index
        restartIfStreaming()
    }

    /// A setting changed while streaming: apply it now instead of waiting for the next Mirror.
    private func restartIfStreaming() {
        guard let receiver = currentReceiver, engine != nil else {
            rebuildMenu()
            return
        }
        log("app: setting changed while streaming, restarting (engine=\(engine != nil), receiver=\(receiver.name))")
        // A window shown stays shown; a show a TV asked for stays said as one.
        if let window = engine?.options.window { startMirror(receiver, extend: false, window: window, asked: askedBy) }
        else { startMirror(receiver, asked: askedBy) }
    }

    @objc private func toggleWatchDevice() {
        Preferences.shared.watchDevice.toggle()
        log("app: menu watch device -> \(Preferences.shared.watchDevice)")
        restartIfStreaming() // the TV hears it in the start
    }

    @objc private func toggleMirrorOnLaunch() {
        Preferences.shared.mirrorOnLaunch.toggle()
        rebuildMenu()
    }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            state = "Could not change Start at Login: \(error.localizedDescription)"
            logFailure("app", "login item failed: \(error.localizedDescription)")
        }
        rebuildMenu()
    }
}

// MARK: - a receiver's menu: everything luchctl does, for the mouse

extension AppDelegate {
    fileprivate func receiverMenu(_ r: Receiver) -> NSMenu {
        let m = NSMenu()
        let mirroringHere = currentReceiverID == r.id
        let mode = Preferences.shared.screenMode(for: r.id)
        m.addItem(.run(mode == .extend ? "Use as Second Screen" : "Mirror Screen", symbol: mode.symbol) { [weak self] in
            self?.startMirror(r, extend: mode == .extend, ultra: mode.ultra)
        })
        let modeItem = NSMenuItem(title: "Show As: \(mode.short)", action: nil, keyEquivalent: "")
        let modeMenu = NSMenu()
        for each in ScreenMode.allCases {
            if each == .extend { modeMenu.addItem(.separator()) }
            let item = NSMenuItem.run(each.label) { [weak self] in
                Preferences.shared.setScreenMode(each, for: r.id)
                self?.switchScreen(each, on: r)
            }
            if each == mode { item.state = .on }
            modeMenu.addItem(item)
        }
        addScreenSources(to: modeMenu, for: r)
        modeItem.submenu = modeMenu
        m.addItem(modeItem)
        m.addItem(.run("Sound Only (as a Speaker)", symbol: "hifispeaker") { [weak self] in self?.startMirror(r, soundOnly: true) })
        if mirroringHere {
            m.addItem(.run("Stop Mirroring", symbol: "stop.circle") { [weak self] in self?.stopMirror() })
        }
        inputItems(for: r).forEach(m.addItem)
        together.addReceiverItems(to: m, receiver: r)
        finding.direct.items(for: r).forEach(m.addItem)

        m.addItem(.separator())
        m.addItem(.run("Show File…", symbol: "doc") { [weak self] in self?.chooseFiles(for: r) })
        let link = Self.clipboardLink()
        let linkTitle = link.flatMap { URL(string: $0)?.host }.map { "Show Link from Clipboard (\($0))" }
            ?? "Show Link from Clipboard"
        m.addItem(.run(linkTitle, enabled: link != nil, symbol: "link") { [weak self] in
            if let link { self?.send(["cmd": "cast", "items": [link]], to: r) }
        })
        presentingItems(r, mirroringHere: mirroringHere).forEach(m.addItem)

        if let s = caster.existing(r.id), let kind = s.showing {
            m.addItem(.separator())
            addShowing(kind, session: s, to: m, receiver: r)
        }

        addShowControls(to: m, receiver: r)
        // Last among the show's controls (PROTOCOL.md 4p).
        if let move = moveItem(r) {
            m.addItem(.separator())
            m.addItem(move)
        }

        m.addItem(.separator())
        m.addItem(volumeItem(r))
        m.addItem(.run("Turn Off the TV", symbol: "power") { [weak self] in self?.send(["cmd": "sleep"], to: r) })
        m.addItem(.separator())
        pairPrompt.menuItems(for: r) { [weak self] in self?.send(["cmd": "connect"], to: r) }.forEach(m.addItem)
        if let ask = screenAskItem(r) { m.addItem(ask) }
        return m
    }

    /// What the TV shows from another device, and its controls (PROTOCOL.md 4o); this Mac's own show has its own
    /// controls above.
    private func addShowControls(to m: NSMenu, receiver r: Receiver) {
        guard let show = levels.shows[r.id], show.isShown, show.fromID != levels.ownID else { return }
        m.addItem(.separator())
        m.addItem(.label(show.text(ownID: levels.ownID)))
        for button in show.buttons {
            m.addItem(.run(button.label) { [weak self] in self?.press(button, on: r) })
        }
    }

    /// Sends a show control on a connection of its own; a refusal is told, the show_state after it shown.
    private func press(_ button: TVShowing.Button, on r: Receiver) {
        Task { [weak self] in
            let out = await ShowControl.send(button.command, to: r)
            DispatchQueue.main.async {
                guard let self else { return }
                if let show = out.show { self.levels.heardShow(r.id, show) }
                if let why = out.refused {
                    self.state = why
                    self.rebuildMenu()
                }
            }
        }
    }

    /// The controls for what is shown: a video's, a document's pages, or just Stop.
    private func addShowing(_ kind: String, session s: CastSession, to m: NSMenu, receiver r: Receiver) {
        let state = s.state
        if s.waiting != nil {
            // The TV's screen did not come up: the show waits there for someone to open Luch.
            // A sentence a line: the menu does not wrap.
            for line in Plain.screenNotShown.components(separatedBy: ". ") {
                let note = NSMenuItem.label(line.hasSuffix(".") ? line : line + ".")
                note.toolTip = "Or by hand: " + Plain.screenAdb
                m.addItem(note)
            }
            m.addItem(.run("Stop Showing", symbol: "xmark.circle") { [weak self] in self?.send(["cmd": "stop_cast"], to: r) })
            return
        }
        switch kind {
        case "media":
            let title = state?.extra["title"]?.string.flatMap { $0.isEmpty ? nil : $0 } ?? "Video"
            let playing = state?.state == "playing"
            var line = title
            if let pos = state?.pos {
                line += " · " + Self.clock(pos)
                if let dur = state?.dur { line += " / " + Self.clock(dur) }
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
            let speed = NSMenuItem(title: "Speed", action: nil, keyEquivalent: "")
            let speeds = NSMenu()
            let now = state?.rate ?? 1
            for rate in [0.75, 1, 1.25, 1.5, 2] {
                let item = NSMenuItem.run(rate == 1 ? "Normal" : String(format: "%g×", rate)) { [weak self] in
                    self?.send(["cmd": "media_cmd", "media": ["do": "rate", "rate": rate]], to: r)
                }
                if abs(rate - now) < 0.01 { item.state = .on }
                speeds.addItem(item)
            }
            speed.submenu = speeds
            m.addItem(speed)
        case "doc":
            let p = s.pages
            m.addItem(.label(p.pages > 0 ? "Document · page \(p.page + 1) of \(p.pages)" : "Document"))
            m.addItem(.run("Previous Page", enabled: p.page > 0, symbol: "chevron.left") { [weak self] in
                self?.send(["cmd": "page", "what": "prev"], to: r)
            })
            m.addItem(.run("Next Page", enabled: p.page + 1 < p.pages, symbol: "chevron.right") { [weak self] in
                self?.send(["cmd": "page", "what": "next"], to: r)
            })
        case "photo":
            m.addItem(.label("Photos · left and right on the remote"))
        default:
            m.addItem(.label("Opened in the TV's own app"))
        }
        m.addItem(.run("Stop Showing", symbol: "xmark.circle") { [weak self] in self?.send(["cmd": "stop_cast"], to: r) })
    }

    /// Volume: a slider (sent when let go), a step either way and mute; the level the TV last said. The submenu is
    /// filled each time it opens: the levels asked for when the menu opens come after the menu was built.
    private func volumeItem(_ r: Receiver) -> NSMenuItem {
        let parent = NSMenuItem(title: "Volume", action: nil, keyEquivalent: "")
        parent.image = NSImage(systemSymbolName: "speaker.wave.2", accessibilityDescription: nil)
        let menu = NSMenu()
        let filler = MenuFiller { [weak self, weak parent] menu in
            guard let self, let parent else { return }
            self.fillVolume(menu, parent: parent, r)
        }
        menu.delegate = filler
        parent.representedObject = filler
        fillVolume(menu, parent: parent, r)
        parent.submenu = menu
        return parent
    }

    private func fillVolume(_ menu: NSMenu, parent: NSMenuItem, _ r: Receiver) {
        menu.removeAllItems()
        let (level, muted) = TVLevels.menuVolume(session: caster.existing(r.id)?.currentVolume, known: levels.known[r.id])
        parent.title = LevelsBoard.volumeTitle(level: level, muted: muted)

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
        let mute = NSMenuItem.run(muted ? "Unmute" : "Mute", symbol: muted ? "speaker.wave.2" : "speaker.slash") { [weak self] in
            self?.send(["cmd": "volume", "what": muted ? "unmute" : "mute"], to: r)
        }
        menu.addItem(mute)
        if level == nil {
            menu.addItem(.separator())
            menu.addItem(.label("The level shows once the TV has been talked to"))
        }
    }

    /// Off the main thread (it waits for the TV); a refusal is shown, not swallowed.
    func send(_ request: [String: Any], to r: Receiver) {
        // A retry after pairing sends the same request again: it is handed over (a dictionary is not Sendable).
        let asked = Handoff<[String: Any]>()
        // A way picked by hand in "Other ways…" goes with every cast to this row.
        asked.set(WayPicks.shared.apply(request, row: r.id,
                                        group: caster.tvs.groups(luch: Caster.entries(receivers))
                                            .first { $0.contains { $0.id == r.id } }))
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self, let request = asked.value else { return }
            let response = self.caster.run(request, on: r)
            let error = response["error"] as? String
            DispatchQueue.main.async {
                if let error, error.contains("asks for pairing") {
                    // The window for the code comes with the pairing; this is done again once paired.
                    self.pairPrompt.after(r.id) {
                        if let request = asked.value { self.send(request, to: r) }
                    }
                } else if let error, let words = Plain.problem(error) {
                    let alert = NSAlert()
                    alert.messageText = r.name
                    alert.informativeText = words
                    NSApp.activate(ignoringOtherApps: true)
                    alert.runModal()
                }
                self.rebuildMenu()
            }
        }
    }

    /// `types`: the kinds of file the TV plays (TVOffer); empty: any (a Luch receiver shows documents too).
    func chooseFiles(for r: Receiver, types: [UTType] = []) {
        let panel = NSOpenPanel()
        if !types.isEmpty { panel.allowedContentTypes = types }
        panel.title = "Show on \(r.name)"
        panel.prompt = "Show"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        send(["cmd": "cast", "items": panel.urls.map(\.path)], to: r)
    }

    /// An http(s) link on the clipboard, if that is what is there.
    static func clipboardLink() -> String? {
        guard let text = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.contains(" "), !text.contains("\n"),
              let u = URL(string: text), ["http", "https"].contains(u.scheme?.lowercased() ?? ""), u.host != nil else {
            return nil
        }
        return text
    }

    static func clock(_ seconds: Double) -> String {
        let t = Int(seconds.rounded(.down))
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
            : String(format: "%d:%02d", t / 60, t % 60)
    }
}

extension AppDelegate: NSMenuDelegate {
    /// Built afresh just before it shows: the clipboard's link, the volume and what plays are as they are now.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === self.menu, !menuOpen else { return }
        pendingMenuRefresh = false
        rebuildMenu()
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        startFailed = false  // seen: the menu says what failed
        menuOpen = true
        // The TVs' volume and battery fill in as they answer; the menu does not wait for them.
        askLevels()
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        menuOpen = false
        // A notice (why it stopped, what went wrong) is read once, then the menu is back to the list.
        if engine == nil, !needsScreenRecording, state != "Idle" {
            state = "Idle"
            pendingMenuRefresh = true
        }
        if pendingMenuRefresh {
            pendingMenuRefresh = false
            rebuildMenu()
        }
    }
}

// MARK: - how the screen reaches a receiver

extension AppDelegate {
    /// A new way to show the screen takes effect at once when this TV is being mirrored to (sound only stays).
    /// `window`: that window alone instead of the screen.
    func switchScreen(_ mode: ScreenMode, on r: Receiver, window: CGWindowID? = nil) {
        guard let engine, currentReceiverID == r.id, engine.streaming, !engine.options.soundOnly else { return }
        state = "Switching \(r.name) to \(window == nil ? mode.short : "one window")…"
        rebuildMenu()
        let display = mode == .asIs && window == nil ? displayID(for: r) : nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try runBlocking {
                    try await engine.switchScreen(extend: mode == .extend, ultra: mode.ultra, window: window,
                                                  displayID: display)
                }
                let codec = engine.plan?.codec.label ?? ""
                let at = engine.ultraMode.map { " at its \($0)" } ?? ""
                DispatchQueue.main.async {
                    self?.state = (mode == .extend ? "\(r.name) is a second screen" : "Mirroring to \(r.name)\(at)") + " · \(codec)"
                    self?.rebuildMenu()
                }
            } catch {
                ShownFailure.report("session", "switching the screen failed: \(error.localizedDescription)")
                DispatchQueue.main.async {
                    self?.state = Plain.problem(error.localizedDescription).map { "\(r.name): \($0)" } ?? "Idle"
                    self?.rebuildMenu()
                }
                try? runBlocking { await engine.stop(reason: "switch failed") }
            }
        }
    }
}

/// The receiver menu's choice of how this Mac's screen is shown, kept per TV.
enum ScreenMode: String, CaseIterable {
    /// This Mac's screen as it is, scaled to the stream: nothing changes on the Mac.
    case asIs = "asis"
    /// The desktop drawn at one of the TV's own modes (this Mac's screen shows a copy with bars): nothing is scaled.
    case speed, quality, likeMac = "mac"
    /// A second screen of the TV's size beside this Mac's.
    case extend

    var ultra: UltraPriority? {
        switch self {
        case .speed: return .speed
        case .quality: return .quality
        case .likeMac: return .likeMac
        case .asIs, .extend: return nil
        }
    }

    var label: String {
        switch self {
        case .asIs: return "As It Is: This Mac's Screen, Scaled"
        case .speed: return "TV's Own Size · Smoothest (1080p at its fastest rate)"
        case .quality: return "TV's Own Size · Sharpest"
        case .likeMac: return "TV's Own Size · Closest to This Mac"
        case .extend: return "As a Second Screen"
        }
    }

    var short: String {
        switch self {
        case .asIs: return "As It Is"
        case .speed: return "TV's Size, Smoothest"
        case .quality: return "TV's Size, Sharpest"
        case .likeMac: return "TV's Size, Like This Mac"
        case .extend: return "Second Screen"
        }
    }

    var symbol: String {
        switch self {
        case .asIs: return "rectangle.on.rectangle"
        case .speed, .quality, .likeMac: return "bolt"
        case .extend: return "rectangle.split.2x1"
        }
    }
}

// MARK: - playing in step, sound modes, the latency lab (Together.swift)

extension AppDelegate {
    fileprivate func wireTogether() {
        together.hooks.receivers = { [weak self] in self?.receivers ?? [] }
        together.hooks.mirroring = { [weak self] in
            guard let self, let engine, let id = currentReceiverID else { return nil }
            let mode = engine.options.soundOnly ? "audio" : Preferences.shared.screenMode(for: id).rawValue
            return (id, engine, mode)
        }
        together.hooks.stopMirror = { [weak self] in self?.stopMirror() }
        together.hooks.options = {
            var o = MirrorOptions()
            o.bitrate = Preferences.shared.bitrate
            o.audioBitrate = Preferences.shared.audioBitrate
            o.audio = Preferences.shared.audio
            o.display = Preferences.shared.display
            o.codec = CodecChoice(rawValue: Preferences.shared.codec) ?? .auto
            o.sizeMode = SizeMode(rawValue: Preferences.shared.sizeMode) ?? .fit
            o.preset = QualityPreset.parse(Preferences.shared.preset) ?? .balanced
            o.warmth = Preferences.shared.warmth
            o.watchDevice = Preferences.shared.watchDevice
            // A test instance (LUCH_HOME) with LUCH_SYNTHETIC=1 plays groups from test frames and silence, without
            // capture: for a locked screen or a machine with no display.
            o.synthetic = Home.isolated && ProcessInfo.processInfo.environment["LUCH_SYNTHETIC"] == "1"
            return o
        }
        together.hooks.restart = { [weak self] _ in self?.restartIfStreaming() }
        together.hooks.changed = { [weak self] in self?.rebuildMenu() }
        together.hooks.screenRecording = { [weak self] why in self?.noteScreenRecording(why) }
        together.hooks.show = { [weak self] id, show in
            if let show { self?.levels.setShow(id, show) } else { self?.levels.forgetShow(id) }
        }
    }
}

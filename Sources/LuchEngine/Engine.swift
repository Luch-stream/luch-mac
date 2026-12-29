// One mirroring session: control handshake, capture, video + audio pipes, keepalive, stats.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import CoreGraphics
import CoreMedia
import Darwin
import Foundation
import LuchMedia
import LuchNet
import LuchProto

public enum CodecChoice: String, CaseIterable {
    case auto, h264, hevc
}

/// A quality preset bundles the stream height (and, later, bitrate and fps) under one name.
/// The size mode picks the aspect ratio; the preset picks how many pixels that aspect gets.
public enum QualityPreset: String, CaseIterable {
    /// Whatever the client itself reports as its render size.
    case auto, low, balanced, high, max

    public var height: Int {
        switch self {
        case .auto: return 1080
        case .low: return 720
        case .balanced: return 1080
        case .high: return 1440
        case .max: return 2160
        }
    }

    /// Shown in the menu and in the plan line.
    public var label: String {
        switch self {
        case .auto: return "Auto · client's screen"
        case .low: return "Low · 720p"
        case .balanced: return "Balanced · 1080p"
        case .high: return "High · 2K"
        case .max: return "Max · 4K"
        }
    }

    public var short: String {
        switch self {
        case .auto: return "auto"
        case .low: return "720p"
        case .balanced: return "1080p"
        case .high: return "2k"
        case .max: return "4k"
        }
    }

    /// Accepts "low", "balanced", "high", "max" and the plain resolution names.
    public static func parse(_ text: String) -> QualityPreset? {
        let key = text.lowercased()
        for preset in allCases where preset.rawValue == key || preset.short == key { return preset }
        if key == "1440p" { return .high }
        if key == "2160p" { return .max }
        return nil
    }
}

/// Whose geometry wins when the client's screen differs from the Mac's.
public enum SizeMode: String, CaseIterable {
    /// The Mac's own panel: the client fits it with bars.
    case source
    /// The client's screen: the Mac crops to its aspect, the picture fills it.
    case client
    /// The Mac's aspect scaled into the client's pixels: no distortion, no wasted pixels.
    case fit
    /// Half-way between the two aspects: less cropping than `client`, fewer bars than `source`.
    case average
}

/// "Auto" bitrates, from the stream itself: bits per pixel for video (screen content, not camera), a per-channel
/// figure for Opus.
public enum AutoBitrate {
    /// 20 Mbit/s at 1080p60, as the Linux sender's default, growing with the square root of the pixel count (4K gets
    /// twice the 1080p rate, not four times); H.264 needs about a quarter more for the same picture, a lower frame
    /// rate proportionally less. Between 3 and 60 Mbit/s, in whole Mbit/s.
    public static func videoKbps(width: Int, height: Int, fps: Int, codec: VideoCodec) -> Int {
        let pixels = Double(width * height) / (1920.0 * 1080.0)
        let codecFactor = codec == .hevc ? 1.0 : 1.25
        let kbps = 20_000.0 * pixels.squareRoot() * codecFactor * Double(max(1, fps)) / 60.0
        return Int((min(60_000.0, max(3_000.0, kbps)) / 1000).rounded() * 1000)
    }

    /// 48 kbit/s a channel is transparent for desktop sound; 10 ms frames or shorter cost a little more.
    public static func audioBps(channels: Int, frameMs: Int) -> Int {
        Int(48_000.0 * Double(max(1, channels)) * (frameMs <= 10 ? 1.15 : 1.0))
    }
}

public struct MirrorOptions {
    public var width = Proto.width
    public var height = Proto.height
    public var fps = Proto.fps
    /// The rate the person chose, when a policy lowered `fps` behind it (HeatPolicy): the TV's real mode
    /// (`hw.display.output`) is judged at this one, so a lower rate never makes the picture bigger. nil: `fps`.
    public var chosenFps: Int?
    /// This Mac's screen in pixels, for a test or the parity runner; nil: the main screen's. A picture aimed at the TV's
    /// real mode never has more pixels than this (PROTOCOL.md 5).
    public var ownScreen: (width: Int, height: Int)?
    /// kbit/s; 0 = automatic (AutoBitrate), from the plan's size, rate and codec.
    public var bitrate = Proto.videoKbps
    /// Opus bit/s; 0 = automatic. 128 kbit/s stereo is transparent; 64 is fine on TV speakers and leaves more room
    /// on a busy Wi-Fi link.
    public var audioBitrate = Proto.audioBps
    public var display: Int?
    public var audio = true
    // 20 ms measured best on a real Android receiver: 5 ms and 10 ms crackled because the
    // receiver's AudioTrack buffer (~4 frames) underruns on Wi-Fi jitter.
    public var audioFrameMs = 20
    /// How the sound goes with the picture (PROTOCOL.md 4, "Audio modes"); `audio` false still means none at all.
    public var audioMode = AudioMode.auto
    /// The person's sound format (Opus or PCM); Auto follows the receiver's own order.
    public var soundFormat = SoundFormat.auto
    public var codec: CodecChoice = .auto
    public var fit: FitMode = .crop
    public var profile: VideoProfile?
    public var weights = CodecWeights()
    public var sizeMode: SizeMode = .fit
    public var preset: QualityPreset = .auto
    /// `--size WxH` on the command line overrides the quality preset.
    public var explicitSize = false
    /// 0 = untouched, 1 = strong night mode.
    public var warmth: Double = 0
    public var seconds: Double = 0
    public var synthetic = false
    /// The test switch that makes encoders refuse or break (LUCH_ENCODER, EncoderFault): the ladder without a bad GPU.
    public var encoderFault = EncoderFault.fromEnvironment
    /// The colour a show goes in whatever the screen and the TV say (tests: no HDR screen or TV here); nil: chosen.
    public var colorForTests: StreamColor?
    /// With `synthetic`: a steady sine of this many Hz as the sound (picture and sound both, or sound only), for a
    /// test that records what the receiver plays; nil sends silence in sound only and no sound with a picture.
    public var toneHz: Double?
    /// Copies of earlier frames in each sound packet when the receiver reads them; off to measure without them.
    public var audioCopies = true
    /// The receiver as a speaker (PROTOCOL.md 4d): the Mac's sound and no picture.
    public var soundOnly = false
    /// Ask the receiver's decoder to run flat out (an experiment of the receiver's; off: it made a MediaTek TV slower).
    public var operatingRate = false
    /// HDR when this Mac's screen, the codec, the TV's decoder and its screen all take it (StreamColor.choose); off:
    /// always SDR. Off until checked on a real HDR TV.
    public var hdr = false
    /// "Watch the TV's Heat": the receiver's heat badge, and the TV's battery and heat in the menu and
    /// the log's hints (PROTOCOL.md 5). Off by default: the numbers still come, nothing is said about them.
    public var watchDevice = false
    /// A screen of its own for the TV, beside this Mac's (a virtual display), instead of a copy of this one.
    public var extend = false
    /// Ultra-low latency: the desktop drawn at exactly one of the TV's own modes (UltraMode), chosen by this.
    public var ultra: UltraPriority?
    /// One window alone (`mirror window`), fitted into the TV's shape.
    public var window: CGWindowID?
    /// One of this Mac's displays (`mirror monitor`); nil: the main one, or `display`.
    public var displayID: CGDirectDisplayID?
    /// Tell the receiver what this Mac plays (`now_playing`), whatever the session shows.
    public var nowPlaying = true
    public init() {}

    /// The video bitrate for this plan: the chosen one, or the automatic one when it is 0.
    public func videoKbps(_ plan: CodecPlan) -> Int {
        let kbps = bitrate > 0 ? bitrate
            : AutoBitrate.videoKbps(width: plan.width, height: plan.height, fps: plan.fps, codec: plan.codec)
        if bitrate <= 0 { log("video: automatic bitrate \(kbps) kbit/s") }
        return kbps
    }

    /// The Opus bitrate: the chosen one, or the automatic one when it is 0.
    public var audioBps: Int {
        audioBitrate > 0 ? audioBitrate : AutoBitrate.audioBps(channels: 2, frameMs: audioFrameMs)
    }
}

public struct SessionStats: Sendable {
    public var fps: Double
    public var mbps: Double
    public var hostMs: Double
    public var rttMs: Double
    public var decodeMs: Double?
    public var audioPackets: UInt64
    public var estMs: Double
    /// Optional device state the receiver sends only when it changes (battery, charging, thermal).
    public var battery: Int?
    public var charging: Bool?
    public var thermal: String?
    /// 0 = cool, 1 = severe throttling; hot from `Proto.hotHeadroom` (PROTOCOL.md 5).
    public var thermalHeadroom: Double?
}

public enum EngineError: Error, LocalizedError {
    case noWelcome
    case noReady
    case socket
    case encoder
    case noSoundOnly
    case noVirtualScreen
    case refused(String)

    public var errorDescription: String? {
        switch self {
        case .noWelcome: return "receiver did not answer hello"
        case .noReady: return "receiver did not answer start"
        case .socket: return "cannot open the media socket"
        case .encoder: return "cannot create the video encoder"
        case .noSoundOnly: return "this receiver cannot play sound only"
        case .noVirtualScreen: return "macOS made no second screen for the TV"
        case let .refused(why): return why
        }
    }
}

/// macOS shows its own dialog here; there is no custom UI and no "open Settings for me" shortcut.
public func ensureScreenRecording(wait: Bool) -> Bool {
    if CGPreflightScreenCaptureAccess() { return true }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.finishLaunching()
    RunLoop.current.run(until: Date().addingTimeInterval(0.3))
    if CGRequestScreenCaptureAccess() { return true }
    guard wait else { return false }
    log("waiting for the system Screen Recording dialog (up to 180 s)…")
    let deadline = Date().addingTimeInterval(180)
    while Date() < deadline {
        if CGPreflightScreenCaptureAccess() {
            log("screen recording: granted")
            return true
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
    }
    return false
}

final class Flag {
    private var value = false
    private let lock = NSLock()
    func set() { lock.lock(); value = true; lock.unlock() }
    func take() -> Bool { lock.lock(); defer { lock.unlock() }; let v = value; value = false; return v }
}

/// `@unchecked Sendable`: a session object used from several queues — capture callbacks, the
/// control channel, timers. The state that crosses those queues is either locked or confined to one
/// queue; an actor would put `await` into the per-frame path, which the plan forbids.
public final class Engine: @unchecked Sendable {
    public private(set) var options: MirrorOptions
    /// CLI exits the process on stop; the menu-bar app will keep running instead.
    public var terminateOnStop = false
    /// Set by `run()` only: the engine then owns the main run loop and may stop it.
    public var ownsRunLoop = false
    /// Set by `stop` when `run()` owns the run loop: its loop ends.
    private var runLoopDone = false
    public private(set) var streaming = false
    public private(set) var lastStats: SessionStats?
    public private(set) var plan: CodecPlan?
    /// The colour the picture goes in (start.video.color), chosen with the plan.
    public private(set) var color: StreamColor = .sdr
    /// True when the client said it runs on its own battery and the person watches it; drives the menu's suggestion.
    public private(set) var deviceOnBattery = false
    /// Colour temperature of the outgoing picture; can be changed while streaming.
    /// 0 = untouched, 1 = strong night mode.
    public var warmth: Double = 0
    public var onStats: ((SessionStats) -> Void)?
    /// The TV's volume and battery as the session hears them (PROTOCOL.md 4e): the welcome's, then every `volume`,
    /// `device` and `stats` that moves them. Called on the session's task.
    public var onLevels: ((TVLevels) -> Void)?
    private let levelsLock = NSLock()
    private var levelsNow = TVLevels()
    /// The TV's levels as last heard in this session.
    public var levels: TVLevels { locked(levelsLock) { levelsNow } }
    /// What the TV shows as the session hears it (PROTOCOL.md 4o): the welcome's show, then every show_state.
    /// Called on the session's task.
    public var onShow: ((TVShowing) -> Void)?
    private var showNow = TVShowing()
    /// The session ended on its own (receiver bye, capture error, socket loss).
    public var onStopped: ((String) -> Void)?
    public private(set) var receiver: Receiver?
    /// A link on this Mac for the cover in `file` that `receiver` may fetch (the app's file server), or nil.
    public var shareArt: ((_ file: URL, _ receiver: String, _ me: String) -> String?)?
    /// The receiver's input may drive this Mac once the person allows it (PROTOCOL.md 4i); nil: never asked.
    public var input: InputControl?

    private var control: AsyncControlChannel?
    /// The channel's events, one task for the session.
    private var events: Task<Void, Never>?
    private(set) var videoTx: UdpSender?
    private var audioTx: UdpSender?
    private var encoder: VideoEncoder?
    /// The encoder's rung of the show's ladder (EncoderLadder), the ladder's climb, and the rungs that refused or
    /// broke in this session, which it does not try again.
    private var rung: EncoderRung?
    private var climb = EncoderClimb([])
    private var failedRungs = Set<EncoderRung>()
    /// What the colour is chosen from for each rung's codec: the screen's HDR transfers and the 10-bit encoders.
    private var colorScreen: [String] = []
    private var colorTenBit: [String] = []
    /// An HDR show's encoder broke and no other rung carries HDR: every later show of this run goes in SDR, as the
    /// words that ended it say.
    private static let hdrLock = NSLock()
    nonisolated(unsafe) private static var hdrBroke = false
    static var hdrBrokeInThisRun: Bool {
        get { hdrLock.withLock { hdrBroke } }
        set { hdrLock.withLock { hdrBroke = newValue } }
    }
    /// The media key of the connection's last `ready`: a later start must bring another, as its frame numbers, and
    /// so its nonces, start again from 0 (PROTOCOL.md 4, "A later start").
    private var mediaKey: [UInt8]?
    /// Each new picture sender, before its first frame (the tests' look at the wire).
    var onVideoSender: ((UdpSender) -> Void)?
    /// The last start sent: a step to another codec sends it again with that codec.
    private var lastStart: StartPayload?
    /// One step down the ladder at a time: a broken encoder may say so from several frames at once.
    private let stepLock = NSLock()
    private var stepping = false
    private(set) var audio: OpusAudio?
    private var capture: ScreenCapture?
    private var statsTimer: DispatchSourceTimer?
    private var keepaliveTimer: DispatchSourceTimer?
    private var syntheticTimer: DispatchSourceTimer?
    private var syntheticSound: DispatchSourceTimer?
    private var running = false
    private var stopping = false

    private let wantIDR = Flag()
    /// What the capture shows now (sender_stats `capture`, PROTOCOL.md 4) and the encoder's first-frame deadline
    /// (FirstFrame), for the encoder named; the last captured frame (warmed as it went), given again to a new encoder
    /// after a step down and as a nudge, with the pts last given to an encoder, which one given again goes after.
    private let firstLock = NSLock()
    private var shows = CaptureShows.screen
    private var firstFrame: (encoder: ObjectIdentifier, deadline: FirstFrame)?
    private var lastCaptured: CVPixelBuffer?
    private var lastCapturedAt = ProcessInfo.processInfo.systemUptime
    private var lastFedPTS: CMTime?
    /// The one shared window went off this Mac's screen (true) or came back (false): its person is told, the TV gets
    /// the sound alone. Called on the stats timer's task.
    public var onWindowHidden: ((Bool) -> Void)?
    private let needHead = Flag()
    private var lastAU: (data: Data, flags: PacketFlags, hostLat: UInt16)?
    private var lastSentAt = Date.distantPast
    private var basePTS: CMTime?
    private var receiverStats = StatsPayload()
    /// Device fields are event-driven on the receiver: they arrive only when something changes.
    private var deviceBattery: Int?
    private var deviceCharging: Bool?
    private var deviceThermal: String?
    private var deviceHeadroom: Double?
    private var lastFrames: UInt64 = 0
    private var lastBytes: UInt64 = 0
    private var lastLatency: UInt64 = 0
    private var audioFrames: UInt64 = 0
    private var watcher: NowPlayingWatcher?
    private var virtualScreen: VirtualScreen?
    /// The receiver's welcome, kept for a change of screen within the session.
    private var caps: ReceiverCaps?
    private var displayMirror: DisplayMirror?
    /// The TV's mode the ultra-low latency session draws at.
    public private(set) var ultraMode: DisplayMode?
    private var artLink: (path: String, link: String?)?
    /// How the receiver last said its picture stands (a phone turned upright: true), and how the screen of its own
    /// (ultra-low latency, extended) was made; under `turnLock`. A TV never says, and stays on its side.
    private var upright = false
    private var madeUpright = false
    private var turnGeneration = 0
    private let turnLock = NSLock()
    private let turnQueue = DispatchQueue(label: "luch.turn")

    public init(options: MirrorOptions) {
        self.options = options
    }

    deinit { stopTimers() }

    // MARK: - lifecycle

    public func start(receiver r: Receiver) async throws {
        self.receiver = r
        warmth = options.warmth
        let identity = senderIdentity()
        // TLS and pairing when the receiver offers them (Connector); fails with "asks for pairing" while a code waits.
        // "show": the TV pushes what it shows (PROTOCOL.md 4o) only to a connection that asks.
        let want = ["mirror", "reports", "show"] + (input == nil ? [] : [InputControl.want])
        let connection = try await Connector.shared.open(r, hello: HelloPayload(app: Proto.app, id: identity.id,
                                                                              name: identity.name,
                                                                              v: Int(Proto.version), want: want))
        let ctl = connection.channel
        control = ctl
        // The media goes where the control connection was made (of all its addresses, the first that answered).
        let r = connection.receiver
        self.receiver = r
        // The session's events: one task for the channel, started before anything else is sent on it.
        let stream = await ctl.eventStream()
        events = Task { [weak self] in
            for await event in stream { await self?.handle(event) }
        }
        guard case let .welcome(welcome) = connection.welcome else { throw EngineError.noWelcome }
        guard let caps = ReceiverCaps(welcome: connection.welcome) else { throw EngineError.noWelcome }
        log(caps.describe())
        input?.welcome(welcome, name: caps.name)
        noteLevels { $0.apply(welcome: connection.welcome.dictionary.jsonObject) }
        noteShow { $0.apply(welcome: connection.welcome.dictionary.jsonObject) }
        self.caps = caps
        failedRungs = []
        lastStart = nil
        mediaKey = nil
        if options.soundOnly {
            try await startSound(ctl, caps: caps, receiver: r)
            return
        }
        try await begin(ctl, caps: caps, receiver: r)
    }

    /// Changes how this Mac's screen is shown (as it is, at the TV's mode, or extended) while the session runs:
    /// a new start on the same connection, which the receiver takes as the same sender's, so nobody is asked to
    /// Allow again and the TV keeps its screen up.
    public func switchScreen(extend: Bool, ultra: UltraPriority?, window: CGWindowID? = nil,
                             displayID: CGDirectDisplayID? = nil) async throws {
        guard running, !stopping, !options.soundOnly, let ctl = control, let caps, let r = receiver else {
            throw EngineError.noReady
        }
        log("switching the screen: \(ultra.map { "at the TV's mode, " + $0.rawValue } ?? (extend ? "extended" : window != nil ? "one window" : "as it is"))")
        await tearDownMedia()
        options.extend = extend
        options.ultra = ultra
        options.window = window
        options.displayID = displayID
        // Stopped meanwhile (the menu, while a turned phone's screen was being made again): nothing more is made,
        // and what was is taken down, this Mac's screen back to its own.
        guard !stopping else { return }
        do {
            try await begin(ctl, caps: caps, receiver: r)
        } catch {
            if stopping { await tearDownMedia() }
            throw error
        }
        if stopping { await tearDownMedia() }
    }

    /// Everything of one picture's pipeline, the connection left open.
    private func tearDownMedia() async {
        input?.ended()
        stopTimers()
        watcher?.stop()
        watcher = nil
        await capture?.stop()
        self.capture = nil
        encoder = nil
        rung = nil
        videoTx = nil
        audioTx = nil
        audio = nil
        lastAU = nil
        firstLock.withLock {
            firstFrame = nil
            lastCaptured = nil
            lastFedPTS = nil
            shows = .screen
        }
        basePTS = nil
        lastFrames = 0
        lastBytes = 0
        lastLatency = 0
        displayMirror = nil
        virtualScreen = nil
        ultraMode = nil
    }

    /// The picture: the plan, the screen to capture, the start, then capture, encoder and sockets.
    private func begin(_ ctl: AsyncControlChannel, caps: ReceiverCaps, receiver r: Receiver) async throws {
        var planned = options
        // A screen of the TV's own takes the TV's shape: nothing to crop or fit. A window is fitted into it.
        if planned.extend || planned.window != nil { planned.sizeMode = .client }
        let standing = locked(turnLock) { () -> Bool in
            madeUpright = upright
            return upright
        }
        // A phone's or tablet's screen of its own is made for its density, whatever the priority: the panel's modes
        // would give a desktop at a third of the size of the phone's own apps.
        let handheld = options.extend || options.ultra != nil ? UltraMode.handheld(caps: caps, portrait: standing) : nil
        if let m = handheld {
            if options.ultra != nil { ultraMode = m }
            planned.width = m.width
            planned.height = m.height
            planned.fps = m.hz
            planned.explicitSize = true
            planned.sizeMode = .client
            log("a screen for \(caps.deviceType) at its density \(caps.density): \(m), \(m.width / 2)x\(m.height / 2) points")
        } else if let priority = options.ultra {
            let panel = CGDisplayCopyDisplayMode(CGMainDisplayID())?.pixelWidth ?? 1920
            guard let m = UltraMode.choose(priority, caps: caps, macPixelWidth: panel, portrait: standing) else {
                throw EngineError.noVirtualScreen
            }
            ultraMode = m
            planned.width = m.width
            planned.height = m.height
            planned.fps = m.hz
            planned.explicitSize = true
            planned.sizeMode = .client
            log("ultra-low latency (\(priority.rawValue)): the desktop at the TV's \(m)")
        }
        var plan = CodecPlanner.plan(caps: caps, receiverID: r.id, options: planned)
        if handheld == nil, options.extend, options.window == nil, standing, plan.width > plan.height {
            // The planner takes the client's shape on its side; a phone held upright gets its screen upright.
            (plan.width, plan.height) = (plan.height, plan.width)
            plan.reason += ", upright"
        }
        deviceOnBattery = options.watchDevice && caps.onBattery
        log("plan: \(plan.codec.label) \(plan.width)x\(plan.height)@\(plan.fps) audio=\(plan.audio) — \(plan.reason)")
        // The encoder before the start: one that will not open is passed over, and the start names the codec of the
        // one that did.
        let (w, h) = (plan.width, plan.height)
        let ladder = EncoderLadder.build(first: plan.codec, chosen: options.codec != .auto,
                                         shows: { caps.canDecode($0) && CodecPlanner.macSupports($0, width: w, height: h) },
                                         hardware: { VideoEncoder.hasHardwareEncoder($0.cmType) })
        climb = EncoderClimb(ladder, skipping: failedRungs)
        // Every rung failed before in this session: all of them again (it may have been the moment's).
        if climb.rung == nil { climb = EncoderClimb(ladder) }
        log("encoders: " + climb.rungs.map(\.description).joined(separator: ", "))
        // The colour goes with the codec, so each rung is opened in its own. The 10-bit encoder is probed (a
        // session opened) only for a screen that could go in HDR.
        colorScreen = hdrScreen()
        colorTenBit = !colorScreen.isEmpty && VideoEncoder.supportsTenBit(.hevc) ? [VideoCodec.hevc.rawValue] : []
        let (rung, encoder, choice) = try openRung(plan).get()
        if rung.codec != plan.codec {
            plan.codec = rung.codec
            plan.reason += ", \(rung.codec.label) as the encoder of the pick would not open"
        }
        color = encoder.color
        log("color: \(color) — \(choice.why)\(choice.toneMap ? ", this screen's HDR brought down to SDR" : "")")
        if color.isHDR, warmth > 0.01 {
            log("warmth: not applied to the HDR picture (it works on 8-bit frames)")
        }
        self.plan = plan
        if options.extend || options.ultra != nil {
            // This Mac's own screen, taken before the TV's appears: macOS may make the new one the main display
            // (it keeps each TV's screen arrangement by its serial), and the main display would then be the TV's.
            let ownScreen = CGMainDisplayID()
            guard let v = VirtualScreen(name: caps.name, width: plan.width, height: plan.height, fps: plan.fps,
                                        serial: VirtualScreen.serial(for: r.id), hiDPI: handheld != nil ? true : nil) else {
                throw EngineError.noVirtualScreen
            }
            virtualScreen = v
            if options.ultra == nil {
                // Shown, and at its own mode: macOS may bring back the one this serial last had (an iPad's at 1x),
                // and a mode changed under a running capture would put the picture in a corner.
                _ = v.waitUntilShown(timeout: 4)
            } else {
                // This Mac's screen shows a copy of the TV's: macOS draws the desktop once, at the TV's mode.
                guard v.waitUntilShown(timeout: 60), ownScreen != v.displayID,
                      let m = DisplayMirror(ownScreen, of: v.displayID) else {
                    virtualScreen = nil
                    throw EngineError.noVirtualScreen
                }
                displayMirror = m
            }
            if stopping {
                displayMirror = nil
                virtualScreen = nil
                throw EngineError.noReady
            }
        }

        // No "operating_rate": on a Horizon 20 Pro (MediaTek) it made the picture ~100 ms later than luchd's,
        // which does not send it (measured with the latency lab: 10-11 refreshes against 4).
        var video = StartVideoPayload(codec: plan.codec.rawValue, width: plan.width, height: plan.height,
                                      fps: plan.fps, operating_rate: options.operatingRate ? true : nil)
        color.put(in: &video)
        var audioBlock: StartAudioPayload?
        // Raw PCM for a receiver without an Opus decoder or by the person's choice, in frames of at most 5 ms (one
        // datagram each).
        let codec = soundCodec(caps)
        let pcm = codec == OpusAudio.pcmCodec
        let frameMs = pcm ? min(options.audioFrameMs, 5) : options.audioFrameMs
        if plan.audio, let audio = options.audioMode.startBlock(limits: caps.limits, frameMs: frameMs,
                                                                codec: codec ?? OpusAudio.opusCodec) {
            audioBlock = audio
        }
        let start = StartMessage.make(video: video, audio: audioBlock, watchDevice: options.watchDevice)
        // A screen made again (switched, or a phone turned) is a start again on the same connection.
        if lastStart != nil { log("start again with \(plan.codec.rawValue) \(plan.width)x\(plan.height): new size") }
        let ready = try await startWhenAllowed(ctl, .start(start))
        lastStart = start
        let (vtx, atx) = try openSockets(ready, r, audio: start.audio != nil)
        videoTx = vtx
        audioTx = atx
        self.rung = rung
        self.encoder = encoder
        wireVideo(encoder)

        if let audioTx {
            audio = OpusAudio(bitrate: options.audioBps, frameMs: options.audioFrameMs, pcm: pcm)
            redundancy(audioTx, caps: caps)
            wireAudio()
        }

        running = true
        streaming = true
        try await startMedia()
        startInput(vtx, ready, ctl)
        startTimers()
        watchNowPlaying()
        log("streaming; Ctrl-C to stop")
    }

    /// The transfers the screen shown is captured in for HDR (StreamColor.choose's `screen`): only with HDR asked for,
    /// a real capture of one of this Mac's own screens (the main one or `displayID`), not the TV's virtual screen, a
    /// window or test frames.
    private func hdrScreen() -> [String] {
        // Asked before the TV's own screen is made (extended, ultra-low latency), which is never HDR.
        guard options.hdr, !options.synthetic, !options.soundOnly, !options.extend, options.ultra == nil,
              options.window == nil,
              options.display == nil || options.displayID != nil else { return [] }
        return ScreenCapture.hdrTransfers(displayID: options.displayID)
    }

    /// The colour of a show in `codec`: SDR for the rest of the run once an HDR show's encoder broke, a test's own,
    /// else by the one rule (StreamColor.choose).
    private func colorChoice(_ codec: VideoCodec) -> ColorChoice {
        if Self.hdrBrokeInThisRun, options.colorForTests != nil || !colorScreen.isEmpty {
            return ColorChoice(color: .sdr, toneMap: !colorScreen.isEmpty,
                               why: "an HDR show's encoder broke earlier: SDR until Luch is started again")
        }
        if let c = options.colorForTests { return ColorChoice(color: c, toneMap: false, why: "set by a test") }
        return StreamColor.choose(caps: caps, codec: codec.rawValue, screen: colorScreen, tenBit: colorTenBit)
    }

    /// The sound's format for this receiver: the person's choice when it plays it, else its own best (said in the
    /// log); nil when it plays nothing this Mac sends.
    private func soundCodec(_ caps: ReceiverCaps) -> String? {
        let codec = caps.audioCodec(options.soundFormat)
        if let chosen = options.soundFormat.codec, chosen != codec {
            log("audio: \(caps.name) does not play \(chosen), sending \(codec ?? "no sound")")
        }
        return codec
    }

    /// Opens the first rung of the climb that opens, each that does not said and passed over for the session; the
    /// words of every failure when none does. Each rung in the colour chosen for its codec, or in `keeping`: a step
    /// in the middle of a show keeps the colour the capture already gives.
    private func openRung(_ plan: CodecPlan, keeping: StreamColor? = nil)
        -> Result<(EncoderRung, VideoEncoder, ColorChoice), EngineError> {
        while let r = climb.rung {
            var p = plan
            p.codec = r.codec
            let choice = keeping.map { ColorChoice(color: $0, toneMap: false, why: "kept from the show") }
                ?? colorChoice(r.codec)
            if let e = VideoEncoder(codec: r.codec, width: p.width, height: p.height, fps: p.fps,
                                    kbps: options.videoKbps(p), profile: options.profile, modes: [r.mode],
                                    color: choice.color, fault: options.encoderFault) {
                return .success((r, e, choice))
            }
            failedRungs.insert(r)
            let step = climb.failed("did not open")
            log(EncoderClimb.failureLine(r, "did not open", midShow: false, next: climb.rung))
            if case let .end(words) = step { return .failure(.refused(words)) }
        }
        return .failure(.refused(climb.endWords))
    }

    /// Why an HDR show ended when its encoder broke and the next rung could not carry HDR.
    static func hdrBrokeWords(_ was: EncoderRung, _ why: String) -> String {
        "the HDR picture's encoder \(was) broke (\(why)) and only HEVC carries HDR: start again, it goes in SDR"
    }

    /// A later start's `ready` must bring a media key of its own: its frames are numbered from 0 again, and the same
    /// numbers under the same key would be the same nonces (PROTOCOL.md 4). A receiver that repeats it is refused.
    static func checkFreshKey(_ key: [UInt8]?, after last: [UInt8]?) throws {
        if let key, key == last {
            throw EngineError.refused("the receiver gave the same media key for a later start (it must give a new one)")
        }
    }

    /// The media sockets of a `ready`: the picture's, and the sound's when the start had sound and the receiver gave
    /// it a port.
    private func openSockets(_ ready: ReadyPayload, _ r: Receiver, audio: Bool) throws -> (UdpSender, UdpSender?) {
        guard let videoPort = ready.video_port.map({ UInt16(truncatingIfNeeded: $0) }), videoPort > 0 else {
            throw EngineError.noReady
        }
        log("ready: video port \(videoPort), audio port \(ready.audio_port ?? 0)")
        // Over TLS the receiver gives this session's media key: every frame is sealed with it (PROTOCOL.md 4).
        let key = try MediaSeal.key(ready: ready)
        try Self.checkFreshKey(key, after: mediaKey)
        mediaKey = key
        let seal = key.flatMap { MediaSeal(key: $0) }
        guard let vtx = UdpSender.open(kind: .video, ip: r.address, port: videoPort,
                                       interfaceIndex: r.interfaceIndex, dscp: 40, seal: seal,
                                       from: control?.localAddress) else {
            throw EngineError.socket
        }
        onVideoSender?(vtx)
        var atx: UdpSender?
        if audio, let audioPort = ready.audio_port.map({ UInt16(truncatingIfNeeded: $0) }), audioPort > 0 {
            atx = UdpSender.open(kind: .audio, ip: r.address, port: audioPort,
                                 interfaceIndex: r.interfaceIndex, dscp: 48, seal: seal, from: control?.localAddress)
        } else if audio {
            log("audio: receiver gave no audio port, continuing without sound")
        }
        return (vtx, atx)
    }

    /// The receiver's input over the picture's socket (PROTOCOL.md 4i), with the key of its `ready`.
    private func startInput(_ vtx: UdpSender, _ ready: ReadyPayload, _ ctl: AsyncControlChannel) {
        let frame = CGSize(width: plan?.width ?? options.width, height: plan?.height ?? options.height)
        input?.started(video: vtx, geometry: { [weak self] in InputGeometry.of(self?.capture?.shown, frame: frame) },
                       key: try? MediaSeal.key(ready: ready), send: { message in Task { await ctl.send(message) } })
    }

    /// The encoder in use refused at its first frames or broke in the middle of the show (EncoderHealth): the show
    /// goes on with the next rung of its ladder. Another codec is a new start on the same connection, whose ready
    /// brings new sockets and key; the same codec only a keyframe. No rung left: the show ends, naming each failure.
    /// `broken` names the encoder that broke (a frame of the one before may still say so) and `midShow` whether a
    /// frame of it came out.
    private func stepDown(from broken: ObjectIdentifier, started midShow: Bool, _ why: String) async {
        let mine = stepLock.withLock { () -> Bool in
            guard !stepping, let encoder, broken == ObjectIdentifier(encoder) else { return false }
            stepping = true
            return true
        }
        guard mine else { return }
        defer { stepLock.withLock { stepping = false } }
        guard running, !stopping, let was = rung, var plan, let ctl = control, let r = receiver else { return }
        encoder = nil
        // No repeats of the broken encoder's last frame, stamped "now", while the next one opens and starts: the
        // next one's first frames were captured before them, and their pts would go back.
        lastAU = nil
        failedRungs.insert(was)
        _ = climb.failed(why)
        log(EncoderClimb.failureLine(was, why, midShow: midShow, next: climb.rung))
        let next: EncoderRung
        let fresh: VideoEncoder
        switch openRung(plan, keeping: color) {
        case let .success((n, e, _)): (next, fresh) = (n, e)
        case let .failure(e):
            await stop(reason: e.localizedDescription)
            return
        }
        // The capture gives HDR frames, and only HEVC carries them: a step to another codec would show them in the
        // wrong colours. The show ends, saying so; started again (in this run) it goes in SDR.
        if fresh.color != color {
            Self.hdrBrokeInThisRun = true
            await stop(reason: Self.hdrBrokeWords(was, why))
            return
        }
        plan.codec = next.codec
        if next.codec == was.codec {
            log(EncoderClimb.goesOnLine(next))
        } else {
            log(EncoderClimb.startAgainLine(next, width: plan.width, height: plan.height, after: was, midShow: midShow))
            guard var start = lastStart else { return }
            start.video?.codec = next.codec.rawValue
            do {
                let ready = try await startWhenAllowed(ctl, .start(start))
                let (vtx, atx) = try openSockets(ready, r, audio: start.audio != nil)
                lastStart = start
                videoTx = vtx
                audioTx = atx
                if let atx, let caps { redundancy(atx, caps: caps) }
                input?.ended()
                startInput(vtx, ready, ctl)
            } catch {
                await stop(reason: "start again with \(next.codec.rawValue): \(error.localizedDescription)")
                return
            }
        }
        guard running, !stopping else { return }
        self.plan = plan
        rung = next
        wireVideo(fresh)
        needHead.set()
        wantIDR.set()
        encoder = fresh
        // A still screen gives no new frame: the new encoder gets the last one at once, so it has a picture to make.
        giveLastFrame(to: fresh)
    }

    /// The last captured frame given again to `encoder` as a key frame, in line with the capture's frames (on its
    /// queue), stamped just after the last one given; false when there is none (no capture, nothing captured yet).
    @discardableResult
    private func giveLastFrame(to encoder: VideoEncoder) -> Bool {
        guard let capture, firstLock.withLock({ lastCaptured != nil }) else { return false }
        capture.perform { [weak self, weak encoder] in
            guard let self, let encoder else { return }
            let given = self.firstLock.withLock { () -> (CVPixelBuffer, CMTime)? in
                guard let buffer = self.lastCaptured else { return nil }
                // Just after the last frame given: the capture's next one, captured later, still goes after it.
                let pts = self.lastFedPTS.map { CMTimeAdd($0, CMTime(value: 1, timescale: 1000)) }
                    ?? CMClockGetTime(CMClockGetHostTimeClock())
                self.lastFedPTS = pts
                if self.firstFrame?.encoder == ObjectIdentifier(encoder) {
                    self.firstFrame?.deadline.fed(at: ProcessInfo.processInfo.systemUptime)
                }
                return (buffer, pts)
            }
            guard let (buffer, pts) = given else { return }
            encoder.encode(buffer, pts: pts, forceIDR: true)
        }
        return true
    }

    /// Copies of earlier frames in each sound packet, for a receiver that reads them (PROTOCOL.md 4, `hw.audio_red`).
    private func redundancy(_ tx: UdpSender, caps: ReceiverCaps) {
        guard caps.audioRed, options.audioCopies, let audio else { return }
        tx.sendCopies(frameMs: audio.frameMs)
        log("audio: copies of earlier frames in each packet (\(AudioRed.distances(frameMs: audio.frameMs)) back)")
    }

    /// Sound only: an `audio` block and no `video`; the receiver shows what plays instead of a picture.
    private func startSound(_ ctl: AsyncControlChannel, caps: ReceiverCaps, receiver r: Receiver) async throws {
        guard caps.modes.contains("audio"), let codec = soundCodec(caps) else { throw EngineError.noSoundOnly }
        let pcm = codec == OpusAudio.pcmCodec
        let frameMs = pcm ? min(options.audioFrameMs, 5) : options.audioFrameMs
        let start = StartMessage.make(video: nil, audio: StartAudioPayload(codec: codec, rate: 48_000, channels: 2,
                                                                           frame_ms: Double(frameMs)),
                                      watchDevice: options.watchDevice)
        let ready = try await startWhenAllowed(ctl, .start(start))
        guard let port = ready.audio_port.map({ UInt16(truncatingIfNeeded: $0) }), port > 0 else {
            throw EngineError.noReady
        }
        log("ready: sound only, audio port \(port)")
        let seal = try MediaSeal.key(ready: ready).flatMap { MediaSeal(key: $0) }
        guard let tx = UdpSender.open(kind: .audio, ip: r.address, port: port,
                                      interfaceIndex: r.interfaceIndex, dscp: 48, seal: seal, from: ctl.localAddress),
              let audio = OpusAudio(bitrate: options.audioBps, frameMs: options.audioFrameMs, pcm: pcm) else {
            throw EngineError.socket
        }
        audioTx = tx
        self.audio = audio
        redundancy(tx, caps: caps)
        // No IDR will ask for it, so the decoder's config goes out before the first packet.
        needHead.set()
        wireAudio()
        running = true
        streaming = true
        try await startMedia()
        startTimers()
        watchNowPlaying()
        log("playing sound on \(caps.name); Ctrl-C to stop")
    }

    /// The receiver asks its person first (Allow on the TV, PROTOCOL.md 3a): the app says so.
    public var onWaitingForAllow: (() -> Void)?

    /// Sends `start` until the receiver takes it. A receiver that asks its person about this sender answers
    /// not_allowed until they press Allow, and says nothing when they do, so the start is sent again every 1.5 s for
    /// a minute; Deny closes the connection.
    private func startWhenAllowed(_ ctl: AsyncControlChannel, _ start: Message) async throws -> ReadyPayload {
        let until = Date().addingTimeInterval(60)
        var told = false
        while Date() < until {
            await ctl.send(start)
            guard let r = await ctl.waitFor(["ready", "error"], timeout: 5) else { throw EngineError.noReady }
            if case let .ready(ready) = r { return ready }
            guard case let .error(e) = r else { throw EngineError.noReady }
            let detail = e.detail ?? e.code ?? "refused"
            guard e.code == "not_allowed", !detail.contains("refused") else {
                throw EngineError.refused(detail)
            }
            if !told {
                told = true
                log("waiting for Allow on the TV")
                onWaitingForAllow?()
            }
            try? await Task.sleep(for: .seconds(1.5))
            if await ctl.isClosed { throw EngineError.refused("refused on the TV") }
        }
        throw EngineError.refused("nobody pressed Allow on the TV")
    }

    public func run() {
        ownsRunLoop = true
        // A receiver may close the control channel between our `stop` and `bye`; without this the
        // write raises SIGPIPE and kills the process instead of returning EPIPE.
        signal(SIGPIPE, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        // Not on the main queue: the CLI calls this from its top-level code, which holds the main queue while the run
        // loop runs, so nothing queued there would ever run (neither Ctrl-C nor --seconds stopped the CLI).
        let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        sigint.setEventHandler { [weak self] in Task { await self?.stop(reason: "SIGINT") } }
        sigint.resume()
        stopAfter(seconds: options.seconds)
        // A run loop with no source returns at once, and a session may put none on the main one (sound only from the
        // synthetic tone): the CLI then exited the moment the sound began. A timer that never fires keeps it, and the
        // loop goes round until `stop` says it is over (CFRunLoopStop ends one round, not `RunLoop.run()`).
        let keep = Timer(timeInterval: 86_400, repeats: true) { _ in }
        RunLoop.main.add(keep, forMode: .default)
        while !runLoopDone {
            _ = RunLoop.main.run(mode: .default, before: .distantFuture)
        }
        keep.invalidate()
        sigint.cancel()
    }

    /// Stops the session after `seconds` (`--seconds`; 0 never), off the main queue for the same reason as `run`.
    public func stopAfter(seconds: Double) {
        guard seconds > 0 else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [weak self] in
            Task { await self?.stop(reason: "timer \(seconds) s") }
        }
    }

    public func stop(reason: String) async {
        guard running, !stopping else { return }
        stopping = true
        log("finishing: \(reason)")
        await control?.send(.stop(StopPayload()))
        await control?.bye()
        input?.ended()
        stopTimers()
        watcher?.stop()
        watcher = nil
        await capture?.stop()
        // Only once nothing captures it: this Mac's screen first, then the windows on the TV's go back to it.
        displayMirror = nil
        virtualScreen = nil
        running = false
        streaming = false
        log("done")
        onStopped?(reason)
        if terminateOnStop { exit(0) }
        if ownsRunLoop {
            runLoopDone = true
            CFRunLoopStop(CFRunLoopGetMain())
        }
    }

    /// A control message to the receiver of the running session: the latency lab's flag, an offset, and pointer, ink
    /// and blank (PROTOCOL.md 4h), which only the sender of what is shown may draw.
    @discardableResult
    public func send(_ message: Message) async -> Bool {
        guard running, !stopping, let control else { return false }
        return await control.send(message)
    }

    // MARK: - wiring

    private func wireVideo(_ encoder: VideoEncoder) {
        let id = ObjectIdentifier(encoder)
        firstLock.withLock { firstFrame = (id, FirstFrame(at: ProcessInfo.processInfo.systemUptime)) }
        encoder.onBroken = { [weak self, weak encoder] why in
            guard let self, let encoder else { return }
            let (which, started) = (ObjectIdentifier(encoder), encoder.started)
            Task { await self.stepDown(from: which, started: started, why) }
        }
        encoder.onPacket = { [weak self] data, idr, pts in
            guard let self, let tx = self.videoTx else { return }
            if idr { self.needHead.set() }
            let flags: PacketFlags = idr ? .idr : []
            let hostLat = self.hostLatency(pts)
            self.firstLock.withLock {
                if self.firstFrame?.encoder == id { self.firstFrame?.deadline.frame() }
            }
            tx.send(frame: [UInt8](data), flags: flags, ptsUS: self.relativeUS(pts), hostLat: hostLat)
            self.lastAU = (data, flags, hostLat)
            self.lastSentAt = Date()
        }
    }

    /// A short 1 kHz tone into the session's sound, to judge its delay by ear (the menu's Play a Test Tone).
    public func soundTest() {
        guard let audio else { return }
        log("sound test: a 1 kHz tone (\(audio.codec))")
        audio.tone(pts: CMClockGetTime(CMClockGetHostTimeClock()))
    }

    private func wireAudio() {
        guard let audio else { return }
        // `audio` weakly: the encoder holds this closure, and a strong reference kept every session's encoder.
        audio.onPacket = { [weak self, weak audio] data, pts in
            guard let self, let audio, let tx = self.audioTx else { return }
            if self.needHead.take(), audio.needsHead {
                tx.send(frame: [UInt8](audio.head), flags: .config, ptsUS: self.relativeUS(pts), hostLat: 0)
            }
            tx.send(frame: [UInt8](data), flags: [], ptsUS: self.relativeUS(pts), hostLat: self.hostLatency(pts))
            self.audioFrames += 1
        }
    }

    private func startMedia() async throws {
        if options.synthetic, options.soundOnly || options.toneHz != nil { startSyntheticSound() }
        if options.synthetic && options.soundOnly { return }
        if options.synthetic {
            var index = 0
            let queue = DispatchQueue(label: "luch.synthetic", qos: .userInteractive)
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: 1.0 / Double(options.fps))
            timer.setEventHandler { [weak self] in
                guard let self, let encoder = self.encoder else { return }
                let p = self.plan
                guard let buffer = SyntheticFrame.make(width: p?.width ?? self.options.width,
                                                       height: p?.height ?? self.options.height, index: index) else { return }
                index += 1
                let pts = CMClockGetTime(CMClockGetHostTimeClock())
                if self.basePTS == nil { self.basePTS = pts }
                encoder.encode(buffer, pts: pts, forceIDR: self.wantIDR.take())
            }
            timer.resume()
            syntheticTimer = timer
            log("source: synthetic frames (no screen capture\(options.toneHz == nil ? ", no audio" : ""))")
            return
        }

        let capture = ScreenCapture()
        self.capture = capture
        capture.onFrame = { [weak self] buffer, pts in
            guard let self else { return }
            guard let encoder = self.encoder else {
                self.firstLock.withLock {
                    self.lastCapturedAt = ProcessInfo.processInfo.systemUptime
                    self.lastCaptured = buffer
                }
                return
            }
            if self.basePTS == nil { self.basePTS = pts }
            WarmFilter.apply(buffer, strength: self.warmth)
            self.firstLock.withLock {
                self.lastCapturedAt = ProcessInfo.processInfo.systemUptime
                // Kept (one surface: ScreenCapture's queue is one deeper for it) for a new encoder and the nudges.
                self.lastCaptured = buffer
                self.lastFedPTS = pts
                if self.firstFrame?.encoder == ObjectIdentifier(encoder) {
                    self.firstFrame?.deadline.fed(at: ProcessInfo.processInfo.systemUptime)
                }
            }
            encoder.encode(buffer, pts: pts, forceIDR: self.wantIDR.take())
        }
        capture.onAudio = { [weak self] sampleBuffer in
            guard let self else { return }
            if self.basePTS == nil { self.basePTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer) }
            self.audio?.push(sampleBuffer)
        }
        capture.onStop = { [weak self] why in
            Task { await self?.stop(reason: "capture: \(why)") }
        }

        let audio = (options.soundOnly || (plan?.audio ?? options.audio)) && audioTx != nil
        // ScreenCaptureKit hands out sound only from a screen stream; for sound only it is a tiny one, unused.
        let size = options.soundOnly ? (w: 64, h: 36, fps: 1)
            : (w: plan?.width ?? options.width, h: plan?.height ?? options.height, fps: plan?.fps ?? options.fps)
        do {
            try await capture.start(displayIndex: options.display,
                                    displayID: self.virtualScreen?.displayID ?? options.displayID,
                                    tvScreen: self.virtualScreen != nil,
                                    windowID: options.window, width: size.w, height: size.h,
                                    fps: size.fps, audio: audio, fit: options.fit,
                                    color: options.soundOnly ? .sdr : color)
        } catch {
            log("capture failed: \(error.localizedDescription)")
            self.capture = nil
            await control?.send(.stop(StopPayload()))
            throw error
        }
    }

    private func watchNowPlaying() {
        guard options.nowPlaying else { return }
        let w = NowPlayingWatcher()
        w.onChange = { [weak self] info in Task { await self?.tell(info) } }
        if w.start() { watcher = w }
    }

    /// Sends what plays; a new cover is shared once and its link reused while it stays.
    private func tell(_ info: NowPlayingInfo) async {
        guard running, let control, let receiver else { return }
        var link: String?
        if let art = info.art {
            if artLink?.path != art {
                artLink = (art, shareArt?(URL(fileURLWithPath: art), receiver.address, control.localAddress))
            }
            link = artLink?.link
        }
        await control.send(info.message(art: link))
    }

    // MARK: - events

    private func handle(_ event: ControlEvent) async {
        switch event {
        case let .message(msg):
            await handle(msg)
        case .reports:
            // Taken by the connector, as they come (Reports.take).
            break
        case let .closed(why):
            // The receiver went away (it stopped, quit or lost the network): nothing more reaches it, so the session
            // ends here, as it would after its `stop`.
            await stop(reason: "the receiver closed the connection (\(why))")
        }
    }

    private func handle(_ msg: Message) async {
        if input?.handle(msg) == true { return }
        if ["volume", "device", "stats"].contains(msg.type) { noteLevels { $0.apply(message: msg) } }
        if case .showState = msg { noteShow { $0.apply(message: msg) } }
        switch msg {
        case .keyframe:
            log("<- keyframe request")
            wantIDR.set()
            // A still screen captures nothing, and the repeats (keepalive) are P-frames the receiver cannot use: the
            // last frame is coded again, or the picture stays broken until something moves.
            let still = firstLock.withLock { ProcessInfo.processInfo.systemUptime - lastCapturedAt >= 0.1 }
            if still, let encoder, giveLastFrame(to: encoder) { _ = wantIDR.take() }
        case let .stats(stats):
            receiverStats = stats
            if let battery = stats.battery { deviceBattery = battery }
            if let charging = stats.charging { deviceCharging = charging }
            if let thermal = stats.thermal { deviceThermal = thermal }
            if let headroom = stats.thermal_headroom { deviceHeadroom = headroom }
        case let .display(display):
            // How the receiver's screen stands now (PROTOCOL.md 4, "Turning"): in the message table since the refresh.
            await turned(display.current)
        case let .mediaKey(key):
            // The TV's remote, for the player on this Mac (PROTOCOL.md 4d).
            MediaKeys.post(key.key ?? "")
        case let .error(e):
            log("<- error: \(e.code ?? "error"): \(e.detail ?? "")")
            // "unknown": a receiver that does not do what this Mac asked for in passing (PROTOCOL.md 3), not a failure.
            // "screen_not_shown": the TV's own setting (PROTOCOL.md 4), told to the person, not a fault.
            if e.code != "unknown", e.code != "screen_not_shown" {
                Failures.report("receiver", "\(e.code ?? "error"): \(e.detail ?? "")")
            }
        case let .stop(s) where s.reason == "screen_not_shown":
            // Mirroring answered ready, but nobody opened its screen on the TV in a minute (PROTOCOL.md 4).
            log("<- stop: screen_not_shown")
            await stop(reason: "screen_not_shown")
        case let .stop(s) where s.reason == "stopped_elsewhere":
            // Another paired device stopped this show (PROTOCOL.md 4o): its person is told who.
            let who = OneLine.text(s.extra["who"]?.string ?? "", limit: TVShowing.maxText)
            log("<- stop: stopped_elsewhere by \(who)")
            await stop(reason: Plain.stoppedElsewhere + who)
        case .stop, .bye:
            log("<- \(msg.type)")
            await stop(reason: "receiver stopped")
        default:
            break
        }
    }

    /// Changes the show and tells `onShow` when it moved.
    private func noteShow(_ change: (inout TVShowing) -> Void) {
        let (now, moved) = locked(levelsLock) { () -> (TVShowing, Bool) in
            let before = showNow
            change(&showNow)
            return (showNow, showNow != before)
        }
        if moved { onShow?(now) }
    }

    /// Changes the levels and tells `onLevels` when they moved.
    private func noteLevels(_ change: (inout TVLevels) -> Void) {
        let (now, moved) = locked(levelsLock) { () -> (TVLevels, Bool) in
            let before = levelsNow
            change(&levelsNow)
            return (levelsNow, levelsNow != before)
        }
        if moved { onLevels?(now) }
    }

    /// The receiver's picture turned with it (PROTOCOL.md 4a, `display`). A screen of its own (ultra-low latency,
    /// extended) is made again the same way up, once the phone has stopped turning; the desktop as it is just fits.
    private func turned(_ current: String?) async {
        let size = current?.split(separator: "@").first?.split(separator: "x").compactMap { Int($0) } ?? []
        guard size.count == 2, size[0] > 0, size[1] > 0 else { return }
        let now = size[1] > size[0]
        let (generation, differs) = locked(turnLock) { () -> (Int, Bool) in
            upright = now
            turnGeneration += 1
            return (turnGeneration, now != madeUpright)
        }
        log("<- display \(size[0])x\(size[1])\(differs && (options.extend || options.ultra != nil) ? ": the screen turns" : "")")
        guard differs, options.extend || options.ultra != nil else { return }
        // A phone turning sends several of these: the screen is made again once it has stopped.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.0))
            guard let self else { return }
            let still = locked(self.turnLock) {
                generation == self.turnGeneration && self.upright != self.madeUpright
            }
            guard still, self.running, !self.stopping else { return }
            do {
                try await self.switchScreen(extend: self.options.extend, ultra: self.options.ultra,
                                            window: self.options.window, displayID: self.options.displayID)
            } catch {
                log("turning the screen: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - timers

    private func startTimers() {
        let stats = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "luch.stats"))
        stats.schedule(deadline: .now() + 1, repeating: 1)
        stats.setEventHandler { [weak self] in Task { await self?.reportStats() } }
        stats.resume()
        statsTimer = stats

        let keepalive = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "luch.keepalive"))
        keepalive.schedule(deadline: .now() + 0.1, repeating: 0.1)
        keepalive.setEventHandler { [weak self] in
            self?.keepalive()
            self?.checkFirstFrame()
        }
        keepalive.resume()
        keepaliveTimer = keepalive
    }

    private func stopTimers() {
        statsTimer?.cancel(); statsTimer = nil
        keepaliveTimer?.cancel(); keepaliveTimer = nil
        syntheticTimer?.cancel(); syntheticTimer = nil
        syntheticSound?.cancel(); syntheticSound = nil
    }

    /// Silence or a sine at the real pace: the whole path runs without capturing anything. Each tick sends what the
    /// host clock says is due since the start, so a late timer neither loses samples nor slows the sender's clock,
    /// and the pts are the samples' own.
    ///
    /// One tick per frame (5 ms for PCM, not the Opus frame's 20), on a strict timer: macOS lets an ordinary timer of
    /// a background process fire up to 9 ms late, which a receiver sees as network jitter. A frame is due at the tick
    /// nearest its start, so a tick a little early or late still sends exactly one, never none and then two.
    private func startSyntheticSound() {
        let ms = audio?.frameMs ?? options.audioFrameMs
        let hz = options.toneHz ?? 0
        let rate = 48_000.0
        let frame = Int64(rate) * Int64(ms) / 1000
        let timer = DispatchSource.makeTimerSource(flags: .strict,
                                                   queue: DispatchQueue(label: "luch.synthetic.sound",
                                                                        qos: .userInteractive))
        var start: CMTime?
        var sent: Int64 = 0
        timer.schedule(deadline: .now(), repeating: .milliseconds(ms), leeway: .nanoseconds(0))
        timer.setEventHandler { [weak self] in
            guard let self, let audio = self.audio else { return }
            let now = CMClockGetTime(CMClockGetHostTimeClock())
            let first = start ?? now
            start = first
            if self.basePTS == nil { self.basePTS = first }
            let frames = (CMTimeGetSeconds(CMTimeSubtract(now, first)) * rate / Double(frame)).rounded()
            let due = (Int64(frames) + 1) * frame
            guard due > sent else { return }
            let n = Int(due - sent)
            var samples = [Float](repeating: 0, count: n * 2)
            if hz > 0 {
                for i in 0..<n {
                    // A quarter of full scale: far from clipping, well above Opus's noise.
                    let v = Float(0.25 * sin(2 * Double.pi * hz * Double(sent + Int64(i)) / rate))
                    samples[2 * i] = v
                    samples[2 * i + 1] = v
                }
            }
            audio.emit(samples, pts: CMTimeAdd(first, CMTime(value: sent, timescale: 48_000)))
            sent = due
        }
        timer.resume()
        syntheticSound = timer
        log(hz > 0 ? "source: synthetic \(Int(hz)) Hz tone" : "source: synthetic silence")
    }

    private func reportStats() async {
        let rtt = await control?.rttMs ?? 0
        guard let tx = videoTx else {
            if options.soundOnly {
                var line = String(format: "stats: sound only, %llu pkt, rtt %.1f ms", audioFrames, rtt)
                // The receiver's playout (underruns, concealment, latency): what a sound test on two devices reads.
                if let audio = receiverStats.audio, let data = try? JSONEncoder().encode(audio),
                   let text = String(data: data, encoding: .utf8)
                {
                    line += " audio \(text)"
                }
                log(line)
            }
            return
        }
        let capture = watchCapture()
        let snap = tx.snapshot()
        // A new sender (the screen switched) counts from zero again: a smaller count is a fresh start, not an
        // overflow that would end the app.
        let df = snap.frames >= lastFrames ? snap.frames - lastFrames : snap.frames
        let db = snap.bytes >= lastBytes ? snap.bytes - lastBytes : snap.bytes
        let dl = snap.latencySum >= lastLatency ? snap.latencySum - lastLatency : snap.latencySum
        lastFrames = snap.frames
        lastBytes = snap.bytes
        lastLatency = snap.latencySum
        let hostMs = df > 0 ? Double(dl) / Double(df) / 10.0 : 0
        let mbps = Double(db) * 8 / 1e6
        let decodeMs = receiverStats.decode_ms
        var line = String(format: "stats: %.0f fps, %.1f Mbit/s, host %.1f ms, rtt %.1f ms",
                          Double(df), mbps, hostMs, rtt)
        if let decodeMs {
            line += String(format: ", receiver decode %.1f ms", decodeMs)
            // Remember it: a real session outranks the receiver's own benchmark next time.
            if let receiver, let codec = plan?.codec {
                CodecMemory.shared.record(receiverID: receiver.id, codec: codec, ms: decodeMs)
            }
        }
        line += ", audio \(audioFrames) pkt"
        if let battery = deviceBattery {
            line += ", receiver battery \(battery)%"
            if let charging = deviceCharging, charging { line += " (charging)" }
        }
        if let thermal = deviceThermal, thermal != "none" { line += ", thermal \(thermal)" }
        if let headroom = deviceHeadroom { line += String(format: ", headroom %.2f", headroom) }
        if options.watchDevice, Heat.isHot(headroom: deviceHeadroom, thermal: deviceThermal) {
            line += " (hot: 720p or 30 fps would help)"
        }
        log(line)
        let snapshot = SessionStats(fps: Double(df), mbps: mbps, hostMs: hostMs,
                                    rttMs: rtt, decodeMs: decodeMs,
                                    audioPackets: audioFrames,
                                    estMs: hostMs + rtt / 2 + (decodeMs ?? 0),
                                    battery: deviceBattery, charging: deviceCharging,
                                    thermal: deviceThermal, thermalHeadroom: deviceHeadroom)
        lastStats = snapshot
        onStats?(snapshot)
        await control?.send(.senderStats(SenderStatsPayload(
            capture: capture.rawValue, encoder: rung?.name ?? "h264_videotoolbox",
            fps: Double(df), host_ms: (hostMs * 10).rounded() / 10, mbps: (mbps * 10).rounded() / 10,
            res: "\(plan?.width ?? options.width)x\(plan?.height ?? options.height)",
            rtt_ms: (rtt * 10).rounded() / 10)))
    }

    /// Once a second while mirroring: what the capture shows now, said in the log and to the person when the shared
    /// window goes or comes back.
    private func watchCapture() -> CaptureShows {
        let now = ProcessInfo.processInfo.systemUptime
        let quiet = firstLock.withLock { now - lastCapturedAt }
        let shows = options.synthetic ? .screen
            : CaptureShows.now(window: options.window, display: capture?.displayID, quiet: quiet)
        let was = firstLock.withLock { () -> CaptureShows in
            let was = self.shows
            self.shows = shows
            return was
        }
        if shows != was {
            log("sender capture: \(shows.rawValue)" + (shows == .appHidden ? ": the shared window is off the screen, the sound goes on"
                                                     : shows == .screenOff ? ": the display is asleep or the screen locked" : ""))
            if (shows == .appHidden) != (was == .appHidden) { onWindowHidden?(shows == .appHidden) }
        }
        return shows
    }

    /// Every 0.1 s (the keepalive's tick): the encoder's first-frame deadline, which nudges it (a key frame asked for,
    /// the last captured frame given again while the capture is still) and breaks it when the nudges bring nothing,
    /// at about 9 s: the ladder's next rung goes.
    private func checkFirstFrame() {
        guard let encoder else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let id = ObjectIdentifier(encoder)
        let (verdict, still) = firstLock.withLock { () -> (FirstFrame.Verdict, Bool) in
            guard var f = firstFrame, f.encoder == id else { return (.fine, false) }
            let v = f.deadline.check(at: now, drawn: shows.drawn)
            firstFrame = f
            // Given again only while the capture is still (a moving one feeds the encoder by itself).
            return (v, now - lastCapturedAt >= 0.5)
        }
        switch verdict {
        case .fine:
            break
        case .nudge:
            wantIDR.set()
            let again = still && giveLastFrame(to: encoder)
            log("encoder: \(encoder.name) made no first frame yet: a key frame asked for\(again ? ", the last frame given again" : "")")
        case .broken:
            encoder.giveUp(FirstFrame.brokenWords)
        }
    }

    /// ScreenCaptureKit is change-driven: on a still desktop it delivers ~1 fps, and if it goes fully
    /// quiet the receiver ends the session after 15 s without a single video packet. So repeat the last
    /// access unit: P-frames at 2 fps, an IDR more slowly (it is large, but still well inside the limit).
    /// The original capture-to-send latency travels with it, so the receiver's average stays honest.
    private func keepalive() {
        guard let last = lastAU, let tx = videoTx else { return }
        // Frames still in the encoder (a slow one: in software on a busy Mac) come out with their own, earlier pts:
        // a repeat stamped now would go ahead of them in time. They are on their way; nothing is repeated. One held
        // for 8 s is stuck, not slow: the repeats go on, as the receiver ends a show without a packet for 15 s.
        if encoder?.holdsFrames(within: 8) == true { return }
        let idle = Date().timeIntervalSince(lastSentAt)
        let interval = Self.keepaliveInterval(isIDR: last.flags.contains(.idr))
        guard idle > interval else { return }
        let pts = CMClockGetTime(CMClockGetHostTimeClock())
        tx.send(frame: [UInt8](last.data), flags: last.flags, ptsUS: relativeUS(pts), hostLat: last.hostLat)
        lastSentAt = Date()
    }

    /// The receiver ends a session after 15 s without a video packet (`SILENCE_MS` in MirrorSession),
    /// so both intervals must stay well below that. An IDR is large, hence the slower repeat.
    public static func keepaliveInterval(isIDR: Bool) -> TimeInterval {
        isIDR ? 5.0 : 0.5
    }

    // MARK: - time

    private func relativeUS(_ pts: CMTime) -> UInt32 {
        guard let base = basePTS else { return 0 }
        let us = (CMTimeGetSeconds(pts) - CMTimeGetSeconds(base)) * 1_000_000
        return UInt32(truncatingIfNeeded: max(0, Int64(us)))
    }

    private func hostLatency(_ pts: CMTime) -> UInt16 {
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        let us = max(0, (CMTimeGetSeconds(now) - CMTimeGetSeconds(pts)) * 1_000_000)
        return UInt16(min(Double(UInt16.max), us / 100))
    }
}

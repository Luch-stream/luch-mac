// luch — macOS sender for Luch v1 receivers.
//
//   luch list [--seconds N]
//   luch mirror [<name>] [--ip A.B.C.D] [--iface en0] [--port N] [--display N]
//               [--fps N] [--bitrate KBPS, 0 auto] [--audio-bitrate BPS, 0 auto] [--size WxH] [--seconds N] [--no-audio] [--synthetic]
//   luch sound [<name>] [--ip A.B.C.D] [--seconds N] [--synthetic]
//   (both: [--sound-format auto|opus|pcm] [--no-copies] [--frame-ms 5|10|20|40|60] [--tone HZ])
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
import Darwin
import Foundation
import LuchEngine
import LuchMedia
import LuchNet
import LuchProto
import VideoToolbox

func usage() -> Never {
    let text = """
    usage:
      luch list [--seconds N]
      luch hw
      luch caps [<name>]
      luch mirror [<name>] [--ip A.B.C.D] [--iface en0] [--port N] [--display N]
                  [--fps N] [--bitrate KBPS, 0 auto] [--audio-bitrate BPS, 0 auto] [--size WxH] [--seconds N] [--no-audio]
                  [--codec auto|h264|hevc] [--profile baseline|main|high] [--synthetic]
                  [--extend]   (a screen of its own for the TV, beside this Mac's)
                  [--ultra quality|mac|speed]   (the desktop drawn at one of the TV's own modes)
                  [--watch-device]   (watch the TV's heat: a badge on a hot TV)
                  [--hdr]   (HDR when this screen, the codec and the TV's screen take it; SDR otherwise)
      luch sound [<name>] [--ip A.B.C.D] [--port N] [--seconds N] [--synthetic]
    sound, for mirror and sound alike:
                  [--sound-format auto|opus|pcm] [--no-copies]   (no copies of earlier frames in sound packets)
                  [--frame-ms 5|10|20|40|60]   (Opus frame length; PCM stays at 5 ms at most)
                  [--tone HZ]   (with --synthetic: a steady sine instead of silence, for a test that records it)
    A receiver that asks for pairing shows a code: it is asked for here, then the command goes on.
    """
    FileHandle.standardError.write(Data((text + "\n").utf8))
    exit(2)
}

struct Args {
    var command = ""
    var match: String?
    var ip: String?
    var iface: String?
    var port: UInt16 = Proto.controlPort
    var seconds: Double = 0
    var options = MirrorOptions()
}

func parse(_ argv: [String]) -> Args {
    var a = Args()
    var positionals: [String] = []
    var i = 0
    while i < argv.count {
        let flag = argv[i]
        func next() -> String {
            i += 1
            guard i < argv.count else { usage() }
            return argv[i]
        }
        switch flag {
        case "--ip": a.ip = next()
        case "--iface": a.iface = next()
        case "--port": a.port = UInt16(next()) ?? Proto.controlPort
        case "--seconds": a.seconds = Double(next()) ?? 0
        case "--display": a.options.display = Int(next())
        case "--fps": a.options.fps = Int(next()) ?? Proto.fps
        case "--bitrate": a.options.bitrate = Int(next()) ?? Proto.videoKbps
        case "--audio-bitrate": a.options.audioBitrate = Int(next()) ?? Proto.audioBps
        case "--size":
            let parts = next().split(separator: "x")
            a.options.width = Int(parts.first ?? "") ?? Proto.width
            a.options.height = Int(parts.last ?? "") ?? Proto.height
        case "--no-audio": a.options.audio = false
        case "--weights":
            let value = next()
            guard let weights = CodecWeights(spec: value) else { usage() }
            a.options.weights = weights
        case "--warm":
            let value = next()
            guard let warmth = Double(value) else { usage() }
            a.options.warmth = min(1, max(0, warmth))
        case "--preset", "--quality":
            let value = next()
            guard let preset = QualityPreset.parse(value) else { usage() }
            a.options.preset = preset
        case "--size-mode":
            let value = next()
            guard let mode = SizeMode(rawValue: value) else { usage() }
            a.options.sizeMode = mode
        case "--fit":
            let value = next()
            guard let fit = FitMode(rawValue: value) else { usage() }
            a.options.fit = fit
        case "--codec":
            let value = next()
            guard let codec = CodecChoice(rawValue: value) else { usage() }
            a.options.codec = codec
        case "--profile":
            let value = next()
            guard let profile = VideoProfile(rawValue: value) else { usage() }
            a.options.profile = profile
        case "--synthetic": a.options.synthetic = true
        case "--tone":
            guard let hz = Double(next()), hz > 0, hz < 24_000 else { usage() }
            a.options.toneHz = hz
        case "--sound-format":
            guard let format = SoundFormat(rawValue: next()) else { usage() }
            a.options.soundFormat = format
        case "--no-copies": a.options.audioCopies = false
        case "--frame-ms":
            guard let ms = Int(next()), [5, 10, 20, 40, 60].contains(ms) else { usage() }
            a.options.audioFrameMs = ms
        case "--extend": a.options.extend = true
        case "--watch-device": a.options.watchDevice = true
        case "--hdr": a.options.hdr = true
        case "--ultra":
            guard let p = UltraPriority(rawValue: next()) else { usage() }
            a.options.ultra = p
        case "-h", "--help": usage()
        default:
            if flag.hasPrefix("-") { usage() }
            positionals.append(flag)
        }
        i += 1
    }
    a.command = positionals.first ?? ""
    if positionals.count > 1 { a.match = positionals[1] }
    return a
}

func runList(seconds: Double) {
    let discovery = Discovery()
    discovery.start()
    let identity = senderIdentity()
    discovery.publish(name: identity.name, id: identity.id)
    let deadline = Date().addingTimeInterval(seconds > 0 ? seconds : 3)
    while Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    }
    let found = discovery.all()
    if found.isEmpty {
        print("no receivers found (Luch app on the TV? same LAN? Local Network permission?)")
        return
    }
    for r in found {
        print("\(r.name)\t\(r.address):\(r.port)\t\(r.interfaceName.isEmpty ? "-" : r.interfaceName)\t\(r.model)")
    }
}

func resolveReceiver(_ a: Args) -> Receiver? {
    if let ip = a.ip {
        // Either family: `--ip fe80::1%en0` or `--ip 2001:db8::20` as well as IPv4.
        // A link-local address without its zone takes `--iface` as its zone: without one it names no interface.
        let host = HostAddress(ip).map { h in
            h.isV6 && h.isLinkLocal && h.zone.isEmpty && a.iface != nil ? h.zoned(a.iface!) : h
        }
        let index = a.iface.map { if_nametoindex($0) } ?? host.map { interfaceIndex(for: $0) } ?? lanInterfaceIndex()
        // No TXT record to say it: the receiver's id and TLS port from a probe, which shows nothing on the TV.
        let me = senderIdentity()
        if let host,
           let w = probe(host, a.port, ifindex: index, me: ProbeIdentity(id: me.id, name: me.name), connectTimeout: 2),
           let r = receiverFrom(welcome: w, address: host, port: a.port, ifname: a.iface ?? "", ifindex: index) {
            return r
        }
        return Receiver(id: "manual", name: ip, model: "", address: host?.description ?? ip,
                        interfaceName: a.iface ?? "", interfaceIndex: index, port: a.port, service: ip)
    }
    let discovery = Discovery()
    discovery.start()
    let identity = senderIdentity()
    discovery.publish(name: identity.name, id: identity.id)
    log("looking for a receiver\(a.match.map { " matching \"\($0)\"" } ?? "")…")
    guard let r = discovery.wait(matching: a.match, timeout: 8) ?? discovery.all().first else {
        log("no receiver found")
        return nil
    }
    return r
}

/// What this Mac can encode and decode, at the sizes we care about.
func runHardware() {
    print("encoder           1080p  4K   hw decode")
    for codec in VideoCodec.allCases {
        let hd = VideoEncoder.supports(codec, width: 1920, height: 1080)
        let uhd = VideoEncoder.supports(codec, width: 3840, height: 2160)
        print(String(format: "%-12@  %-5@ %-4@ %@",
                     codec.label as NSString,
                     (hd ? "yes" : "no") as NSString,
                     (uhd ? "yes" : "no") as NSString,
                     (VideoEncoder.hardwareDecodeSupported(codec) ? "yes" : "no") as NSString))
    }
    // AV1 is no VideoCodec: Apple silicon decodes it in hardware (M3 and later) but has no encoder for it.
    let av1Encoder = VideoEncoder.hasHardwareEncoder(kCMVideoCodecType_AV1) ? "hw, not used yet" : "no"
    print(String(format: "%-12@  %-5@ %-4@ %@", "AV1" as NSString, av1Encoder as NSString, av1Encoder as NSString,
                 (VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) ? "yes" : "no") as NSString))
    print("ProRes/JPEG are available through VideoToolbox but are not part of the v1 wire format.")
}

/// Ask a receiver what it can do and show the selection without starting a session.
func runCaps(_ a: Args) async {
    guard let receiver = resolveReceiver(a) else { exit(1) }
    let identity = senderIdentity()
    let connection = await pairingIfAsked {
        try await Connector.shared.open(receiver, hello: HelloPayload(app: Proto.app, id: identity.id,
                                                                      name: identity.name, v: Int(Proto.version),
                                                                      want: ["mirror"]))
    }
    let control = connection.channel
    guard let caps = ReceiverCaps(welcome: connection.welcome) else {
        log("no welcome from receiver")
        exit(1)
    }
    print(caps.describe())
    print("grading:")
    print("weights: \(a.options.weights.spec)")
    for entry in CodecPlanner.ranking(caps: caps, receiverID: receiver.id,
                                      width: a.options.width, height: a.options.height,
                                      weights: a.options.weights) {
        print("  " + entry.summary)
    }
    let plan = CodecPlanner.plan(caps: caps, receiverID: receiver.id, options: a.options)
    print("plan: \(plan.codec.label) \(plan.width)x\(plan.height)@\(plan.fps) audio=\(plan.audio)")
    print("      \(plan.reason)")
    await control.bye()
}

let args = parse(Array(CommandLine.arguments.dropFirst()))
switch args.command {
case "list":
    runList(seconds: args.seconds)
case "hw":
    runHardware()
case "caps":
    await runCaps(args)
case "mirror", "sound":
    var options = args.options
    options.seconds = args.seconds
    // Sound only: the receiver as a speaker, no picture (PROTOCOL.md 4d).
    options.soundOnly = args.command == "sound"
    if !options.synthetic && !ensureScreenRecording(wait: true) {
        log("no Screen Recording permission: allow it in the system dialog and run again")
        exit(3)
    }
    guard let receiver = resolveReceiver(args) else { exit(1) }
    log("receiver: \(receiver.name) \(receiver.address):\(receiver.port) via \(receiver.interfaceName.isEmpty ? "-" : receiver.interfaceName)")
    let engine = Engine(options: options)
    engine.terminateOnStop = true
    await pairingIfAsked { try await engine.start(receiver: receiver) }
    engine.run()
    exit(0)
case "":
    usage()
default:
    usage()
}

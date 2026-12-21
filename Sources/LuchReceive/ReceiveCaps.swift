// What the Mac answers to `hello`. The sender decides with this: which decoders exist, how big the
// picture may be, and how the screen is shaped.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto
import VideoToolbox

#if canImport(AppKit)
    import AppKit
#endif
#if canImport(UIKit)
    import UIKit
#endif

public enum ReceiveCaps {
    /// A stable id for this Mac, kept next to the sender's own id.
    public static func identifier() -> String {
        // Next to the sender's own state: LUCH_HOME moves both (a test instance).
        let file = Home.support.appendingPathComponent("viewer-id")
        if let text = try? String(contentsOf: file, encoding: .utf8),
            text.trimmingCharacters(in: .whitespacesAndNewlines).count == 36
        {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let id = UUID().uuidString
        try? id.write(to: file, atomically: true, encoding: .utf8)
        return id
    }

    public static func model() -> String {
        #if canImport(UIKit)
            return "\(UIDevice.current.model) \(UIDevice.current.systemVersion)"
        #else
            var uts = utsname()
            uname(&uts)
            let machine = withUnsafeBytes(of: &uts.machine) { raw -> String in
                let bytes = raw.prefix { $0 != 0 }
                return String(decoding: bytes, as: UTF8.self)
            }
            return machine.isEmpty ? "Mac" : machine
        #endif
    }

    /// Screen geometry in pixels, read on the main thread where AppKit wants it.
    public static func screen() -> (width: Int, height: Int, refresh: Int) {
        func read() -> (Int, Int, Int) {
            #if canImport(UIKit)
                let bounds = UIScreen.main.bounds
                let scale = UIScreen.main.scale
                let width = Int((bounds.width * scale).rounded())
                let height = Int((bounds.height * scale).rounded())
                let refresh = UIScreen.main.maximumFramesPerSecond
                return (width, height, refresh > 0 ? refresh : 60)
            #elseif canImport(AppKit)
                guard let screen = NSScreen.main ?? NSScreen.screens.first else { return (1920, 1080, 60) }
                let scale = screen.backingScaleFactor
                let width = Int((screen.frame.width * scale).rounded())
                let height = Int((screen.frame.height * scale).rounded())
                return (width, height, screen.maximumFramesPerSecond > 0 ? screen.maximumFramesPerSecond : 60)
            #else
                return (1920, 1080, 60)
            #endif
        }
        if Thread.isMainThread { return read() }
        return DispatchQueue.main.sync { read() }
    }

    /// What this screen is for a sender (PROTOCOL.md `hw.display`): an iPad a `tablet` and an iPhone a `phone`, with
    /// their pixels per point, so a second screen made for them is drawn at that density (an iPad's at 2, as
    /// Sidecar's); a Mac a `desktop`.
    /// What a sender may start here: the screen, and on a Mac its sound alone too (the Mac as a speaker, no window
    /// over its screen). An iPad would only show a black screen for it.
    static var acceptedModes: [String] {
        #if os(macOS)
            return ["mirror", "audio"]
        #else
            return ["mirror"]
        #endif
    }

    public static func displayKind() -> (type: String, density: Double) {
        func read() -> (String, Double) {
            #if canImport(UIKit)
                let type =
                    UIDevice.current.userInterfaceIdiom == .pad
                    ? "tablet"
                    : UIDevice.current.userInterfaceIdiom == .phone ? "phone" : "desktop"
                return (type, Double(UIScreen.main.scale))
            #elseif canImport(AppKit)
                return ("desktop", Double((NSScreen.main ?? NSScreen.screens.first)?.backingScaleFactor ?? 1))
            #else
                return ("desktop", 1)
            #endif
        }
        if Thread.isMainThread { return read() }
        return DispatchQueue.main.sync { read() }
    }

    /// The video codecs VideoToolbox decodes in hardware here, in the order Android lists them: H.264, HEVC, AV1.
    public static func videoDecoders() -> [String] {
        #if targetEnvironment(simulator)
            // The simulator's VideoToolbox reports no hardware decoders, but its software H.264 decoder still runs.
            return ["video/avc"]
        #else
            var list: [String] = []
            if VTIsHardwareDecodeSupported(kCMVideoCodecType_H264) { list.append("video/avc") }
            if VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) { list.append("video/hevc") }
            if AV1.hardwareDecode { list.append("video/av01") }
            return list
        #endif
    }

    /// Short names for the mDNS TXT `dec=` (Android's: "avc", "hevc", "av1").
    public static func shortDecoderNames(_ decoders: [String]) -> String {
        let names = ["video/avc": "avc", "video/hevc": "hevc", "video/av01": "av1"]
        return decoders.compactMap { names[$0] }.joined(separator: ",")
    }

    /// Breaks ties within the measurement noise in favour of compression, as Android's Bench does (PROTOCOL.md 5).
    public static let compressionOrder = ["video/av01", "video/hevc", "video/x-vnd.on2.vp9", "video/avc"]
    public static let tieMs = 0.5

    /// The codec to ask senders for: a codec the person chose, else the fastest measured one with those within
    /// 0.5 ms of it counted as tied and the tie going to the better compression. A codec that decodes here but
    /// was never measured counts as tied: no Apple device encodes AV1, so the bench cannot time it and the first
    /// AV1 session does; if it is slower, the next welcome prefers the faster codec.
    public static func preferred(decoders: [String], measured: [String: Double], choice: String? = nil)
        -> String?
    {
        if let choice, decoders.contains(choice) { return choice }
        let ranked =
            compressionOrder.filter { decoders.contains($0) }
            + decoders.filter {
                !compressionOrder.contains($0)
            }
        let times = measured.filter { ranked.contains($0.key) && $0.value > 0 }
        guard let fastest = times.values.min() else { return ranked.first }
        return ranked.first { (times[$0] ?? fastest) <= fastest + tieMs }
    }

    /// `videoPreference` is the codec the person chose in settings; nil or an unavailable codec
    /// falls back to the hardware order.
    public static func welcome(
        name: String, id: String, accepting: Bool, audioCodecs: [String] = ["audio/opus"],
        videoPreference: String? = nil
    ) -> [String: Any] {
        let typed = welcomePayload(
            name: name, id: id, accepting: accepting, audioCodecs: audioCodecs,
            videoPreference: videoPreference)
        var w =
            (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(typed))) as? [String: Any] ?? [:]
        w["t"] = "welcome"
        return w
    }

    /// The welcome as the protocol's type (protocol/schema/welcome.json, generated into ControlProtocol.swift).
    public static func welcomePayload(
        name: String, id: String, accepting: Bool, audioCodecs: [String] = ["audio/opus"],
        videoPreference: String? = nil
    ) -> WelcomePayload {
        var decoders = videoDecoders()
        let screen = screen()
        let maxSize = decoders.isEmpty ? "1920x1080" : "3840x2160"
        let names = [
            "video/avc": "VideoToolbox H.264", "video/hevc": "VideoToolbox HEVC",
            "video/av01": "VideoToolbox AV1",
        ]

        var video: [String: LuchProto.VideoDecoder] = [:]
        for mime in decoders {
            video[mime] = LuchProto.VideoDecoder(
                decoder: names[mime] ?? "VideoToolbox", max: maxSize, p1080_60: true, p2160_60: true,
                ten_bit: false, low_latency: true)
        }

        let current = "\(screen.width)x\(screen.height)@\(screen.refresh)"
        let kind = displayKind()
        // `hdr`: the HDR formats the screen shows. The picture is drawn in SDR, so none (before 0.7: `false`).
        let display = HardwareDisplay(
            type: kind.type, current: current, modes: [current], rotation: 0, refresh: screen.refresh,
            density: kind.density, hdr: [], game_mode: false)

        // A chosen codec moves to the front of the list and becomes the preferred one.
        if let videoPreference, decoders.contains(videoPreference) {
            decoders.removeAll { $0 == videoPreference }
            decoders.insert(videoPreference, at: 0)
        }

        // Decode times of earlier sessions here (the Mac's bench is the sessions themselves).
        var measured: [String: Double] = [:]
        for mime in decoders {
            let ms = UserDefaults.standard.double(forKey: "decode.\(mime)")
            if ms > 0 { measured[mime] = ms }
        }
        let preferred =
            preferred(decoders: decoders, measured: measured, choice: videoPreference) ?? "video/avc"

        let landscape = screen.width > screen.height
        // Decode times from the bench, so a sender starts from measurements, not guesses.
        let bench = Bench(
            prefer: preferred, res: landscape ? "1920x1080" : "1080x1920",
            results: measured.mapValues { BenchResult(ms: ($0 * 10).rounded() / 10) })

        return WelcomePayload(
            bench: bench, decoders: decoders,
            // `audio_red`: copies of earlier frames in sound packets are read (AudioInput, PROTOCOL.md 4).
            hw: Hardware(video: video, audio: audioCodecs, audio_red: true, display: display),
            id: id, max: maxSize, model: model(), modes: accepting ? acceptedModes : [], name: name, v: 0)
    }
}

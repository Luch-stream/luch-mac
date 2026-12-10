// This Mac's sound as a live HTTP stream, for a speaker that plays only what it fetches: a Google Cast speaker group
// (and a Cast speaker without the audio mirroring app) through the Default Media Receiver, a DLNA/UPnP renderer through
// SetAVTransportURI. The capture's PCM (48 kHz stereo, 16-bit) goes out as the renderer takes it: LPCM (`audio/L16`,
// DLNA's own mandatory format, no encoding), WAV, or AAC in ADTS frames (AACEncoder). Each fetch gets the sound from
// the moment it connects; one that falls behind loses what it missed instead of falling further behind. The same
// as luchd/src/tv/live.rs.
//
// What it costs: these renderers buffer before they play, seconds rather than Luch's milliseconds (`castHTTPMs`,
// `dlnaMs`): fine for music, not for a video watched here. A Cast speaker with the audio mirroring app plays through
// Cast Streaming instead (`castStreamMs`).
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchCast
import LuchProto

public enum LiveSound {
    /// About how long a Cast speaker playing through Cast Streaming (its audio mirroring app) is behind (ms).
    public static let castStreamMs = 300
    /// About how long a Cast speaker group's Default Media Receiver is behind a live HTTP stream (ms).
    public static let castHTTPMs = 3000
    /// About how long a DLNA renderer is behind (ms): between one second and several, by renderer.
    public static let dlnaMs = 3000
    /// The model a Cast speaker group announces in its TXT record (`md`).
    public static let castGroupModel = "Google Cast Group"

    /// The form the sound goes out in.
    public enum Kind: Equatable, Sendable {
        /// Raw big-endian 16-bit PCM (`audio/L16;rate=48000;channels=2`).
        case l16
        /// A WAV header with no end, then little-endian PCM.
        case wav
        /// AAC-LC in ADTS frames.
        case adts
    }

    public struct Format: Equatable, Sendable {
        public var kind: Kind
        /// The MIME type as the renderer spells it (`audio/x-wav`, `audio/vnd.dlna.adts`...).
        public var mime: String

        public init(_ kind: Kind, mime: String? = nil) {
            self.kind = kind
            self.mime = mime ?? {
                switch kind {
                case .l16: return "audio/L16;rate=48000;channels=2"
                case .wav: return "audio/wav"
                case .adts: return "audio/aac"
                }
            }()
        }

        /// The file name in the link: some renderers look at its extension.
        public var file: String {
            switch kind {
            case .l16: return "sound.pcm"
            case .wav: return "sound.wav"
            case .adts: return "sound.aac"
            }
        }

        /// The DLNA profile name, where DLNA has one.
        public var dlnaPN: String? {
            switch kind {
            case .l16: return "LPCM"
            case .adts: return "AAC_ADTS"
            case .wav: return nil
            }
        }

        /// `contentFeatures.dlna.org` of a live stream: its profile, no seeking (OP=00), streaming transfer.
        public var dlnaFeatures: String {
            (dlnaPN.map { "DLNA.ORG_PN=\($0);" } ?? "")
                + "DLNA.ORG_OP=00;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"
        }
    }

    private static let fellBackLock = NSLock()
    nonisolated(unsafe) private static var fellBackIDs = Set<String>()

    /// Cast speakers that had no Cast Streaming audio and play the live HTTP stream instead (seconds behind).
    public static func fellBack(_ id: String) -> Bool { fellBackLock.withLock { fellBackIDs.contains(id) } }
    public static func noteFellBack(_ id: String) { _ = fellBackLock.withLock { fellBackIDs.insert(id) } }

    /// Whether a Cast Streaming failure means the speaker has no audio mirroring (and the live stream is the way):
    /// the app is not there (LAUNCH_ERROR NOT_FOUND), or it takes none of the sound offered. Any other failure is told
    /// as it is.
    public static func castStreamingMissing(_ e: Error) -> Bool {
        // By code where it is one of these; otherwise (a refusal worded otherwise, no code) by its words.
        if let code = (e as? TVError)?.code, code == "NOT_FOUND" || code == "NO_SOUND" { return true }
        if let code = (e as? TVError)?.code, code != "REFUSED" { return false }
        return castStreamingMissing(e.localizedDescription)
    }

    /// The same by its words, for an error that has no code.
    public static func castStreamingMissing(_ why: String) -> Bool {
        let w = why.lowercased()
        return w.contains("not_found") || w.contains("no supported stream") || w.contains("did not take the sound")
    }

    /// Whether this Mac encodes AAC (AudioToolbox's encoder).
    public static var aacAvailable: Bool { AACEncoder() != nil }

    /// What a Cast receiver gets: AAC where it can be encoded, else WAV. Both are in the Default Media Receiver's list.
    public static func forCast(aac: Bool) -> Format { Format(aac ? .adts : .wav) }

    /// The MIME types of a renderer's GetProtocolInfo Sink, lowercased, with their parameters.
    static func sinkMimes(_ sink: [String]) -> [String] {
        sink.compactMap { p in
            let parts = p.trimmingCharacters(in: .whitespaces).split(separator: ":", maxSplits: 3,
                                                                     omittingEmptySubsequences: false)
            guard parts.count >= 3, parts[0].lowercased() == "http-get" else { return nil }
            return parts[2].trimmingCharacters(in: .whitespaces).lowercased()
        }
    }

    /// Whether an L16 entry takes 48 kHz stereo: no rate named, or 48000; no channels named, or 2.
    static func l16Takes(_ mime: String) -> Bool {
        var ok = true
        for p in mime.split(separator: ";").dropFirst() {
            let kv = p.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard kv.count == 2 else { continue }
            if kv[0] == "rate" && kv[1] != "48000" { ok = false }
            if kv[0] == "channels" && kv[1] != "2" { ok = false }
        }
        return ok
    }

    /// The format for a DLNA renderer from what it says it plays: LPCM first (no encoding, every DLNA audio renderer
    /// must take it), then WAV, then AAC in ADTS. A renderer that said nothing gets LPCM; one that takes none of them
    /// (MP3 only) is told so.
    public static func forDLNA(_ sink: [String], aac: Bool) throws -> Format {
        let mimes = sinkMimes(sink)
        // Nothing said, or "anything" (`*`, `audio/*`): LPCM, which every DLNA audio renderer must take.
        if mimes.isEmpty || mimes.contains(where: { $0 == "*" || $0.hasPrefix("audio/*") }) { return Format(.l16) }
        let base = { (m: String) in String(m.split(separator: ";").first ?? "").trimmingCharacters(in: .whitespaces) }
        if mimes.contains(where: { base($0) == "audio/l16" && l16Takes($0) }) { return Format(.l16) }
        for wav in ["audio/wav", "audio/x-wav", "audio/wave"] where mimes.contains(where: { base($0) == wav }) {
            return Format(.wav, mime: wav)
        }
        if aac {
            for a in ["audio/aac", "audio/vnd.dlna.adts", "audio/x-aac", "audio/aacp"]
            where mimes.contains(where: { base($0) == a }) {
                return Format(.adts, mime: a)
            }
        }
        throw TVError("it takes none of the live sound formats this Mac sends (LPCM, WAV or AAC)")
    }

    /// Whether a renderer plays sound and nothing to look at: a speaker.
    public static func sinkIsSpeaker(_ sink: [String]) -> Bool {
        let mimes = sinkMimes(sink)
        return mimes.contains { $0.hasPrefix("audio/") }
            && !mimes.contains { $0.hasPrefix("video/") || $0.hasPrefix("image/") }
    }

    /// A WAV header for a stream with no end: the sizes at their largest, as live WAV streams have them.
    public static func wavHeader() -> Data {
        var h = Data()
        func le32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { h.append(contentsOf: $0) } }
        func le16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { h.append(contentsOf: $0) } }
        h.append(contentsOf: Array("RIFF".utf8))
        le32(UInt32.max)
        h.append(contentsOf: Array("WAVEfmt ".utf8))
        le32(16)
        le16(1)
        le16(2)
        le32(48_000)
        le32(48_000 * 4)
        le16(4)
        le16(16)
        h.append(contentsOf: Array("data".utf8))
        le32(UInt32.max) // unknown: a finite size would end a renderer that honours it after about 6 h
        return h
    }
}

/// One live stream: the capture hands it PCM (`push`), every fetch of its link gets what comes next.
public final class LiveStream: LiveFeed, @unchecked Sendable {
    public let format: LiveSound.Format
    private let lock = NSLock()
    private var listeners: [LiveListener] = []
    private let aac: AACEncoder?
    private var bytes: UInt64 = 0
    private var closed = false

    public init(_ format: LiveSound.Format) throws {
        self.format = format
        if format.kind == .adts {
            guard let e = AACEncoder() else { throw TVError("this Mac has no AAC encoder") }
            aac = e
        } else {
            aac = nil
        }
    }

    public var mime: String { format.mime }
    public var dlnaFeatures: String { format.dlnaFeatures }

    public func listen() -> LiveListener {
        let l = LiveListener(head: format.kind == .wav ? LiveSound.wavHeader() : Data())
        l.onClose = { [weak self, weak l] in
            guard let self, let l else { return }
            self.lock.withLock { self.listeners.removeAll { $0 === l } }
        }
        let closedNow = lock.withLock { () -> Bool in
            if !closed { listeners.append(l) }
            return closed
        }
        if closedNow { l.close() }
        return l
    }

    /// How many fetch it now, and what went out.
    public func stats() -> [String: Any] {
        lock.withLock { ["listeners": listeners.count, "bytes": bytes, "format": format.mime] }
    }

    /// 16-bit little-endian interleaved stereo at 48 kHz, its first sample captured at `ptsUS`.
    public func push(_ pcm: Data, ptsUS: UInt64) {
        let ls = lock.withLock { listeners }
        guard !ls.isEmpty else { return }
        var pieces: [Data] = []
        switch format.kind {
        case .wav: pieces = [pcm]
        case .l16:
            var be = pcm
            be.withUnsafeMutableBytes { (p: UnsafeMutableRawBufferPointer) in
                var i = 0
                while i + 1 < p.count {
                    p.swapAt(i, i + 1)
                    i += 2
                }
            }
            pieces = [be]
        case .adts:
            pieces = lock.withLock { aac?.push(pcm, ptsUS: ptsUS) ?? [] }.map { Data($0.frame) }
        }
        for p in pieces {
            for l in ls { l.put(p) }
            lock.withLock { bytes += UInt64(p.count * ls.count) }
        }
    }

    /// The end: every fetch ends.
    public func close() {
        let ls = lock.withLock { () -> [LiveListener] in
            closed = true
            defer { listeners = [] }
            return listeners
        }
        for l in ls { l.close() }
    }
}

/// This Mac's sound on a speaker that fetches it: a `MirrorLink` whose sound goes into a live stream, which the
/// speaker is told to play (`play`, once the capture runs: a Chromecast answers the LOAD only once it has sound).
/// The speaker stopped on its side (or taken by another app) ends it; `stop` stops the speaker.
public final class LiveSoundLink: MirrorLink, @unchecked Sendable {
    public let picture: MirrorPicture? = nil
    public let sound: MirrorSound? = .pcm(frameMs: 5)
    public var onKeyframe: (() -> Void)?
    public var onEnd: ((String) -> Void)?
    public let device: Device
    public let stream: LiveStream
    public let url: String
    private let server: FileServer
    private let token: String
    private let title: String
    private let lock = NSLock()
    private var session: TVSession?
    private var stopping = false
    /// play() took: an end from the speaker is told by onEnd from now on.
    private var started = false

    /// The format for `d` (a DLNA renderer's by what it lists, AAC or WAV for Cast), the stream shared with it.
    public init(_ d: Device, server: FileServer, me: String, title: String) throws {
        device = d
        let aac = LiveSound.aacAvailable
        let format = d.kind == .dlna ? try LiveSound.forDLNA(d.sink, aac: aac) : LiveSound.forCast(aac: aac)
        stream = try LiveStream(format)
        self.server = server
        token = server.shareLive(stream, client: d.address)
        url = server.url(host: me, token: token, name: format.file)
        self.title = title
    }

    /// The speaker is told to play the stream; returns its session once it took it (volume and the end go through
    /// it).
    @discardableResult
    public func play() throws -> TVSession {
        guard !lock.withLock({ stopping }) else { throw TVError("stopped before \(device.name) played") }
        var m = Media()
        m.url = url
        m.mime = stream.format.mime
        m.title = title
        m.ours = true
        let onState: StateSink = { [weak self] _, v in
            guard let self, case let .mediaState(state) = v, state.state == "stopped" else { return }
            // Before play() returned, an end is play()'s to tell (it throws); after, it ends the link.
            let mine = self.lock.withLock { !self.stopping && self.started }
            if mine { self.end(state.reason ?? "receiver") }
        }
        do {
            let s = device.kind == .dlna ? try DLNA.playLive(device, m, format: stream.format, onState: onState)
                : try CastV2.playLive(device, m, onState: onState)
            // Stopped (or the capture ended) while the speaker took the link: it does not keep playing a dead one.
            let (late, over) = lock.withLock { () -> (Bool, Bool) in
                session = s
                let over = s.ended
                if !stopping && !over { started = true }
                return (stopping, over)
            }
            if late {
                _ = s.ask(.stop)
                close()
                throw TVError("stopped before \(device.name) played")
            }
            // Over already (the speaker answered the LOAD with an end): nothing plays.
            if over {
                close()
                throw TVError("\(device.name) did not play this Mac's sound: \(s.state.detail ?? s.state.reason ?? "it stopped")")
            }
            log("tv: \(device.name) plays this Mac's sound (\(stream.format.mime), about "
                + "\((device.kind == .dlna ? LiveSound.dlnaMs : LiveSound.castHTTPMs) / 1000) s behind)")
            return s
        } catch {
            close()
            throw error
        }
    }

    public var tvSession: TVSession? { lock.withLock { session } }

    private func end(_ why: String) {
        close()
        onEnd?(why == "sender" ? "receiver" : why)
    }

    private func close() {
        stream.close()
        server.unshare(token)
    }

    public func video(_ annexB: Data, key: Bool, ptsUS: UInt64) {}

    public func audio(_ frame: Data, ptsUS: UInt64) {
        stream.push(frame, ptsUS: ptsUS)
    }

    public func stats() -> [String: Any] {
        var s = stream.stats()
        s["way"] = "http"
        s["delay_ms"] = device.kind == .dlna ? LiveSound.dlnaMs : LiveSound.castHTTPMs
        return s
    }

    public func stop() {
        let s = lock.withLock { () -> TVSession? in
            stopping = true
            return session
        }
        _ = s?.ask(.stop)
        close()
    }
}

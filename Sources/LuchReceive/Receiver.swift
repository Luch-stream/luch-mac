// The macOS receiver: announces itself as `_luch._tcp`, speaks the JSON control channel, and runs one
// mirror session at a time.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto
import VideoToolbox
import dnssd

/// Anything that plays the session's audio. Kept out of this module so the receiver builds for
/// platforms without libopus (the iOS app starts video-only).
public protocol AudioSink: AnyObject {
    func start()
    func stop()
}

/// Sockets and the Bonjour registration run on their own queues, so the value may cross threads;
/// its mutable pieces are either write-once or guarded by the control server.
public final class Receiver: @unchecked Sendable {
    public let name: String
    public let id: String
    public var accepting = true
    /// Provided by the app: it decides whether audio is played at all.
    public var makeAudio: ((Int32) -> AudioSink?)?
    /// Codecs this receiver advertised in its welcome.
    public let audioCodecs: [String]
    /// The audio codec the current sender chose; nil when it sends no sound.
    /// Written by the control server when a sender starts; read by the app to pick a decoder.
    public fileprivate(set) var audioCodec: String?
    /// The codec the person chose in settings; nil keeps the hardware order.
    private let videoPreference: String?

    /// Called when a session starts or ends, for the window title and the menu.
    public var onSession: ((String?) -> Void)?
    public var onStats: ((VideoSession.Stats) -> Void)?
    public var onError: ((String) -> Void)?

    private let sink: VideoSink
    private let server: ControlServer

    /// `audioCodecs` is what this device can play: Opus by default, raw PCM where no decoder exists.
    /// `videoPreference` is the codec chosen in settings; nil keeps the hardware order.
    /// `port` is the control port to try first (any free one when taken; 0 for any); `announce` false keeps it off
    /// Bonjour, for tests that reach it by address.
    public init(
        name: String, sink: VideoSink, audioCodecs: [String] = ["audio/opus"],
        videoPreference: String? = nil, port: UInt16 = Proto.controlPort, announce: Bool = true,
        id: String? = nil
    ) {
        self.name = name
        self.id = id ?? ReceiveCaps.identifier()
        self.audioCodecs = audioCodecs
        self.videoPreference = videoPreference
        self.sink = sink
        self.server = ControlServer(
            name: name, id: self.id, sink: sink, audioCodecs: audioCodecs,
            videoPreference: videoPreference, port: port, announce: announce)
        server.owner = self
    }

    /// Ends the current session but keeps discovery alive: the sender is told to stop and the
    /// device stays visible to senders, unlike recreating the whole receiver.
    public func stopSession() {
        server.stopSession()
    }

    public func start() throws {
        try server.start()
    }

    /// The control port it listens on, once started.
    public var port: UInt16 { server.port }

    public func stop() {
        server.stop()
    }

    /// The picture broke on our side: ask the sender for a keyframe.
    public func requestKeyframe() {
        server.requestKeyframe()
    }

    func sessionStarted(_ sender: String) { onSession?(sender) }
    func sessionEnded() { onSession?(nil) }
    func failed(_ message: String) { onError?(message) }
}

/// One control connection from a sender.
/// Guarded by its own socket; the Bonjour callbacks run on another thread and only touch it through
/// the methods that serialise their work.
final class Control: @unchecked Sendable {
    let fd: Int32
    private let lock = NSLock()
    var mirroredID: String?
    /// The name the sender gave in its hello, so a panel can say whose screen this is.
    var senderName: String?

    init(fd: Int32) { self.fd = fd }

    func send(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else {
            log("viewer: could not serialise \(object.keys)")
            return
        }
        var line = data
        line.append(0x0A)
        lock.lock()
        defer { lock.unlock() }
        _ = line.withUnsafeBytes { raw in
            Darwin.send(fd, raw.baseAddress, raw.count, MSG_NOSIGNAL)
        }
    }

    func close() { Darwin.close(fd) }
}

/// Lives across threads: the Bonjour callbacks, the session's reader and the app all hold it.
/// Its mutable state is reached from one place at a time, which is what the annotation records.
final class ControlServer: @unchecked Sendable {
    weak var owner: Receiver?

    private let name: String
    private let id: String
    private let sink: VideoSink
    private let videoPreference: String?
    private var listenFD: Int32 = -1
    private var running = true
    private var session: VideoSession?
    private var audio: AudioSink?
    private var current: Control?
    private var statsThread: Thread?
    private var idleSeconds = 0
    private var lastMessageAt = Date()
    private var askedKeyframe = false
    private var registerRef: DNSServiceRef?
    private let wantedPort: UInt16
    private let announce: Bool
    private(set) var port: UInt16 = 0

    private let audioCodecs: [String]

    init(
        name: String, id: String, sink: VideoSink, audioCodecs: [String],
        videoPreference: String? = nil, port: UInt16 = Proto.controlPort, announce: Bool = true
    ) {
        self.wantedPort = port
        self.announce = announce
        self.name = name
        self.id = id
        self.sink = sink
        self.audioCodecs = audioCodecs
        self.videoPreference = videoPreference
    }

    func start() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = wantedPort.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY
        var bound = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if bound != 0 {
            addr.sin_port = 0
            bound = withUnsafePointer(to: &addr) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard bound == 0, listen(fd, 8) == 0 else {
            Darwin.close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        let port = actual.sin_port.bigEndian
        listenFD = fd
        self.port = port
        log("viewer: listening on control port \(port)")
        if announce { advertise(port: port) }
        Thread.detachNewThread { [weak self] in self?.acceptLoop() }
    }

    func stop() {
        running = false
        endSession()
        if listenFD >= 0 {
            Darwin.close(listenFD)
            listenFD = -1
        }
        if let ref = registerRef {
            DNSServiceRefDeallocate(ref)
            registerRef = nil
        }
    }

    // MARK: - discovery

    private func advertise(port: UInt16) {
        var txt: [UInt8] = []
        let entries = [
            "v=\(LuchProto.Proto.version)", "id=\(id)", "name=\(name)", "model=\(ReceiveCaps.model())",
            "dec=\(ReceiveCaps.shortDecoderNames(ReceiveCaps.videoDecoders()))",
        ]
        for entry in entries {
            let bytes = Array(entry.utf8)
            txt.append(UInt8(bytes.count))
            txt.append(contentsOf: bytes)
        }
        let context = Unmanaged.passUnretained(self).toOpaque()
        let error = txt.withUnsafeBufferPointer { buffer in
            DNSServiceRegister(
                &registerRef, 0, 0, name, Proto.receiverType, nil, nil,
                port.bigEndian, UInt16(buffer.count), buffer.baseAddress,
                { _, flags, err, regName, regType, _, ctx in
                    let text = regName.map { String(cString: $0) } ?? "?"
                    let kind = regType.map { String(cString: $0) } ?? "?"
                    log("viewer: bonjour reply err=\(err) name=\(text) type=\(kind) ctx=\(ctx != nil)")
                }, context)
        }
        if error != kDNSServiceErr_NoError {
            logFailure("viewer", "bonjour register failed: \(error)")
        } else if let ref = registerRef {
            log("viewer: advertised \(Proto.receiverType) as \(name) on port \(port)")
            DispatchQueue.global(qos: .utility).async {
                _ = DNSServiceProcessResult(ref)
            }
        }
    }

    // MARK: - connections

    private func acceptLoop() {
        while running, listenFD >= 0 {
            var addr = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &addr) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(listenFD, $0, &length)
                }
            }
            guard client >= 0 else { continue }
            var noSigPipe: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            let control = Control(fd: client)
            Thread.detachNewThread { [weak self] in self?.serve(control) }
        }
    }

    private func serve(_ control: Control) {
        var pending = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while running {
            let n = recv(control.fd, &buffer, buffer.count, 0)
            if n <= 0 { break }
            pending.append(contentsOf: buffer[0..<n])
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = pending[pending.startIndex..<newline]
                pending.removeSubrange(pending.startIndex...newline)
                guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
                else { continue }
                if !handle(object, control) {
                    control.close()
                    return
                }
            }
        }
        if current === control { endSession() }
        control.close()
    }

    /// Returns false when the connection should close.
    private func handle(_ message: [String: Any], _ control: Control) -> Bool {
        lastMessageAt = Date()
        switch message["t"] as? String {
        case "hello":
            let sender = message["name"] as? String ?? "sender"
            control.senderName = sender
            log("viewer: hello from \(sender)")
            let welcome = ReceiveCaps.welcome(
                name: name, id: id, accepting: owner?.accepting ?? true, audioCodecs: audioCodecs,
                videoPreference: videoPreference)
            log("viewer: welcome with \(welcome["bench"] ?? "no bench")")
            control.send(welcome)
        case "start":
            let video = message["video"] as? [String: Any] ?? [:]
            let codecText = video["codec"] as? String ?? "video/avc"
            // If the codec is not one this device has, say so instead of showing a frozen picture.
            let audioCodec = (message["audio"] as? [String: Any])?["codec"] as? String
            owner?.audioCodec = audioCodec
            if let refused = refuseCodec(video: codecText, audio: audioCodec) {
                control.send([
                    "t": "error", "code": "codec", "detail": refused, "for": "start",
                ])
                owner?.onError?("Кодек \(refused) не поддерживается — нужен другой")
                return true
            }
            let width = (video["width"] as? NSNumber)?.intValue ?? 1920
            let height = (video["height"] as? NSNumber)?.intValue ?? 1080
            let fps = (video["fps"] as? NSNumber)?.intValue ?? 60
            endSession()
            do {
                let session = try VideoSession(
                    width: width, height: height, fps: fps,
                    codec: AnnexB.Codec(mime: codecText) ?? .avc, sink: sink)
                session.onNeedsKeyframe = { [weak control] in control?.send(["t": "keyframe"]) }
                self.session = session
                self.current = control
                control.mirroredID = message["mode"] as? String
                control.send([
                    "t": "ready", "video_port": Int(session.videoPort),
                    "audio_port": Int(session.audioPort),
                ])
                session.start()
                if session.audioSocket >= 0, let audio = owner?.makeAudio?(session.audioSocket) {
                    audio.start()
                    self.audio = audio
                }
                startStats()
                owner?.sessionStarted(senderName(from: control))
                log("viewer: start \(width)x\(height)@\(fps) \(codecText)")
            } catch {
                control.send(["t": "error", "code": "start_failed", "detail": "\(error)"])
                owner?.failed("could not open the media sockets")
                return false
            }
        case "ping":
            control.send(["t": "pong"])
        case "stop":
            if current === control { endSession() }
        case "bye":
            if current === control { endSession() }
            return false
        default:
            break
        }
        return true
    }

    /// What this device cannot decode, or nil when both codecs are fine.
    private func refuseCodec(video: String, audio: String?) -> String? {
        guard AnnexB.Codec(mime: video) != nil, ReceiveCaps.videoDecoders().contains(video) else {
            return video
        }
        if let audio, !audioCodecs.contains(audio) { return audio }
        return nil
    }

    private func senderName(from control: Control) -> String {
        control.senderName ?? control.mirroredID ?? "sender"
    }

    func stopSession() {
        if let control = current {
            control.send(["t": "stop"])
        }
        endSession()
    }

    func requestKeyframe() {
        current?.send(["t": "keyframe"])
    }

    // MARK: - session

    private func startStats() {
        guard statsThread == nil else { return }
        let thread = Thread { [weak self] in
            while self?.running == true, let server = self, server.session != nil {
                Thread.sleep(forTimeInterval: 1)
                guard let session = server.session, let control = server.current else { break }
                let stats = session.takeStats()
                server.owner?.onStats?(stats)

                // The sender speaks every second; four quiet seconds mean it is gone, even if the
                // socket close never reached us.
                if Date().timeIntervalSince(server.lastMessageAt) > 4 {
                    log("viewer: no word from the sender for 4 s, ending the session")
                    server.endSession()
                    return
                }
                // Silence watchdog: ask for a keyframe first, give up only after ten quiet seconds.
                if stats.fps == 0 {
                    server.idleSeconds += 1
                    if server.idleSeconds == 5, !server.askedKeyframe {
                        server.askedKeyframe = true
                        control.send(["t": "keyframe"])
                        log("viewer: quiet for 5 s, asked for a keyframe")
                    }
                    if server.idleSeconds >= 10 {
                        log("viewer: the sender went quiet, ending the session")
                        server.endSession()
                        return
                    }
                } else {
                    server.idleSeconds = 0
                    server.askedKeyframe = false
                }
                if stats.fps > 0, stats.decodeMs > 0 {
                    // Remember what this Mac really measured, so the next welcome carries a benchmark.
                    UserDefaults.standard.set(stats.decodeMs, forKey: "decode.\(session.codecMime)")
                }
                control.send([
                    "t": "stats", "decode_ms": (stats.decodeMs * 10).rounded() / 10,
                    "fps": Int(stats.fps), "lost": stats.lost, "dropped": stats.dropped,
                    "decoder": stats.decoder,
                ])
            }
            self?.statsThread = nil
        }
        statsThread = thread
        thread.start()
    }

    private func endSession() {
        audio?.stop()
        audio = nil
        session?.stop()
        session = nil
        current = nil
        owner?.sessionEnded()
    }
}

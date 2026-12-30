// The macOS receiver: announces itself as `_luch._tcp`, speaks the JSON control channel, and runs one
// mirror session at a time. With a ReceiverTrust it is a v1 receiver (PROTOCOL.md 3a), as the TV, luch-recv and the
// Windows receiver are: a TLS port announced as TXT `tls`, where a sender pairs once with the code shown here and is
// let in by its certificate afterwards, and media sealed with a key of each session; the plain port stays for older
// senders, each connection allowed here by the person. Without one (the iOS app for now) it is the v0 receiver it was.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto
import Network
import VideoToolbox
import dnssd

/// Anything that plays the session's audio. Kept out of this module so the receiver builds for
/// platforms without libopus (the iOS app starts video-only).
public protocol AudioSink: AnyObject {
    func start()
    func stop()
    /// The playout's numbers for the receiver's `stats` (`audio`); nil when it keeps none.
    var stats: [String: Any]? { get }
}

extension AudioSink {
    public var stats: [String: Any]? { nil }
}

/// Sockets and the Bonjour registration run on their own queues, so the value may cross threads;
/// its mutable pieces are either write-once or guarded by the control server.
public final class Receiver: @unchecked Sendable {
    public let name: String
    public let id: String
    public var accepting = true
    /// The certificate of the sender whose screen the person here asked for (PROTOCOL.md 4n): it takes the screen from
    /// another one without a question, and is let in while `accepting` is off.
    public var asked: [UInt8]?
    /// Provided by the app: it decides whether audio is played at all.
    /// Given the session's sound: from the sender only, opened with the session's key (AudioInput); a sink that is
    /// not made leaves it to the receiver to close.
    public var makeAudio: ((AudioInput) -> AudioSink?)?
    /// Codecs this receiver advertised in its welcome.
    public let audioCodecs: [String]
    /// The audio codec the current sender chose; nil when it sends no sound.
    /// Written by the control server when a sender starts; read by the app to pick a decoder.
    public fileprivate(set) var audioCodec: String?
    /// The codec the person chose in settings; nil keeps the hardware order.
    private let videoPreference: String?

    /// Called when a session starts or ends, for the window title and the menu.
    public var onSession: ((String?) -> Void)?
    /// The session that started is sound only (`start` with mode "audio"): nothing will be shown.
    public private(set) var soundOnly = false
    public var onStats: ((VideoSession.Stats) -> Void)?
    public var onError: ((String) -> Void)?
    /// Sound and no picture (PROTOCOL.md 4): why, and the sender's name, to say over the picture; nil takes the words
    /// down (the picture came, or the session ended or was replaced). Called in order, on the receiver's threads.
    public var onNoPicture: ((NoPicture.Why?, String) -> Void)?
    /// A sender paired with this receiver (its name).
    public var onPaired: ((String) -> Void)?
    /// This receiver driving the sender (PROTOCOL.md 4i): the window or the screen feeds it what the person does.
    public let input = ReceiverInput()

    private let sink: VideoSink
    private let server: ControlServer

    /// `audioCodecs` is what this device can play: Opus by default, raw PCM where no decoder exists.
    /// `videoPreference` is the codec chosen in settings; nil keeps the hardware order.
    /// `port` is the control port to try first (any free one when taken; 0 for any); `announce` false keeps it off
    /// Bonjour, for tests that reach it by address. `trust`: the TLS port, pairing and sealed media (v1); nil: v0 only.
    public init(
        name: String, sink: VideoSink, audioCodecs: [String] = ["audio/opus"],
        videoPreference: String? = nil, port: UInt16 = Proto.controlPort, announce: Bool = true,
        id: String? = nil, trust: ReceiverTrust? = nil, inputDevices: [String] = [], touchPoints: Int = 0
    ) {
        self.name = name
        self.id = id ?? ReceiveCaps.identifier()
        self.audioCodecs = audioCodecs
        self.videoPreference = videoPreference
        self.sink = sink
        self.server = ControlServer(
            name: name, id: self.id, sink: sink, audioCodecs: audioCodecs,
            videoPreference: videoPreference, port: port, announce: announce, trust: trust,
            inputDevices: inputDevices, touchPoints: touchPoints)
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

    /// The TLS port, once started; 0 without one (v0 only).
    public var tlsPort: UInt16 { server.tlsPort }

    /// SHA-256 of this receiver's certificate, which a paired sender pins; nil without TLS.
    public var fingerprint: [UInt8]? { server.trust?.certificate?.fp }

    /// The senders paired with this receiver, the most recently used first.
    public var paired: [Gate.Sender] { server.trust?.gate.paired ?? [] }

    /// Forgets a paired sender by its fingerprint, id or name, all with nil; how many went.
    @discardableResult
    public func forget(_ who: String?) -> Int { server.trust?.gate.forget(who) ?? 0 }

    /// The key this receiver asks for a sender's screen with (PROTOCOL.md 4n); nil without its TLS port, where the
    /// sender would come.
    public var identity: SecIdentity? { tlsPort > 0 ? server.trust?.certificate?.identity : nil }

    /// Whether the sender with this certificate is shown now.
    public func shows(_ fp: [UInt8]) -> Bool { server.showing()?.1.fp == fp }

    public func stop() {
        server.stop()
    }

    /// The picture broke on our side: ask the sender for a keyframe.
    public func requestKeyframe() {
        server.requestKeyframe()
    }

    func sessionStarted(_ sender: String, soundOnly: Bool) {
        self.soundOnly = soundOnly
        onSession?(sender)
    }
    func sessionEnded() { onSession?(nil) }
    func failed(_ message: String) { onError?(message) }
}

/// One control connection from a sender, over either port.
/// Its link is written from the connection's thread and the stats thread; the lock keeps whole lines together.
extension Receiver {
    /// The sound's part of `stats`: the playout's own numbers (`audio`), `audio_latency_ms` from arrival to ear as on
    /// every receiver, and `audio_after_video_ms`, how far the sound trails the picture. The picture is shown as soon
    /// as it is decoded, so that is the sound's arrival to ear less the decode time (PROTOCOL.md 3, 4).
    static func soundStats(_ audio: [String: Any], decodeMs: Double) -> [String: Any] {
        var out: [String: Any] = ["audio": audio]
        if let ms = audio["audio_ms_p50"] as? Double {
            out["audio_latency_ms"] = Int(ms.rounded())
            out["audio_after_video_ms"] = Int(max(0, ms - decodeMs).rounded())
        }
        return out
    }
}

final class Control: @unchecked Sendable {
    let link: ReceiverLink
    /// SHA-256 of the sender's certificate: a TLS connection's; nil on the plain port.
    let fp: [UInt8]?
    /// The sender's address, which refusals count against.
    let address: String
    private let lock = NSLock()
    var mirroredID: String?
    /// The picture of this connection's running show, for a start again within it (StartAgain).
    var picture: StartAgain.Picture?
    /// The name the sender gave in its hello, so a panel can say whose screen this is.
    var senderName: String?
    /// The id the sender gave in its hello; a sender pairing again under it replaces its old key.
    var senderID: String?
    /// "input" in the hello's `want`: the sender can be driven from here (PROTOCOL.md 4i).
    var wantsInput = false
    /// The hello's `app`: which sender it is ("luch/0.1 (macos)", "luchd/0.5").
    var senderApp: String?
    var greeted = false
    /// Let in: paired (TLS), allowed here (plain), or any sender at all (a receiver without trust).
    var allowed = false
    /// The question about a plain sender, while it is up: what takes it down, and until when it waits.
    var asking: (@Sendable () -> Void)?
    var askingUntil = Date.distantFuture
    /// The question of `asking` counts in the gate until it is over.
    var holdsPrompt = false
    var secure: Bool { fp != nil }

    init(link: ReceiverLink, fp: [UInt8]?, address: String) {
        self.link = link
        self.fp = fp
        self.address = address
    }

    func send(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else {
            log("viewer: could not serialise \(object.keys)")
            return
        }
        var line = data
        line.append(0x0A)
        lock.lock()
        defer { lock.unlock() }
        _ = link.write(line)
    }

    func close() { link.close() }
}

/// What anyone may send before being let in (PROTOCOL.md 3).
private let free: Set<String> = ["hello", "ping", "pong", "bye", "error"]
/// How long a question waits for its answer, and the person has to type the code on the sender (PROTOCOL.md 3a).
let askSeconds: TimeInterval = 60
let codeSeconds: TimeInterval = 120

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
    /// The session, its sound, its connection and its key change on the connections' threads, the stats thread and
    /// the app's: always together, under `state`.
    private let state = NSLock()
    private var session: VideoSession?
    private var audio: AudioSink?
    private var current: Control?
    /// The pairing asked about here now: the sender's key and its connection's inbox, so that the same sender asking
    /// again (its app restarted, its connection lost) takes the question over instead of being told to wait.
    private var pairingUp: (fp: String, inbox: Inbox)?
    private var statsThread: Thread?
    private var idleSeconds = 0
    private var lastMessageAt = Date()
    private var askedKeyframe = false
    /// The announcement, one registration per interface it goes out on (by DNS-SD's index). On `bonjourQueue`.
    private var registerRefs: [UInt32: DNSServiceRef] = [:]
    /// Follows the interfaces coming and going: the announcement follows them (announceOn). On `bonjourQueue`.
    private var pathMonitor: NWPathMonitor?
    /// And every half minute: an interface that comes without the path changing (Internet Sharing's bridge switched
    /// on, a second network) is announced on too. On `bonjourQueue`.
    private var recheck: DispatchSourceTimer?
    private let bonjourQueue = DispatchQueue(label: "luch.viewer.bonjour")
    private let wantedPort: UInt16
    private let announce: Bool
    private(set) var port: UInt16 = 0
    let trust: ReceiverTrust?
    private var tlsListener: NWListener?
    private(set) var tlsPort: UInt16 = 0
    /// What the window or the screen captures for the sender (the welcome's `input`); empty: nothing.
    private let inputDevices: [String]
    private let touchPoints: Int

    private let audioCodecs: [String]

    init(
        name: String, id: String, sink: VideoSink, audioCodecs: [String],
        videoPreference: String? = nil, port: UInt16 = Proto.controlPort, announce: Bool = true,
        trust: ReceiverTrust? = nil, inputDevices: [String] = [], touchPoints: Int = 0
    ) {
        self.inputDevices = inputDevices
        self.touchPoints = touchPoints
        self.wantedPort = port
        self.announce = announce
        self.name = name
        self.id = id
        self.sink = sink
        self.audioCodecs = audioCodecs
        self.videoPreference = videoPreference
        self.trust = trust
    }

    func start() throws {
        // Both families on one socket (PROTOCOL.md 2): an IPv6-only network, and Apple's peer-to-peer Wi-Fi, reach
        // this Mac at an IPv6 address.
        guard
            let (fd, port) = dualStackSocket(type: SOCK_STREAM, port: wantedPort, reuse: true)
                ?? dualStackSocket(type: SOCK_STREAM, port: 0, reuse: true)
        else { throw POSIXError(.EADDRINUSE) }
        listenFD = fd
        self.port = port
        log("viewer: listening on control port \(port)")
        if let trust, trust.certificate != nil {
            do {
                try listenTLS(trust)
            } catch {
                // Older senders still get the plain port; a paired one refuses it, as it should.
                logFailure("viewer", "no TLS port, older senders only: \(error)")
            }
        }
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
        tlsListener?.cancel()
        tlsListener = nil
        // On the queue its replies come in on, as DNS-SD wants it.
        bonjourQueue.async { [self] in
            pathMonitor?.cancel()
            pathMonitor = nil
            recheck?.cancel()
            recheck = nil
            for ref in registerRefs.values { DNSServiceRefDeallocate(ref) }
            registerRefs = [:]
        }
    }

    // MARK: - discovery

    /// The TXT record of PROTOCOL.md 1a: `tls` says this receiver speaks v1 there.
    static func txt(id: String, name: String, model: String, decoders: String, tlsPort: UInt16) -> [String] {
        var entries = [
            "v=\(LuchProto.Proto.version)", "id=\(id)", "name=\(name)", "model=\(model)", "dec=\(decoders)",
        ]
        if tlsPort > 0 { entries.append("tls=\(tlsPort)") }
        return entries
    }

    /// The families the plain port takes (its socket's: IPv6 dual-stack, or IPv4 alone where IPv6 is off).
    private var listens: Listens {
        var ss = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let ok = withUnsafeMutablePointer(to: &ss) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listenFD, $0, &len) }
        }
        return ok == 0 && Int32(ss.ss_family) == AF_INET ? .ipv4 : .both
    }

    /// The DNS-SD interface indexes the announcement goes out on (PROTOCOL.md 2, `announceAddresses`): every LAN
    /// interface with an address of a family the receiver listens on, never a container's or virtual machine's
    /// bridge or a VPN (Internet Sharing's bridge100 is a LAN: its clients find this Mac there), and Apple's
    /// peer-to-peer Wi-Fi as DNS-SD names it (kDNSServiceInterfaceIndexP2P). The host's own A and AAAA records are
    /// mDNSResponder's: it answers on each interface with that interface's addresses, so an interface left out here
    /// gives no address of this receiver; which families it announces there is not this app's to choose.
    static func announceOn(_ ifaces: [AnnounceInterface], listens: Listens) -> [UInt32] {
        var out: [UInt32] = []
        for a in announceAddresses(ifaces, listens: listens, only: nil) {
            let index =
                isPeerToPeer(a.interface)
                ? UInt32(kDNSServiceInterfaceIndexP2P)
                : ifaces.first { $0.name == a.interface }?.index ?? 0
            if index != 0, !out.contains(index) { out.append(index) }
        }
        return out
    }

    private func advertise(port: UInt16) {
        let listens = self.listens
        bonjourQueue.async { [self] in
            reannounce(port: port, listens: listens)
            // Wi-Fi joined or left, a cable, a VPN: the interfaces are looked at again (and every half minute).
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] _ in self?.reannounce(port: port, listens: listens) }
            monitor.start(queue: bonjourQueue)
            pathMonitor = monitor
            let timer = DispatchSource.makeTimerSource(queue: bonjourQueue)
            timer.schedule(deadline: .now() + 30, repeating: 30)
            timer.setEventHandler { [weak self] in self?.reannounce(port: port, listens: listens) }
            timer.resume()
            recheck = timer
        }
    }

    /// Registers on the interfaces `announceOn` gives now and lets go of the others. On `bonjourQueue`.
    private func reannounce(port: UInt16, listens: Listens) {
        guard running else { return }
        let want = Self.announceOn(announceInterfaces(), listens: listens)
        for (index, ref) in registerRefs where !want.contains(index) {
            DNSServiceRefDeallocate(ref)
            registerRefs[index] = nil
            log("viewer: no longer advertised on interface \(index)")
        }
        for index in want where registerRefs[index] == nil {
            if let ref = register(port: port, on: index) { registerRefs[index] = ref }
        }
    }

    /// One registration of the announcement on DNS-SD's interface `index`. On `bonjourQueue`.
    private func register(port: UInt16, on index: UInt32) -> DNSServiceRef? {
        var txt: [UInt8] = []
        let entries = Self.txt(
            id: id, name: name, model: ReceiveCaps.model(),
            decoders: ReceiveCaps.shortDecoderNames(ReceiveCaps.videoDecoders()), tlsPort: tlsPort)
        for entry in entries {
            let bytes = Array(entry.utf8)
            txt.append(UInt8(bytes.count))
            txt.append(contentsOf: bytes)
        }
        let p2p = index == UInt32(kDNSServiceInterfaceIndexP2P)
        var ref: DNSServiceRef?
        let error = txt.withUnsafeBufferPointer { buffer in
            DNSServiceRegister(
                // IncludeP2P on Apple's peer-to-peer Wi-Fi alone: a device with no router in common finds it there.
                &ref, p2p ? DNSServiceFlags(kDNSServiceFlagsIncludeP2P) : 0, index, name, Proto.receiverType,
                nil,
                nil,
                port.bigEndian, UInt16(buffer.count), buffer.baseAddress,
                { _, flags, err, regName, regType, _, ctx in
                    let text = regName.map { String(cString: $0) } ?? "?"
                    let kind = regType.map { String(cString: $0) } ?? "?"
                    log("viewer: bonjour reply err=\(err) name=\(text) type=\(kind) ctx=\(ctx != nil)")
                }, nil)
        }
        guard error == kDNSServiceErr_NoError, let ref else {
            logFailure("viewer", "bonjour register on interface \(index) failed: \(error)")
            return nil
        }
        log(
            "viewer: advertised \(Proto.receiverType) as \(name) on port \(port)"
                + (tlsPort > 0 ? ", TLS on \(tlsPort)" : "") + " on interface \(p2p ? "p2p" : String(index))")
        // Its replies come in on a queue of its own: no thread of the shared pool waits on it.
        let err = DNSServiceSetDispatchQueue(ref, bonjourQueue)
        if err != kDNSServiceErr_NoError { log("viewer: bonjour replies not taken: \(err)") }
        return ref
    }

    // MARK: - connections

    private func acceptLoop() {
        while running, listenFD >= 0 {
            var addr = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let client = withUnsafeMutablePointer(to: &addr) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(listenFD, $0, &length)
                }
            }
            guard client >= 0 else { continue }
            var noSigPipe: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            let text = HostAddress(storage: addr)?.description ?? ""
            let control = Control(link: SocketLink(fd: client), fp: nil, address: text)
            Thread.detachNewThread { [weak self] in self?.serve(control) }
        }
    }

    /// The TLS port: this receiver's certificate, and every sender asked for its own, whatever it is; who it is comes
    /// from the pin (Gate), not from a signature. The handshake still proves the sender holds that certificate's key.
    private func listenTLS(_ trust: ReceiverTrust) throws {
        let queue = DispatchQueue(label: "luch.receiver.tls")
        func make(_ port: UInt16) throws -> NWListener {
            let tls = NWProtocolTLS.Options()
            let sec = tls.securityProtocolOptions
            sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
            guard let certificate = trust.certificate, let me = sec_identity_create(certificate.identity)
            else {
                throw CertificateError("no TLS identity of the receiver certificate")
            }
            sec_protocol_options_set_local_identity(sec, me)
            sec_protocol_options_set_peer_authentication_required(sec, true)
            sec_protocol_options_set_verify_block(sec, { _, _, complete in complete(true) }, queue)
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            // A sender that vanished without a word (its Wi-Fi gone, its phone asleep) is noticed in half a minute,
            // not when a question here times out: its pairing code does not stay up for it.
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 10
            tcp.keepaliveInterval = 5
            tcp.keepaliveCount = 3
            let params = NWParameters(tls: tls, tcp: tcp)
            params.allowLocalEndpointReuse = true
            // Both families, as the plain port and the media (PROTOCOL.md 2), and Apple's peer-to-peer Wi-Fi: another
            // Apple device reaches this Mac over AWDL with no router between them.
            params.includePeerToPeer = true
            return try NWListener(
                using: params, on: port == 0 ? .any : NWEndpoint.Port(rawValue: port) ?? .any)
        }
        func start(_ listener: NWListener) -> Bool {
            let ready = DispatchSemaphore(value: 0)
            let ok = Flag()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    ok.set()
                    ready.signal()
                case .failed, .cancelled:
                    ready.signal()
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in self?.acceptTLS(conn) }
            listener.start(queue: queue)
            _ = ready.wait(timeout: .now() + 5)
            if !ok.isSet { listener.cancel() }
            return ok.isSet
        }
        var listener = try make(trust.tlsPort)
        if !start(listener), trust.tlsPort != 0 {
            listener = try make(0)
            guard start(listener) else { throw POSIXError(.EADDRINUSE) }
        }
        tlsListener = listener
        tlsPort = listener.port?.rawValue ?? 0
        log(
            "viewer: listening on TLS port \(tlsPort), certificate \(PairCheck.hex(Array((trust.certificate?.fp ?? []).prefix(8))))…"
        )
    }

    private func acceptTLS(_ conn: NWConnection) {
        let ready = DispatchSemaphore(value: 0)
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: ready.signal()
            default: break
            }
        }
        conn.start(queue: DispatchQueue(label: "luch.receiver.tls.conn"))
        Thread.detachNewThread { [weak self] in
            // A client that never finishes the handshake does not keep a thread.
            let address = Self.address(conn.endpoint)
            guard ready.wait(timeout: .now() + 5) == .success, conn.state == .ready,
                let fp = TLSServerLink.peerFingerprint(conn)
            else {
                log("viewer: \(address): TLS handshake failed or no sender certificate")
                conn.cancel()
                return
            }
            conn.stateUpdateHandler = nil
            self?.serve(Control(link: TLSServerLink(conn), fp: fp, address: address))
        }
    }

    /// The peer's address with its zone (`fe80::…%awdl0`), an IPv4 one as IPv4 (a dual-stack listener may say it
    /// mapped).
    static func address(_ endpoint: NWEndpoint) -> String {
        guard case .hostPort(let host, _) = endpoint else { return "\(endpoint)" }
        switch host {
        case .ipv4(let a): return a.rawValue.map(String.init).joined(separator: ".")
        case .ipv6(let a):
            let zone = a.interface.map { "%" + $0.name } ?? ""
            let text = "\(host)".split(separator: "%").first.map(String.init) ?? "\(host)"
            return HostAddress(text + zone)?.description ?? HostAddress(text)?.description ?? text
        default: return "\(host)"
        }
    }

    private func serve(_ control: Control) {
        let inbox = Inbox(control.link)
        if trust == nil { control.allowed = true }
        loop: while running {
            switch inbox.next(timeout: 1) {
            case .gone:
                break loop
            case .timeout:
                if control.asking != nil, Date() > control.askingUntil {
                    refusePlain(control, "not allowed on this Mac in time")
                    break loop
                }
            case .answer(let answer):
                if !answered(answer, control) { break loop }
            case .replaced:
                break  // only a pairing waits for it; this connection is past that
            case .message(let object):
                if !handle(object, control, inbox) { break loop }
            }
        }
        endAsking(control)
        if isCurrent(control) { endSession() }
        control.close()
    }

    /// Returns false when the connection should close.
    private func handle(_ message: [String: Any], _ control: Control, _ inbox: Inbox) -> Bool {
        lastMessageAt = Date()
        let t = message["t"] as? String ?? ""
        if !control.allowed && !free.contains(t) {
            control.send([
                "t": "error", "code": "not_allowed", "for": t, "detail": "allow it on this Mac first",
            ])
            return true
        }
        switch t {
        case "hello":
            return hello(message, control, inbox)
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
            // Over TLS the media is sealed with a key of this session (PROTOCOL.md 4); never on the plain port.
            var key: [UInt8]?
            if control.secure {
                guard let k = MediaSeal.newKey() else {
                    control.send(["t": "error", "code": "start_failed", "detail": "no randomness for a key"])
                    return true
                }
                key = k
            }
            let seal = key.flatMap { MediaSeal(key: $0) }
            let width = (video["width"] as? NSNumber)?.intValue ?? 1920
            let height = (video["height"] as? NSNumber)?.intValue ?? 1080
            let fps = (video["fps"] as? NSNumber)?.intValue ?? 60
            guard mayTakeScreen(control, inbox) else { return true }
            // The same show's sender with another codec or size: its decoder is made anew below, said in the log.
            let again = isCurrent(control) ? control.picture : nil
            endSession()
            do {
                // The media only from the address the control connection came from (PROTOCOL.md 4).
                let session = try VideoSession(
                    width: width, height: height, fps: fps,
                    codec: AnnexB.Codec(mime: codecText) ?? .avc, sink: sink, seal: seal,
                    peer: control.address)
                session.onNeedsKeyframe = { [weak control] in control?.send(["t": "keyframe"]) }
                session.judgesPicture = message["mode"] as? String != "audio" && message["video"] != nil
                state.withLock {
                    self.session = session
                    self.current = control
                    owner?.onNoPicture?(nil, "")  // what an earlier session said is not this one's
                }
                control.mirroredID = message["mode"] as? String
                var ready: [String: Any] = [
                    "t": "ready", "video_port": Int(session.videoPort),
                    "audio_port": Int(session.audioPort),
                ]
                if let key { ready.merge(MediaSeal.ready(key: key)) { $1 } }
                control.send(ready)
                owner?.input.begin(
                    sender: senderName(from: control), wants: control.wantsInput && !inputDevices.isEmpty,
                    seal: seal,
                    senderID: control.senderID, app: control.senderApp,
                    control: { [weak control] in control?.send($0) },
                    datagram: { [weak session] in session?.sendBack($0) })
                // Before the media starts: its "video from" line comes after this one, as in its session.
                log("viewer: start \(width)x\(height)@\(fps) \(codecText)\(seal == nil ? "" : ", sealed")")
                state.withLock {
                    idleSeconds = 0
                    askedKeyframe = false
                }
                session.start()
                if let input = session.audioInput() {
                    if let audio = owner?.makeAudio?(input) {
                        audio.start()
                        state.withLock { self.audio = audio }
                    } else {
                        input.close()
                    }
                }
                startStats()
                owner?.sessionStarted(
                    senderName(from: control), soundOnly: message["mode"] as? String == "audio")
                // Sound only has no picture to compare.
                let picture: StartAgain.Picture? = message["video"] == nil ? nil : (codecText, width, height)
                if let picture, let line = StartAgain.line(from: again, to: picture) {
                    log("viewer: " + line)
                }
                control.picture = picture
            } catch {
                control.send(["t": "error", "code": "start_failed", "detail": "\(error)"])
                owner?.failed("could not open the media sockets")
                return false
            }
        case "ping":
            var pong: [String: Any] = ["t": "pong"]
            if let n = message["n"] { pong["n"] = n }
            control.send(pong)
        case "stop":
            control.picture = nil
            if isCurrent(control) { endSession() }
        case "bye":
            if isCurrent(control) { endSession() }
            return false
        case "input":
            // The grant, "no" or "off" for this session's input (PROTOCOL.md 4i); another connection's is not ours.
            if isCurrent(control) { owner?.input.handle(message) }
        case "sender_stats":
            // What the sender makes and shows now: the judge of a missing picture reads it (PROTOCOL.md 4).
            if let session = state.withLock({ current === control ? self.session : nil }) {
                session.senderStats(message)
            }
        case "pong", "error", "now_playing":
            break  // nothing to do with them here
        default:
            // PROTOCOL.md 3: what this receiver does not know is said so, for the sender to stop asking.
            control.send(["t": "error", "code": "unknown", "for": t])
        }
        return true
    }

    /// Who may take the screen (PROTOCOL.md 4): with nothing shown, or shown by this computer (the same id in its
    /// hello, on any of its connections), at once; from another computer only if the person here allows it. Whatever
    /// was shown then ends, its sender told it was replaced. False: refused, and the sender told `busy`.
    private func mayTakeScreen(_ control: Control, _ inbox: Inbox) -> Bool {
        guard let (_, other) = showing(), other !== control else { return true }
        let me = control.senderName ?? control.address
        let them = other.senderName ?? other.address
        let sameComputer = control.senderID.map { !$0.isEmpty && $0 == other.senderID } ?? false
        if !sameComputer, !askedFor(control), let trust {
            guard
                let dismiss = trust.prompt.ask(
                    .allow(sender: me, why: .instead(of: them)), answer: { inbox.post(.answer($0)) })
            else {
                control.send([
                    "t": "error", "code": "busy", "for": "start",
                    "detail": "\(them) is showing its screen here",
                ])
                return false
            }
            let answer = waitForAnswer(control, inbox, seconds: askSeconds)
            dismiss()
            guard answer == .allow, isCurrent(other) else {
                if answer == .allow { return true }  // it ended meanwhile: the screen is free
                log("viewer: \(me) may not take the screen from \(them)")
                control.send([
                    "t": "error", "code": "busy", "for": "start",
                    "detail": "\(them) is showing its screen here",
                ])
                return false
            }
        }
        log("viewer: \(me) takes the screen from \(them)")
        other.send(["t": "stop", "by": "receiver", "reason": "replaced"])
        if isCurrent(other) { endSession() }
        return true
    }

    // MARK: - who may come in (PROTOCOL.md 3a)

    /// The person here asked for this sender's screen (PROTOCOL.md 4n).
    private func askedFor(_ control: Control) -> Bool { control.fp.map { $0 == owner?.asked } ?? false }

    private func welcome(_ control: Control, secure: Bool) -> [String: Any] {
        var w = ReceiveCaps.welcome(
            name: name, id: id, accepting: (owner?.accepting ?? true) || askedFor(control),
            audioCodecs: audioCodecs,
            videoPreference: videoPreference)
        // v1 over TLS; an older sender on the plain port hears v0 and where the TLS port is.
        w["v"] = secure ? 1 : 0
        if tlsPort > 0 { w["tls_port"] = Int(tlsPort) }
        if !inputDevices.isEmpty {
            // What the person here can drive the sender with, and that it comes sealed when the sender asks.
            w["input"] = inputDevices
            w["input_sealed"] = true
            if touchPoints > 0 { w["touch_points"] = touchPoints }
        }
        return w
    }

    /// The hello: a probe is answered and forgotten; otherwise the sender is let in, paired, or asked about. False:
    /// refused, the connection closes.
    private func hello(_ message: [String: Any], _ control: Control, _ inbox: Inbox) -> Bool {
        if message["probe"] as? Bool == true {
            var w = welcome(control, secure: control.secure)
            w["probe"] = true
            control.send(w)
            return true
        }
        if control.greeted { return true }  // one hello per connection
        control.greeted = true
        let sender =
            (message["name"] as? String).map { String($0.prefix(64)) }.flatMap { $0.isEmpty ? nil : $0 }
            ?? control.address
        control.senderName = sender
        control.senderID = message["id"] as? String
        control.wantsInput = (message["want"] as? [String])?.contains("input") == true
        control.senderApp = message["app"] as? String
        log(
            "viewer: hello from \(sender) app=\(message["app"] as? String ?? "?")"
                + (control.secure ? " (TLS)" : " (plain)"))
        guard let trust else {
            control.send(welcome(control, secure: false))
            return true
        }
        if control.secure {
            guard admit(control, inbox, trust, repair: message["pair"] as? Bool == true) else { return false }
            let w = welcome(control, secure: true)
            log("viewer: welcome with \(w["bench"] ?? "no bench")")
            control.send(w)
            control.allowed = true
            return true
        }
        // An older sender: the welcome as before, then the person decides here.
        control.send(welcome(control, secure: false))
        if trust.allowPlain {
            control.allowed = true
            return true
        }
        return askPlain(control, inbox, trust)
    }

    /// What a refused sender is told (section 3a), and how long it should wait.
    static func refusal(_ reason: String, retryMs: UInt64 = 0) -> [String: Any] {
        var m: [String: Any] = ["t": "pair_refused", "reason": reason]
        if retryMs > 0 { m["retry_s"] = Int((retryMs + 999) / 1000) }
        return m
    }

    /// A sender without TLS cannot pair: each of its connections is allowed here. False: not asked, refused.
    private func askPlain(_ control: Control, _ inbox: Inbox, _ trust: ReceiverTrust) -> Bool {
        let sender = control.senderName ?? control.address
        let now = Gate.now()
        let verdict = trust.gate.check(fp: nil, address: control.address, now: now)
        guard verdict == .prompt else {
            let wait = trust.gate.retryMs(fp: nil, address: control.address, now: now)
            log("viewer: \(sender) \(control.address) without encryption, not asked: \(verdict)")
            control.send([
                "t": "error", "code": "not_allowed",
                "detail": verdict == .banned
                    ? "refused on this Mac; try again in \((wait + 59_999) / 60_000) min"
                    : "this Mac is asking about someone else; try again in \((wait + 999) / 1000) s",
            ])
            return false
        }
        control.holdsPrompt = true
        guard
            let dismiss = trust.prompt.ask(
                .allow(sender: sender, why: .withoutEncryption),
                answer: { inbox.post(.answer($0)) })
        else {
            endAsking(control)
            refusePlain(control, "nobody can allow it on this Mac; pair over TLS instead")
            return false
        }
        control.asking = dismiss
        control.askingUntil = Date().addingTimeInterval(askSeconds)
        return true
    }

    /// The person's answer about a plain sender. False: refused, the connection closes.
    private func answered(_ answer: PromptAnswer, _ control: Control) -> Bool {
        guard control.asking != nil, let trust else { return true }
        let sender = control.senderName ?? control.address
        endAsking(control)
        switch answer {
        case .allow:
            log("viewer: \(sender) \(control.address) without encryption: allowed here")
            control.allowed = true
            return true
        case .deny:
            trust.gate.strike(fp: nil, address: control.address, now: Gate.now())
            refusePlain(control, "refused on this Mac")
        case .dismissed:
            refusePlain(control, "not allowed on this Mac")
        }
        return false
    }

    private func refusePlain(_ control: Control, _ why: String) {
        log("viewer: \(control.senderName ?? "?") \(control.address) without encryption: \(why)")
        control.send(["t": "error", "code": "not_allowed", "detail": why])
    }

    /// Takes the question about a plain sender down, and frees the gate for the next one.
    private func endAsking(_ control: Control) {
        control.asking?()
        control.asking = nil
        if control.holdsPrompt {
            control.holdsPrompt = false
            trust?.gate.promptEnded()
        }
    }

    /// A TLS sender's way in: paired, or asked about here and paired with the code shown. False: refused (and told).
    /// `repair`: the sender has no pin for this receiver ("pair" in its hello): it pairs even if it is known here.
    private func admit(_ control: Control, _ inbox: Inbox, _ trust: ReceiverTrust, repair: Bool) -> Bool {
        guard let senderFP = control.fp else { return false }
        let fp = PairCheck.hex(senderFP)
        let ip = control.address
        let sender = control.senderName ?? ip
        let gate = trust.gate
        var now = Gate.now()
        var verdict = gate.check(fp: fp, address: ip, now: now, repair: repair)
        if verdict == .busy, let old = state.withLock({ pairingUp }), old.fp == fp {
            // This sender's own question is up from an earlier connection: that one ends, this one asks.
            log("viewer: pairing from \(sender) \(ip): asked again, the earlier question goes")
            old.inbox.post(.replaced)
            let until = Date().addingTimeInterval(3)
            while verdict == .busy, Date() < until {
                usleep(20_000)
                now = Gate.now()
                verdict = gate.check(fp: fp, address: ip, now: now, repair: repair)
            }
        }
        switch verdict {
        case .paired:
            return true
        case .banned:
            log("viewer: pairing from \(sender) \(ip) not asked: banned")
            control.send(Self.refusal("banned", retryMs: gate.retryMs(fp: fp, address: ip, now: now)))
            return false
        case .busy:
            log("viewer: pairing from \(sender) \(ip) not asked: busy")
            control.send(Self.refusal("busy", retryMs: gate.retryMs(fp: fp, address: ip, now: now)))
            return false
        case .prompt:
            break
        }
        state.withLock { pairingUp = (fp, inbox) }
        let ended = Flag()
        let endPrompt = { [weak self] in
            if !ended.isSet {
                ended.set()
                self?.state.withLock { if self?.pairingUp?.inbox === inbox { self?.pairingUp = nil } }
                gate.promptEnded()
            }
        }
        defer { endPrompt() }
        guard let code = PairCheck.newCode() else {
            control.send(Self.refusal("busy"))
            return false
        }
        // Something plays: a stranger cannot flash a code over it; Allow first, then the code.
        if let (_, playing) = showing(), playing !== control,
            let dismiss = trust.prompt.ask(
                .allow(sender: sender, why: .pairWhileShowing), answer: { inbox.post(.answer($0)) })
        {
            control.send(["t": "pair", "step": "allow"])
            let answer = waitForAnswer(control, inbox, seconds: askSeconds)
            dismiss()
            switch answer {
            case .allow?:
                break
            case .deny?:
                gate.strike(fp: fp, address: ip, now: Gate.now())
                control.send(Self.refusal("denied"))
                return false
            case .dismissed?:
                control.send(Self.refusal("dismissed"))
                return false
            case nil:
                control.send(Self.refusal("timeout"))
                return false
            }
        }
        let shown = String(decoding: code, as: UTF8.self)
        guard
            let dismiss = trust.prompt.ask(
                .code(sender: sender, code: shown), answer: { inbox.post(.answer($0)) })
        else {
            log("viewer: pairing from \(sender) \(ip): nobody here to show the code to")
            control.send(Self.refusal("busy"))
            return false
        }
        defer { dismiss() }
        log("viewer: pairing with \(sender) \(ip): the code is on this Mac")
        control.send(["t": "pair", "step": "code", "digits": PairCheck.digits])
        switch rounds(control, inbox, code: code, sender: senderFP, me: trust.certificate?.fp ?? []) {
        case .paired:
            gate.pair(fp: fp, id: control.senderID ?? "", name: sender, now: Gate.now())
            control.send(["t": "paired"])
            log("viewer: paired with \(sender) \(ip)")
            owner?.onPaired?(sender)
            return true
        case .wrongCode:
            let now = Gate.now()
            gate.strike(fp: fp, address: ip, now: now)
            // The question is over, so what the sender is told to wait is only a ban's.
            endPrompt()
            log("viewer: pairing with \(sender) \(ip): wrong code")
            control.send(Self.refusal("wrong_code", retryMs: gate.retryMs(fp: fp, address: ip, now: now)))
        case .answered(let answer):
            if answer == .deny {
                gate.strike(fp: fp, address: ip, now: Gate.now())
                control.send(Self.refusal("denied"))
            } else {
                control.send(Self.refusal("dismissed"))
            }
        case .timedOut(let why):
            log("viewer: pairing with \(sender) \(ip): \(why)")
            control.send(Self.refusal("timeout"))
        case .gone:
            log("viewer: pairing with \(sender) \(ip): the sender left")
        }
        return false
    }

    /// The person's answer to the question up for this connection; nil when none came in `seconds` or the sender left.
    private func waitForAnswer(_ control: Control, _ inbox: Inbox, seconds: TimeInterval) -> PromptAnswer? {
        let until = Date().addingTimeInterval(seconds)
        while true {
            let left = until.timeIntervalSinceNow
            if left <= 0 { return nil }
            switch inbox.next(timeout: left) {
            case .answer(let a):
                return a
            case .message(let m):
                if m["t"] as? String == "ping" { control.send(["t": "pong", "n": m["n"] ?? 0]) }
                if m["t"] as? String == "bye" { return nil }
            case .timeout, .gone, .replaced:
                return nil
            }
        }
    }

    enum Rounds: Equatable {
        case paired
        case wrongCode
        /// Deny or closed on this Mac while the code was up.
        case answered(PromptAnswer)
        case timedOut(String)
        /// The sender left or broke the order.
        case gone
    }

    /// The code check, one round per digit, the sender committing and opening first (PROTOCOL.md 3a).
    private func rounds(_ control: Control, _ inbox: Inbox, code: [UInt8], sender: [UInt8], me: [UInt8])
        -> Rounds
    {
        for (round, digit) in code.enumerated() {
            // The first commitment comes once the person has typed the code; the rest follow at once.
            let first = expect(
                control, inbox, "pair_commit", round: round, seconds: round == 0 ? codeSeconds : 5)
            guard case .success(let c) = first else { return failure(first, round: round, "pair_commit") }
            guard let nonce = PairCheck.random(PairCheck.nonceSize) else { return .gone }
            let mine = PairCheck.commitment(
                role: PairCheck.receiver, round: round, digit: digit, nonce: nonce, sender: sender,
                receiver: me)
            control.send(["t": "pair_commit", "round": round, "c": PairCheck.hex(mine)])
            let opened = expect(control, inbox, "pair_open", round: round, seconds: 5)
            guard case .success(let o) = opened else { return failure(opened, round: round, "pair_open") }
            guard let theirs = (c["c"] as? String).flatMap(PairCheck.unhex),
                let n = (o["n"] as? String).flatMap(PairCheck.unhex), n.count == PairCheck.nonceSize,
                PairCheck.commitment(
                    role: PairCheck.sender, round: round, digit: digit, nonce: n, sender: sender, receiver: me
                )
                    == theirs
            else { return .wrongCode }
            control.send(["t": "pair_open", "round": round, "n": PairCheck.hex(nonce)])
        }
        return .paired
    }

    private enum Expected {
        case success([String: Any])
        case answer(PromptAnswer)
        case timeout
        case gone
    }

    private func failure(_ e: Expected, round: Int, _ t: String) -> Rounds {
        switch e {
        case .success: return .gone
        case .answer(let a): return .answered(a)
        case .timeout:
            return .timedOut(
                round == 0 && t == "pair_commit" ? "nobody typed the code in time" : "the sender went quiet")
        case .gone: return .gone
        }
    }

    private func expect(_ control: Control, _ inbox: Inbox, _ t: String, round: Int, seconds: TimeInterval)
        -> Expected
    {
        let until = Date().addingTimeInterval(seconds)
        while true {
            let left = until.timeIntervalSinceNow
            if left <= 0 { return .timeout }
            switch inbox.next(timeout: left) {
            case .message(let m):
                let kind = m["t"] as? String ?? ""
                if kind == "ping" {
                    control.send(["t": "pong", "n": m["n"] ?? 0])
                } else if kind == "pong" {
                    continue
                } else if kind == t, (m["round"] as? NSNumber)?.intValue == round {
                    return .success(m)
                } else {
                    if kind != "bye" { log("viewer: pairing: expected \(t) \(round), got \(kind)") }
                    return .gone
                }
            case .answer(let a):
                // Allow is not a question while the code is up; anything else ends pairing.
                if a != .allow { return .answer(a) }
            case .timeout:
                return .timeout
            case .gone:
                return .gone
            case .replaced:
                log("viewer: pairing: the sender asked again on another connection")
                return .gone
            }
        }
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
        if let (_, control) = showing() {
            control.send(["t": "stop"])
        }
        endSession()
    }

    func requestKeyframe() {
        showing()?.1.send(["t": "keyframe"])
    }

    /// The session running now and its connection.
    func showing() -> (VideoSession, Control)? {
        state.withLock {
            guard let session, let current else { return nil }
            return (session, current)
        }
    }

    private func isCurrent(_ control: Control) -> Bool {
        state.withLock { current === control }
    }

    // MARK: - session

    private func startStats() {
        let thread = Thread { [weak self] in
            // However it ends (the watchdog's returns too), the next session starts a thread of its own again.
            defer { self?.state.withLock { self?.statsThread = nil } }
            while self?.running == true, let server = self, server.showing() != nil {
                Thread.sleep(forTimeInterval: 1)
                guard let (session, control) = server.showing() else { break }
                let stats = session.takeStats()
                server.owner?.onStats?(stats)
                server.sayNoPicture(session, control)

                // The sender speaks every second; four quiet seconds mean it is gone, even if the
                // socket close never reached us.
                if Date().timeIntervalSince(server.lastMessageAt) > 4 {
                    log("viewer: no word from the sender for 4 s, ending the session")
                    server.endSession()
                    return
                }
                // Silence watchdog: ask for a keyframe first, give up only after ten quiet seconds. Sound or the
                // sender's stats in the last second keep the session (as Android ends only when media and control
                // are both silent): its missing picture is said instead (sayNoPicture), never cut short.
                let heard = session.takeHeard()
                if stats.fps == 0 {
                    server.idleSeconds += 1
                    if server.idleSeconds == 5, !server.askedKeyframe {
                        server.askedKeyframe = true
                        control.send(["t": "keyframe"])
                        log("viewer: quiet for 5 s, asked for a keyframe")
                    }
                    if server.idleSeconds >= 10, !heard {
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
                var message: [String: Any] = [
                    "t": "stats", "decode_ms": (stats.decodeMs * 10).rounded() / 10,
                    "fps": Int(stats.fps), "lost": stats.lost, "dropped": stats.dropped,
                    "decoder": stats.decoder,
                ]
                if let audio = server.state.withLock({ server.audio })?.stats {
                    message.merge(Receiver.soundStats(audio, decodeMs: stats.decodeMs)) { $1 }
                }
                control.send(message)
            }
        }
        let first = state.withLock { () -> Bool in
            guard statsThread == nil else { return false }
            statsThread = thread
            return true
        }
        if first { thread.start() }
    }

    /// Sound (or the sender's stats) and not one video datagram for a few seconds: said over the picture in plain
    /// words, in the log and so in a problem report (NoPicture), each time the reason changes; taken down when the
    /// picture comes. Only the session shown now says or clears anything: an ended one's words would stay over the
    /// next one's picture.
    private func sayNoPicture(_ session: VideoSession, _ control: Control) {
        guard session.judgesPicture else { return }
        let now = uptimeMs()
        let why: NoPicture.Why? = state.withLock {
            guard self.session === session else { return nil }
            if session.noPicture.cleared() { owner?.onNoPicture?(nil, "") }
            return session.noPicture.changed(now)
        }
        guard let why else { return }
        log("viewer: " + session.noPictureLine(why, now: now))
        let who = senderName(from: control)
        state.withLock {
            if self.session === session { owner?.onNoPicture?(why, who) }
        }
    }

    private func endSession() {
        let (audio, session) = state.withLock {
            let taken = (self.audio, self.session)
            self.audio = nil
            self.session = nil
            current = nil
            // A later start judges its own picture again; under the lock, so a late check cannot put words back.
            if taken.1 != nil { owner?.onNoPicture?(nil, "") }
            return taken
        }
        if let session {
            let c = session.counts
            log(
                "viewer: mirror ended: in=\(session.framesTotal) decoder=\(session.decoderName) datagrams=\(c.datagrams)"
                    + " sound=\(c.sound)")
        }
        owner?.input.end()
        audio?.stop()
        session?.stop()
        owner?.sessionEnded()
    }
}

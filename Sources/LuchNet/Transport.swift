// UDP media sender: 24-byte header, 1376-byte shards, socket pinned to the discovery interface,
// DSCP marking, and a short pause every 16 shards so a large IDR does not overflow the Wi-Fi queue. A paired session's
// frames are sealed whole before they are cut into shards (PROTOCOL.md 4).
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import LuchProto

public final class UdpSender {
    public let kind: MediaKind
    /// Also read by ClockResponder (the receiver's clock requests come back on this socket).
    let fd: Int32
    /// The session's media key (from `ready` over TLS); nil for an older receiver, whose media is plain.
    private let seal: MediaSeal?
    /// The experiments of this socket (Try), settable for the tests.
    var fec = Try.fec.on
    var burst = Try.burst.on
    private let lock = NSLock()
    private var seq: UInt32 = 0
    /// A sealed OpusHead's own numbers: the top half, so that the frames' numbers run on without a gap.
    private var configSeq: UInt32 = 0
    /// Nothing sent yet: the first packet of a group's stream says its timeline starts.
    private var first = true
    /// The playout delay D (0.1 ms) every packet from now on carries; 0 outside a group (PROTOCOL.md 4k).
    private var delay: UInt16 = 0
    /// A group's stream: its first frame says its pts start anew.
    private var timeline = false
    /// Each frame's number and pts as it goes out (the tests' look at the wire); set before the first send.
    var onFrame: ((_ seq: UInt32, _ ptsUS: UInt32) -> Void)?
    private var bytesSent: UInt64 = 0
    private var framesSent: UInt64 = 0
    private var latencySum: UInt64 = 0
    private var warned = false
    /// Copies of earlier sound frames in each packet, for a receiver that reads them (`hw.audio_red`, AudioRed).
    private var red: AudioRed?

    public struct Snapshot {
        public var frames: UInt64
        public var bytes: UInt64
        public var latencySum: UInt64
    }

    private init(kind: MediaKind, fd: Int32, seal: MediaSeal?) {
        self.kind = kind
        self.fd = fd
        self.seal = seal
    }

    /// The socket goes with the sender. Whoever reads it holds the sender itself (ClockResponder's thread, an
    /// InputSession's), so it is not closed under them.
    deinit { Darwin.close(fd) }

    /// Opens and connects the socket; nil on any failure (details are logged).
    /// `from`: the control connection's own address. An IPv6 one is bound to before connecting: the kernel would
    /// pick a source of its own, a temporary address that rotates, and the receiver takes media only from the
    /// control connection's address (PROTOCOL.md 4).
    public static func open(kind: MediaKind, ip: String, port: UInt16, interfaceIndex: UInt32, dscp: Int32,
                            seal: MediaSeal? = nil, from: String? = nil) -> UdpSender? {
        let label = kind == .video ? "video" : "audio"
        // Either family: the media goes to the control connection's address (PROTOCOL.md 4), a link-local IPv6 one
        // with its zone.
        guard let dest = HostAddress(ip) else {
            log("udp \(label): \(ip) is not an IP address")
            return nil
        }
        let s = socketFor(dest, type: SOCK_DGRAM, interfaceIndex: 0)
        guard s >= 0 else {
            log("udp \(label): socket() failed: \(errnoString())")
            return nil
        }

        func fail(_ why: String) -> UdpSender? {
            log("udp \(label): \(why)")
            close(s)
            return nil
        }

        var sndbuf: Int32 = 1 << 20
        setsockopt(s, SOL_SOCKET, SO_SNDBUF, &sndbuf, socklen_t(MemoryLayout<Int32>.size))

        if interfaceIndex != 0, !bindToInterface(s, family: dest.socketFamily, index: interfaceIndex) {
            log("udp \(label): binding to interface \(interfaceIndex) failed: \(errnoString())")
        }
        // Same DSCP as Linux (CS5 video, CS6 audio), and the service type that puts it in Wi-Fi's video or voice
        // queue on this Mac's own radio, which reads no DSCP.
        if let failed = NetClass.mark(s, dscp: dscp) {
            log("udp \(label): marking failed: \(failed)")
        }

        if let local = from.flatMap({ HostAddress($0) }), local.isV6, dest.isV6, !local.isLinkLocal {
            if local.withSockaddr(port: 0, { bind(s, $0, $1) }) != 0 {
                log("udp \(label): binding to \(local) failed: \(errnoString())")
            }
        }
        let rc = dest.withSockaddr(port: port) { connect(s, $0, $1) }
        if rc != 0 {
            return fail("connect \(hostPort(ip, port)) failed: \(errnoString())")
        }
        let service = NetClass.serviceType(s).map { ", service=\($0)" } ?? ""
        log("udp \(label): \(hostPort(ip, port)) ifindex=\(interfaceIndex) dscp=\(dscp)\(service)\(seal != nil ? ", sealed" : "")")
        return UdpSender(kind: kind, fd: s, seal: seal)
    }

    /// Sends one access unit, sharded. Returns the number of datagrams written.
    @discardableResult
    public func send(frame: [UInt8], flags: PacketFlags, ptsUS: UInt32, hostLat: UInt16) -> Int {
        guard !frame.isEmpty else { return 0 }
        lock.lock()
        // An OpusHead is no frame of the sound (PROTOCOL.md 4): a number of the frames' own would be a gap the
        // receiver stands in for. Sealed it still needs one for its nonce, from the top half; plain it has 0.
        let head = kind == .audio && flags.contains(.config)
        let sq: UInt32
        if head {
            sq = seal == nil ? 0 : 0x8000_0000 | configSeq
            if seal != nil { configSeq = (configSeq &+ 1) & 0x7fff_ffff }
        } else {
            sq = seq
            seq &+= 1
        }
        let d = delay
        var flags = first && timeline ? flags.union(.timeline) : flags
        first = false
        lock.unlock()
        if !head { onFrame?(sq, ptsUS) }

        // Sealed, the frame on the wire is the ciphertext and its tag, and every header says that length.
        let length = frame.count + (seal == nil ? 0 : MediaSeal.tag)
        let shards = UInt16((length + Proto.shardSize - 1) / Proto.shardSize)
        // A sound frame in one datagram carries copies; the flag is in the header the seal binds.
        let copies = red != nil && kind == .audio && shards == 1 && !flags.contains(.config)
        if copies { flags.insert(.red) }
        // A receiver without FEC drops a parity shard by its flag (PROTOCOL.md 4).
        let spare = kind == .video && fec ? Fec.count(data: Int(shards)) : 0
        func header(_ shard: Int, _ more: PacketFlags = []) -> [UInt8] {
            Proto.header(kind: kind, flags: flags.union(more), shard: UInt16(shard), shards: shards,
                         seq: sq, ptsUS: ptsUS, frameLen: UInt32(length), hostLat: hostLat, delay: d,
                         parity: UInt16(spare))
        }
        let body = seal.map { $0.seal(header: header(0), frame: frame) } ?? frame
        let chunks = Proto.shards(body) + Fec.parity(body, count: spare).map { $0[...] }

        var packet = [UInt8]()
        packet.reserveCapacity(Proto.headerSize + Proto.shardSize)
        var ok = 0
        for (i, chunk) in chunks.enumerated() {
            // Straight from the encoder thread, like luchd: no queue between encode and send.
            if i >= (burst ? 64 : 16) && i % 16 == 0 {
                usleep(250)
            }
            packet.removeAll(keepingCapacity: true)
            let data = i < Int(shards)
            packet.append(contentsOf: data ? header(i) : header(i - Int(shards), .parity))
            packet.append(contentsOf: chunk)
            if copies { red?.append(to: &packet, seq: sq) }
            let n = packet.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
            if n < 0 {
                if !warned {
                    warned = true
                    log("udp \(kind == .video ? "video" : "audio") send failed: \(errnoString())")
                }
            } else {
                ok += 1
            }
        }

        lock.lock()
        bytesSent &+= UInt64(frame.count)
        framesSent &+= 1
        latencySum &+= UInt64(hostLat)
        lock.unlock()
        return ok
    }

    /// A datagram coming back on this flow (the socket is connected: only the receiver's video socket gets in): its
    /// input (PROTOCOL.md 4i). Waits up to `timeoutMs`; 0 when none came, -1 when the socket is gone.
    public func receive(into buf: inout [UInt8], timeoutMs: Int32) -> Int {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&pfd, 1, timeoutMs) > 0 else { return 0 }
        let n = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
        // ECONNREFUSED: an ICMP error on the connected socket, the receiver gone for a moment.
        if n < 0 { return errno == ECONNREFUSED || errno == EINTR ? 0 : -1 }
        return n
    }

    /// Sets D (0.1 ms) for the packets from the next frame on: one step, the same frame everywhere.
    public func setDelay(_ units: UInt16) {
        lock.lock()
        delay = units
        lock.unlock()
    }

    /// Every sound packet from now on carries copies of earlier frames of `frameMs` (PROTOCOL.md 4): only for a
    /// receiver whose welcome has `hw.audio_red`. Called before the first frame, on the thread that sends.
    public func sendCopies(frameMs: Int) {
        red = AudioRed(frameMs: frameMs)
    }

    /// Whether sound packets carry copies.
    public var sendsCopies: Bool { red != nil }

    /// This stream plays to a group: its first frame carries the new-timeline flag.
    public func startTimeline() {
        lock.lock()
        timeline = true
        lock.unlock()
    }

    public func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(frames: framesSent, bytes: bytesSent, latencySum: latencySum)
    }
}

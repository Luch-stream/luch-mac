// A session's sound as the sinks read it (PROTOCOL.md 4): datagrams only from the address of the control connection,
// shards joined into whole frames and cut to their length, and a sealed frame (a TLS sender's) opened before anything
// in it counts. A frame that does not open is a lost one: the sinks see a gap in the numbers and conceal it. The Mac's
// AudioSession and the iOS app's OpusSink and PcmSink all read through it.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import LuchProto

public struct AudioFrame: Sendable {
    /// The header's flags (PacketFlags).
    public let flags: UInt8
    public let seq: UInt32
    /// The header's pts: µs on the sender's clock, the low 32 bits. The playout reads lateness from it.
    public var pts: UInt32 = 0
    public let bytes: [UInt8]
    /// Earlier frames again, as this packet carried them (flags bit5, AudioRed), already opened: each is played in
    /// its place when that frame never came.
    public var copies: [AudioFrame] = []
    /// A codec-config frame (an OpusHead).
    public var isConfig: Bool { flags & PacketFlags.config.rawValue != 0 }
}

public final class AudioInput: @unchecked Sendable {
    /// The session's audio socket; closed by `close`, once.
    public let fd: Int32
    private let seal: MediaSeal?
    /// The sender's address (either family); nil takes any (a receiver without a control address, tests).
    private let peer: HostAddress?
    private let lock = NSLock()
    private var closed = false
    /// Called for each sound packet from the sender, before it is put together or opened (the session counts them).
    /// Set once, before the first read.
    public var onPacket: (@Sendable () -> Void)?
    /// Frames being put together, by number: the header of a shard (the seal's associated data) and the shards.
    private var partial: [UInt32: (header: [UInt8], shards: [UInt16: [UInt8]])] = [:]

    public init(fd: Int32, seal: MediaSeal? = nil, peer: String? = nil) {
        self.fd = fd
        self.seal = seal
        self.peer = peer.flatMap { HostAddress($0) }
    }

    /// The next whole frame; nil once the socket is closed.
    public func next() -> AudioFrame? {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while !isClosed {
            let n = MediaSource.receive(fd, &buffer, from: peer)
            if n < 0 {
                // Interrupted (the socket being closed, too): never read again from a number that may be reused.
                if errno == EINTR || errno == EAGAIN { continue }
                return nil
            }
            if let frame = take(buffer, count: n) { return frame }
        }
        return nil
    }

    /// The next whole frame, calling `idle` every `seconds` while none comes (the playout looks whether a packet is
    /// due); nil once the socket is closed.
    public func next(idle: () -> Void, every seconds: Double) -> AudioFrame? {
        var wait = timeval(tv_sec: 0, tv_usec: Int32(max(100, seconds * 1e6)))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while !isClosed {
            let n = MediaSource.receive(fd, &buffer, from: peer)
            if n < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    idle()
                    continue
                }
                if errno == EINTR { continue }
                return nil
            }
            if let frame = take(buffer, count: n) { return frame }
        }
        return nil
    }

    /// What a sink starts from once its device runs: of the frames that waited in the socket meanwhile, the
    /// decoder's last config and the newest frame. The rest is older than the sound should be: played, it would
    /// start the sound as late as the setup took, and a playout would take the heap that comes at once for lateness.
    /// The heap is over once the socket has been quiet for `quiet` seconds: one coming in while it is read is
    /// part of it.
    public func backlog(quiet: Double = 0.002) -> [AudioFrame] {
        let frames = waiting(quiet: quiet)
        return frames.filter(\.isConfig).suffix(1) + frames.filter { !$0.isConfig }.suffix(1)
    }

    /// The whole frames waiting in the socket, and those that come within `quiet` seconds of the last.
    func waiting(quiet: Double) -> [AudioFrame] {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var frames: [AudioFrame] = []
        while !isClosed {
            let n = MediaSource.receive(fd, &buffer, from: peer, flags: MSG_DONTWAIT)
            if n < 0, errno == EINTR { continue }
            if n < 0 {
                var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard poll(&p, 1, Int32(quiet * 1000)) > 0 else { break }
                continue
            }
            if let frame = take(buffer, count: n) { frames.append(frame) }
        }
        return frames
    }

    /// One datagram; the frame it completes, if it does.
    func take(_ datagram: [UInt8], count n: Int) -> AudioFrame? {
        guard n > Proto.headerSize, datagram[0] == MediaKind.audio.rawValue else { return nil }
        onPacket?()
        let shard = datagram.be16(2)
        let shards = Int(datagram.be16(4))
        let seq = datagram.be32(8)
        guard shards > 0, Int(shard) < shards else { return nil }
        let header = Array(datagram[0..<Proto.headerSize])
        let payload = Array(datagram[Proto.headerSize..<n])
        var joined: [UInt8]
        if shards == 1 {
            joined = payload
        } else {
            var entry = partial[seq] ?? (header, [:])
            entry.shards[shard] = payload
            guard entry.shards.count == shards else {
                partial[seq] = entry
                if partial.count > 32 { partial.removeAll() }
                return nil
            }
            partial[seq] = nil
            joined = (0..<shards).flatMap { entry.shards[UInt16($0)] ?? [] }
        }
        let length = Int(header.be32(16))
        if length > 0, joined.count > length { joined.removeLast(joined.count - length) }
        if let seal {
            guard let plain = seal.open(header: header, sealed: joined) else { return nil }
            joined = plain
        }
        var frame = AudioFrame(flags: header[1], seq: seq, pts: header.be32(12), bytes: joined)
        if shards == 1, length > 0, header[1] & PacketFlags.red.rawValue != 0 {
            frame.copies = copies(datagram, frameEnd: Proto.headerSize + length, end: n)
        }
        return frame
    }

    /// The copies after a frame, each opened with its own header (a copy that does not open is left out).
    private func copies(_ datagram: [UInt8], frameEnd: Int, end: Int) -> [AudioFrame] {
        AudioRed.copies(in: datagram, frameEnd: frameEnd, end: end).compactMap { c in
            let header = Array(datagram[c.header])
            guard header[1] & PacketFlags.config.rawValue == 0 else { return nil }
            var bytes = Array(datagram[c.payload])
            if let seal {
                guard let plain = seal.open(header: header, sealed: bytes) else { return nil }
                bytes = plain
            }
            return AudioFrame(flags: header[1], seq: header.be32(8), pts: header.be32(12), bytes: bytes)
        }
    }

    private var isClosed: Bool { lock.withLock { closed } }

    /// Ends the reading: `next` returns nil.
    public func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        Darwin.close(fd)
    }
}

/// Media datagrams from the sender only (PROTOCOL.md 4: the receiver takes media only from the address of the
/// control connection): anything from another address is dropped before it is looked at.
enum MediaSource {
    /// The next datagram from `peer` (nil: from anyone) into `buffer`: its length, or -1 with `errno` set.
    static func receive(_ fd: Int32, _ buffer: inout [UInt8], from peer: HostAddress?, flags: Int32 = 0)
        -> Int
    {
        var source = sockaddr_storage()
        return receive(fd, &buffer, from: peer, source: &source, flags: flags)
    }

    /// The same, and where the datagram came from (its address and port: the flow input goes back on). A dual-stack
    /// socket says an IPv4 sender as a mapped IPv6 address: HostAddress reads it as the IPv4 one, so it matches.
    static func receive(
        _ fd: Int32, _ buffer: inout [UInt8], from peer: HostAddress?, source: inout sockaddr_storage,
        flags: Int32 = 0, dropped: (() -> Void)? = nil
    ) -> Int {
        while true {
            var from = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let n = buffer.withUnsafeMutableBytes { raw in
                withUnsafeMutablePointer(to: &from) { p in
                    p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(fd, raw.baseAddress, raw.count, flags, $0, &length)
                    }
                }
            }
            if n <= 0 { return n }
            if let peer, HostAddress(storage: from).map({ $0.sameHost(peer) }) != true {
                dropped?()
                continue
            }
            source = from
            return n
        }
    }

    /// The port a socket address holds, 0 for none.
    static func port(_ ss: sockaddr_storage) -> UInt16 {
        var s = ss
        return withUnsafePointer(to: &s) { p in
            switch Int32(ss.ss_family) {
            case AF_INET:
                return p.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    UInt16(bigEndian: $0.pointee.sin_port)
                }
            case AF_INET6:
                return p.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                    UInt16(bigEndian: $0.pointee.sin6_port)
                }
            default: return 0
            }
        }
    }
}

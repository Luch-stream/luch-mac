// The mirroring receiver of the fake Chromecast (luch-linux luchd/src/tv/fake_cast.rs, "the mirroring receiver"): it
// answers an OFFER as Open Screen's receiver does (the first stream of each kind in a codec it takes, a UDP port, its
// limits), then reads RTP on loopback, puts each frame together from its packets, decrypts it with the stream's key and
// mask, and answers as a receiver does: a Receiver Report for every Sender Report, Cast feedback with the checkpoint,
// ACKs and NACKs of missing packets, and a PLI when the test asks. It can lose a packet once, to see it sent again.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
@testable import LuchTV

/// A frame as the mirroring receiver put it together and decrypted it.
struct MirroredFrame {
    var id: Int64
    var referenced: Int64
    var key: Bool
    var rtpTimestamp: UInt32
    var newDelayMs: UInt16
    var data: [UInt8]
    var payloadType: UInt8
}

final class FakeMirror: @unchecked Sendable {
    struct Taken {
        var ssrc: UInt32
        var mime: String
        var cipher: FrameCipher
        var video: Bool
        /// Frames being put together, by full id: packets by id, the last packet id, the first packet's header.
        var partial: [Int64: (packets: [UInt16: [UInt8]], last: UInt16, first: CastRTP.Packet?)] = [:]
        var frames: [MirroredFrame] = []
        var newest: Int64 = -1
        var checkpoint: Int64 = -1
    }

    let sock: Int32
    let port: UInt16
    private let lock = NSLock()
    private var streams: [UInt32: Taken] = [:]
    private var peer: sockaddr_in?
    private var closed = false
    /// (ssrc, frame id, packet id) to drop the first time it comes.
    var lose: (ssrc: UInt32, frame: Int64, packet: UInt16)?
    private(set) var lost = 0
    private(set) var resent = 0
    private(set) var senderReports = 0
    let offered: [[String: Any]]
    /// Our SSRC as a receiver.
    let me: UInt32 = 0x5eed

    /// The ANSWER to `offer`, and the receiver that reads what follows.
    static func answer(_ offer: [String: Any], takes: [String], limits: [String: Any]) -> (answer: [String: Any], mirror: FakeMirror?) {
        let seq = (offer["seqNum"] as? NSNumber)?.intValue ?? -1
        let streams = (offer["offer"] as? [String: Any])?["supportedStreams"] as? [[String: Any]] ?? []
        var chosen: [[String: Any]] = []
        for kind in ["video_source", "audio_source"] {
            if let s = streams.first(where: { $0["type"] as? String == kind && takes.contains($0["codecName"] as? String ?? "") }) {
                chosen.append(s)
            }
        }
        guard !chosen.isEmpty, let m = FakeMirror(chosen) else {
            return (["type": "ANSWER", "seqNum": seq, "result": "error",
                     "error": ["code": 2, "description": "no supported streams"]], nil)
        }
        var answer: [String: Any] = ["castMode": "mirroring", "udpPort": Int(m.port),
                                     "sendIndexes": chosen.map { $0["index"]! }, "ssrcs": chosen.map { _ in Int(m.me) }]
        if !limits.isEmpty { answer["constraints"] = limits }
        return (["type": "ANSWER", "seqNum": seq, "result": "ok", "answer": answer], m)
    }

    init?(_ chosen: [[String: Any]]) {
        offered = chosen
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        sock = fd
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &a) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) == 0 && getsockname(fd, $0, &len) == 0 }
        }
        guard ok else {
            close(fd)
            return nil
        }
        port = UInt16(bigEndian: a.sin_port)
        var timeout = timeval(tv_sec: 0, tv_usec: 20_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        func bytes(_ hex: String) -> [UInt8] {
            stride(from: 0, to: hex.count, by: 2).map {
                UInt8(hex[hex.index(hex.startIndex, offsetBy: $0)..<hex.index(hex.startIndex, offsetBy: $0 + 2)], radix: 16)!
            }
        }
        for s in chosen {
            let ssrc = (s["ssrc"] as! NSNumber).uint32Value
            streams[ssrc] = Taken(ssrc: ssrc, mime: s["codecName"] as! String,
                                  cipher: FrameCipher(key: bytes(s["aesKey"] as! String), mask: bytes(s["aesIvMask"] as! String)),
                                  video: s["type"] as? String == "video_source")
        }
        Thread.detachNewThread { [weak self] in self?.run() }
    }

    deinit {
        close(sock)
    }

    /// The streams' frames so far, video first.
    func frames(video: Bool) -> [MirroredFrame] {
        lock.withLock { streams.values.first { $0.video == video }?.frames ?? [] }
    }

    func ssrc(video: Bool) -> UInt32? { lock.withLock { streams.values.first { $0.video == video }?.ssrc } }

    func stop() { lock.withLock { closed = true } }

    /// Asks the sender for a key frame.
    func pictureLoss() {
        guard let s = ssrc(video: true) else { return }
        reply(CastRTCP.pictureLoss(receiver: me, sender: s))
    }

    private func reply(_ b: [UInt8]) {
        guard var to = lock.withLock({ peer }) else { return }
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafePointer(to: &to) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { a in
                b.withUnsafeBytes { sendto(sock, $0.baseAddress, $0.count, 0, a, size) }
            }
        }
    }

    private func run() {
        var buf = [UInt8](repeating: 0, count: 2048)
        var nextFeedback = now() + 0.02
        while !lock.withLock({ closed }) {
            var from = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { a in
                    buf.withUnsafeMutableBytes { recvfrom(sock, $0.baseAddress, $0.count, 0, a, &len) }
                }
            }
            if n > 0 {
                lock.withLock { peer = from }
                take(Array(buf[0..<n]))
            }
            if now() >= nextFeedback {
                nextFeedback = now() + 0.02
                for s in lock.withLock({ Array(streams.keys) }) { feedback(s) }
            }
        }
    }

    private func take(_ b: [UInt8]) {
        if let sr = CastRTCP.parseSenderReport(b) {
            lock.withLock { senderReports += 1 }
            reply(CastRTCP.receiverReport(receiver: me, to: sr.ssrc, lastReport: CastRTCP.reportID(sr.ntp), since: 66))
            return
        }
        guard let p = CastRTP.parse(b) else { return }
        var complete = false
        lock.withLock {
            guard var s = streams[p.ssrc] else { return }
            let id = s.newest < 0 ? Int64(p.frame) : (CastRTCP.after(p.frame, checkpoint: s.newest) ?? s.newest)
            let full = id > s.newest + 128 ? CastRTCP.expand(p.frame, newest: s.newest) : id
            if let l = lose, l.ssrc == p.ssrc, l.frame == full, l.packet == p.packetID {
                if lost == 0 {
                    lost = 1
                    return
                }
                resent += 1
                lose = nil
            }
            s.newest = max(s.newest, full)
            guard full > s.checkpoint, !(s.frames.contains { $0.id == full }) else { return }
            var part = s.partial[full] ?? (packets: [:], last: p.lastPacketID, first: nil)
            if part.packets[p.packetID] != nil { return }
            part.packets[p.packetID] = p.payload
            if p.packetID == 0 { part.first = p }
            if part.packets.count == Int(part.last) + 1, let first = part.first {
                var data = (0...part.last).flatMap { part.packets[$0]! }
                s.cipher.apply(UInt32(truncatingIfNeeded: full), &data)
                let referenced = full - Int64(UInt8(truncatingIfNeeded: full) &- first.referenced)
                s.frames.append(MirroredFrame(id: full, referenced: referenced, key: first.key,
                                              rtpTimestamp: first.rtpTimestamp, newDelayMs: first.newDelayMs,
                                              data: data, payloadType: first.payloadType))
                s.frames.sort { $0.id < $1.id }
                s.partial[full] = nil
                complete = true
            } else {
                s.partial[full] = part
            }
            streams[p.ssrc] = s
        }
        if complete { feedback(p.ssrc) }
    }

    /// Cast feedback for stream `ssrc`: the checkpoint moved over every complete frame, later ones ACKed, the packets
    /// of incomplete frames NACKed.
    private func feedback(_ ssrc: UInt32) {
        let b: [UInt8]? = lock.withLock {
            guard var s = streams[ssrc], s.newest >= 0 else { return nil }
            let done = Set(s.frames.map(\.id))
            while done.contains(s.checkpoint + 1) { s.checkpoint += 1 }
            streams[ssrc] = s
            let acks = done.filter { $0 > s.checkpoint + 1 && $0 - s.checkpoint < 200 }.map { UInt32($0 - s.checkpoint) }
            var nacks: [CastRTCP.Nack] = []
            for (id, part) in s.partial.sorted(by: { $0.key < $1.key }) where id > s.checkpoint {
                for p in 0...part.last where part.packets[p] == nil {
                    nacks.append(CastRTCP.Nack(frame: UInt8(truncatingIfNeeded: id), packet: p, more: 0))
                }
            }
            return CastRTCP.feedback(receiver: me, sender: ssrc, checkpoint: UInt8(truncatingIfNeeded: s.checkpoint),
                                     delayMs: 100, nacks: Array(nacks.prefix(40)), acks: acks.sorted())
        }
        if let b { reply(b) }
    }
}
